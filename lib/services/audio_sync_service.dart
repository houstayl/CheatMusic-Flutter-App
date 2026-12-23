import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/practice_section.dart';
import '../rendering/stave_strip_framing.dart';
import 'music_follow_service.dart';

enum AudioSyncState { idle, analyzing, ready, playing, paused, error }

/// One synchronized anchor mapping an audio timestamp [timeMs] to a score [eventIndex].
class AudioSyncKeyframe {
  final int timeMs;
  final int eventIndex;

  const AudioSyncKeyframe({
    required this.timeMs,
    required this.eventIndex,
  });
}

/// Pure-Dart offline audio-to-score aligner that runs the exact same live note-tracking
/// pipeline ([MidiNoteDetector] + causal [SequenceScoreFollower]) as microphone following
/// (safe to run inside a background Isolate).
class AudioScoreAligner {
  static const int hopSamples = 1024;
  static const int sampleRate = MidiNoteDetector.sampleRate; // 22050 Hz

  /// Align raw 22050 Hz 16-bit mono little-endian PCM bytes to [timeline] by listening
  /// hop-by-hop with [MidiNoteDetector] and [SequenceScoreFollower].
  static List<AudioSyncKeyframe> alignPcmBytesToScore(
    Uint8List pcmBytes,
    List<ScoreBeatEvent> timeline,
    int durationMs,
  ) {
    if (timeline.isEmpty) return const [];
    final safeDuration = math.max(500, durationMs);
    if (timeline.length == 1) {
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: 0),
      ];
    }

    final detector = MidiNoteDetector();
    final follower = SequenceScoreFollower(timeline, initialIndex: 0);
    final rawAnchors = <AudioSyncKeyframe>[];

    final bytesPerHop = hopSamples * 2;
    final totalHops = pcmBytes.length ~/ bytesPerHop;

    for (var hop = 0; hop < totalHops; hop++) {
      final start = hop * bytesPerHop;
      final chunk = Uint8List.sublistView(pcmBytes, start, start + bytesPerHop);
      final played = detector.pushPcm16Bytes(chunk);
      if (played == null) continue;

      final timeMs = ((hop * hopSamples * 1000) / sampleRate).round();
      final syntheticNow = DateTime.fromMillisecondsSinceEpoch(timeMs, isUtc: true);
      final matched = follower.processPlayedEvent(
        played,
        nowOverride: syntheticNow,
      );
      if (matched != null) {
        rawAnchors.add(AudioSyncKeyframe(timeMs: timeMs, eventIndex: matched.index));
      }
    }

    return buildSmoothKeyframes(
      rawAnchors: rawAnchors,
      eventCount: timeline.length,
      durationMs: safeDuration,
    );
  }

  /// Build a clean, monotonic, start-to-end keyframe list from raw live-tracking anchors.
  ///
  /// Uses a 5-point median despike + Pool-Adjacent-Violators (isotonic regression) so a
  /// brief isolated pitch glitch never discards valid subsequent note matches, while
  /// preserving leading and trailing silence cleanly.
  static List<AudioSyncKeyframe> buildSmoothKeyframes({
    required List<AudioSyncKeyframe> rawAnchors,
    required int eventCount,
    required int durationMs,
    bool extrapolateToEnd = true,
  }) {
    if (eventCount <= 0) return const [];
    final lastEv = eventCount - 1;
    final safeDuration = math.max(500, durationMs);

    final valid = rawAnchors
        .where((k) => k.timeMs >= 0 && k.timeMs <= safeDuration)
        .toList();

    // If audio is non-piano or too few beats matched, fall back cleanly.
    if (valid.length < 3) {
      if (!extrapolateToEnd && valid.isNotEmpty) {
        final firstEv = valid.first.eventIndex.clamp(0, lastEv);
        final endEv = valid.last.eventIndex.clamp(firstEv, lastEv);
        return [
          AudioSyncKeyframe(timeMs: 0, eventIndex: firstEv),
          AudioSyncKeyframe(timeMs: safeDuration, eventIndex: endEv),
        ];
      }
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: lastEv),
      ];
    }

    // 1. Symmetric 5-point median filter on eventIndex to reject isolated 1-2 note forward/back spikes
    //    without biasing the opening or closing anchor.
    final despiked = <AudioSyncKeyframe>[];
    for (var i = 0; i < valid.length; i++) {
      final r = math.min(2, math.min(i, valid.length - 1 - i));
      final lo = i - r;
      final hi = i + r;
      final win = <int>[];
      for (var k = lo; k <= hi; k++) {
        win.add(valid[k].eventIndex);
      }
      win.sort();
      despiked.add(
        AudioSyncKeyframe(
          timeMs: valid[i].timeMs,
          eventIndex: win[win.length ~/ 2],
        ),
      );
    }

    // 2. Pool-Adjacent-Violators (isotonic regression) to enforce non-decreasing eventIndex
    //    without letting a single early glitch poison all subsequent matches.
    final blocks = <(double sumVal, int count, List<int> times)>[];
    for (final k in despiked) {
      blocks.add((k.eventIndex.toDouble(), 1, [k.timeMs]));
      while (blocks.length >= 2) {
        final b2 = blocks[blocks.length - 1];
        final b1 = blocks[blocks.length - 2];
        if (b1.$1 / b1.$2 > b2.$1 / b2.$2) {
          blocks.removeLast();
          blocks[blocks.length - 1] = (
            b1.$1 + b2.$1,
            b1.$2 + b2.$2,
            [...b1.$3, ...b2.$3],
          );
        } else {
          break;
        }
      }
    }

    final mono = <AudioSyncKeyframe>[];
    for (final b in blocks) {
      final ev = (b.$1 / b.$2).round().clamp(0, lastEv);
      final midTime = b.$3[b.$3.length ~/ 2];
      if (mono.isEmpty) {
        mono.add(AudioSyncKeyframe(timeMs: midTime, eventIndex: ev));
      } else if (ev > mono.last.eventIndex && midTime > mono.last.timeMs) {
        mono.add(AudioSyncKeyframe(timeMs: midTime, eventIndex: ev));
      }
    }

    if (mono.length < 2) {
      if (!extrapolateToEnd && mono.isNotEmpty) {
        final holdEv = mono.first.eventIndex.clamp(0, lastEv);
        return [
          AudioSyncKeyframe(timeMs: 0, eventIndex: holdEv),
          AudioSyncKeyframe(timeMs: safeDuration, eventIndex: holdEv),
        ];
      }
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: lastEv),
      ];
    }

    // 3. Preserve leading silence (hold at opening note until first onset) and trailing silence
    //    (for full-piece sync, finish any final unhit note at the local tracked pace, then hold).
    final result = <AudioSyncKeyframe>[];
    if (mono.first.timeMs > 0) {
      result.add(AudioSyncKeyframe(timeMs: 0, eventIndex: mono.first.eventIndex));
    }
    result.addAll(mono);

    if (extrapolateToEnd && result.last.eventIndex < lastEv) {
      final refIdx = math.max(0, result.length - 15);
      final dt = math.max(1, result.last.timeMs - result[refIdx].timeMs);
      final de = math.max(1, result.last.eventIndex - result[refIdx].eventIndex);
      final msPerEvent = dt / de;
      final estEndMs = (result.last.timeMs + (lastEv - result.last.eventIndex) * msPerEvent)
          .round()
          .clamp(result.last.timeMs + 1, safeDuration)
          .toInt();
      result.add(AudioSyncKeyframe(timeMs: estEndMs, eventIndex: lastEv));
    }

    if (result.last.timeMs < safeDuration) {
      result.add(
        AudioSyncKeyframe(
          timeMs: safeDuration,
          eventIndex: extrapolateToEnd ? lastEv : result.last.eventIndex,
        ),
      );
    }
    return result;
  }

  /// Smoothly interpolate fractional event index at [timeMs] for continuous horizontal scrolling.
  static double fractionalEventIndexAt(List<AudioSyncKeyframe> keyframes, int timeMs) {
    if (keyframes.isEmpty) return 0.0;
    if (timeMs <= keyframes.first.timeMs) return keyframes.first.eventIndex.toDouble();
    if (timeMs >= keyframes.last.timeMs) return keyframes.last.eventIndex.toDouble();

    int lo = 0;
    int hi = keyframes.length - 1;
    while (lo + 1 < hi) {
      final mid = (lo + hi) >> 1;
      if (keyframes[mid].timeMs <= timeMs) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    final a = keyframes[lo];
    final b = keyframes[hi];
    final dt = math.max(1, b.timeMs - a.timeMs);
    final t = ((timeMs - a.timeMs) / dt).clamp(0.0, 1.0);
    return a.eventIndex + (b.eventIndex - a.eventIndex) * t;
  }

  /// Discrete current beat index at [timeMs].
  static int eventIndexAt(List<AudioSyncKeyframe> keyframes, int timeMs, int eventCount) {
    if (eventCount <= 0 || keyframes.isEmpty) return 0;
    return fractionalEventIndexAt(keyframes, timeMs).floor().clamp(0, eventCount - 1);
  }

  /// Estimate the audio timestamp (in ms) when [eventIndex] is first reached, skipping
  /// any leading silence hold and ignoring any trailing silence hold.
  static int timeMsForEventIndex(List<AudioSyncKeyframe> keyframes, int eventIndex) {
    if (keyframes.isEmpty) return 0;

    int startIdx = 0;
    if (keyframes.length >= 2 && keyframes[0].eventIndex == keyframes[1].eventIndex) {
      startIdx = 1;
    }
    if (eventIndex <= keyframes[startIdx].eventIndex) {
      return keyframes[startIdx].timeMs;
    }

    for (var i = startIdx; i < keyframes.length - 1; i++) {
      final a = keyframes[i];
      final b = keyframes[i + 1];
      if (eventIndex >= a.eventIndex && eventIndex <= b.eventIndex) {
        if (b.eventIndex == a.eventIndex) return a.timeMs;
        final frac = (eventIndex - a.eventIndex) / (b.eventIndex - a.eventIndex);
        return (a.timeMs + (b.timeMs - a.timeMs) * frac).round();
      }
    }

    // Return earliest keyframe reaching the final event (before trailing silence hold).
    for (var i = keyframes.length - 1; i > startIdx; i--) {
      if (keyframes[i - 1].eventIndex < keyframes[i].eventIndex) {
        return keyframes[i].timeMs;
      }
    }
    return keyframes.last.timeMs;
  }

  /// Interpolate a smooth [StripPosition] along [timeline] for [fractionalEventIndex].
  static StripPosition? stripPositionForFractionalEvent(
    List<ScoreBeatEvent> timeline,
    double fractionalEventIndex,
  ) {
    if (timeline.isEmpty) return null;
    final clamped = fractionalEventIndex.clamp(0.0, (timeline.length - 1).toDouble());
    final lo = clamped.floor();
    final hi = math.min(timeline.length - 1, lo + 1);
    final t = clamped - lo;
    final a = timeline[lo];
    final b = timeline[hi];
    if (a.segmentIndex == b.segmentIndex) {
      return StripPosition(
        segmentIndex: a.segmentIndex,
        fracX: a.segmentFracX + (b.segmentFracX - a.segmentFracX) * t,
      );
    }
    // Across stave boundary: smoothly finish current segment in first half, enter next in second.
    if (t < 0.5) {
      final u = t * 2.0;
      return StripPosition(
        segmentIndex: a.segmentIndex,
        fracX: a.segmentFracX + (1.0 - a.segmentFracX) * u,
      );
    } else {
      final u = (t - 0.5) * 2.0;
      return StripPosition(
        segmentIndex: b.segmentIndex,
        fracX: b.segmentFracX * u,
      );
    }
  }
}

/// Export progress update emitted from native Android [ScrollingVideoExporter].
class VideoExportProgress {
  final double progress;
  final String stage;

  const VideoExportProgress({required this.progress, required this.stage});
}

/// Export completion result containing the Gallery URI and user-friendly display path.
class VideoExportResult {
  final String uri;
  final String displayPath;

  const VideoExportResult({required this.uri, required this.displayPath});
}

/// Manages selecting an audio file, decoding & syncing it to a `.cmusic` score using the
/// same live note-tracking pipeline as mic following, playing it with adjustable speed
/// and continuous auto-scroll, and exporting a scrolling-score `.mp4` video.
class AudioSyncService extends ChangeNotifier {
  static const MethodChannel _channel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/audio_sync');
  static const EventChannel _exportProgressChannel =
      EventChannel('com.cheatmusic.cheatmusic_reader/export_progress');

  /// Supported playback speed multipliers for audio-synced scrolling.
  static const List<double> supportedPlaybackSpeeds = [
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    1.75,
    2.0,
    2.5,
    3.0,
  ];

  final void Function(double fractionalEventIndex, int discreteEventIndex) onScrollFrame;
  final VoidCallback? onLoopWrapped;

  AudioSyncState _state = AudioSyncState.idle;
  String? _audioPath;
  bool _ownsAudioFile = false;
  String _audioName = '';
  String _statusMessage = '';
  int _durationMs = 0;
  int _positionMs = 0;
  double _playbackSpeed = 1.0;
  List<AudioSyncKeyframe> _keyframes = const [];
  List<ScoreBeatEvent> _timeline = const [];
  StripPosition? _currentPlayheadPosition;
  int _eventCount = 0;
  int _currentEventIndex = 0;
  Set<int> _playedEventIndices = const {};

  // Optional audio loop window derived from active PracticeSection
  int? _loopStartMs;
  int? _loopEndMs;

  Timer? _frameTimer;
  Timer? _pollTimer;
  final Stopwatch _playStopwatch = Stopwatch();
  int _anchorPosMs = 0;

  AudioSyncService({
    required this.onScrollFrame,
    this.onLoopWrapped,
  });

  AudioSyncState get state => _state;
  String? get audioPath => _audioPath;
  String get audioName => _audioName;
  String get statusMessage => _statusMessage;
  int get durationMs => _durationMs;
  int get positionMs => _positionMs;
  double get playbackSpeed => _playbackSpeed;
  bool get hasAudio => _audioPath != null && _state != AudioSyncState.idle;
  bool get isAnalyzing => _state == AudioSyncState.analyzing;
  bool get isPlaying => _state == AudioSyncState.playing;
  List<AudioSyncKeyframe> get keyframes => List.unmodifiable(_keyframes);
  StripPosition? get currentPlayheadPosition => _currentPlayheadPosition;
  int get currentEventIndex => _currentEventIndex;
  Set<int> get playedEventIndices => _playedEventIndices;

  static bool get isSupportedPlatform => Platform.isAndroid;

  static Future<String?> pickAudioFile() async {
    final picked = await FilePicker.pickFile(
      dialogTitle: 'Select Audio File for Score Sync',
      type: FileType.audio,
    );
    return picked?.path;
  }

  /// Format a playback speed multiplier cleanly (e.g. `1×`, `1.25×`, `1.5×`, `2×`).
  static String formatSpeedLabel(double speed) {
    if ((speed - speed.roundToDouble()).abs() < 1e-6) {
      return '${speed.round()}×';
    }
    final s = speed.toStringAsFixed(2);
    if (s.endsWith('0')) {
      return '${s.substring(0, s.length - 1)}×';
    }
    return '$s×';
  }

  void setPracticeSectionLoop(
    PracticeSection? section,
    List<ScoreBeatEvent> timeline,
  ) {
    if (section == null || _keyframes.isEmpty || timeline.isEmpty) {
      _loopStartMs = null;
      _loopEndMs = null;
      return;
    }
    final bounds = section.resolveTimelineBounds(timeline);
    if (bounds == null) {
      _loopStartMs = null;
      _loopEndMs = null;
      return;
    }
    final startMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, bounds.$1);
    final endMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, bounds.$2);
    if (endMs > startMs + 300) {
      _loopStartMs = startMs;
      _loopEndMs = endMs;
    } else {
      _loopStartMs = null;
      _loopEndMs = null;
    }
  }

  /// Load an audio file, decode to PCM natively, and align it to [timeline] in a background
  /// Isolate using the same live note-tracking algorithm as microphone mode.
  Future<bool> loadAndAlignAudio({
    required String audioPath,
    required List<ScoreBeatEvent> timeline,
    PracticeSection? activeSection,
  }) async {
    if (!isSupportedPlatform) {
      _state = AudioSyncState.error;
      _statusMessage = 'Audio sync & video export is available on Android.';
      notifyListeners();
      return false;
    }

    await unload();
    _audioPath = audioPath;
    _audioName = p.basename(audioPath);
    _timeline = List<ScoreBeatEvent>.unmodifiable(timeline);
    _eventCount = timeline.length;
    _state = AudioSyncState.analyzing;
    _statusMessage = 'Decoding audio...';
    notifyListeners();

    File? tempPcm;
    try {
      final tempDir = await getTemporaryDirectory();
      tempPcm = File(
        p.join(tempDir.path, 'cmusic_sync_${DateTime.now().millisecondsSinceEpoch}.pcm'),
      );

      final decodeRes = await _channel.invokeMapMethod<String, dynamic>(
        'decodeAudioToPcm',
        {
          'audioPath': audioPath,
          'outputPcmPath': tempPcm.path,
        },
      );
      final decodedDurationMs = (decodeRes?['durationMs'] as num?)?.toInt() ?? 0;

      _statusMessage = 'Listening & mapping notes to score...';
      notifyListeners();

      final pcmBytes = await tempPcm.readAsBytes();
      final timelineSnapshot = timeline
          .map(
            (e) => ScoreBeatEvent(
              index: e.index,
              segmentIndex: e.segmentIndex,
              pageIndex: e.pageIndex,
              segmentFracX: e.segmentFracX,
              nativeX: e.nativeX,
              midiNotes: Set<int>.from(e.midiNotes),
              pitchClasses: Set<int>.from(e.pitchClasses),
              chromaTemplate: Float64List.fromList(e.chromaTemplate),
            ),
          )
          .toList();

      final keyframes = await Isolate.run(
        () => AudioScoreAligner.alignPcmBytesToScore(
          pcmBytes,
          timelineSnapshot,
          decodedDurationMs,
        ),
      );

      final loadRes = await _channel.invokeMapMethod<String, dynamic>(
        'loadAudio',
        {'audioPath': audioPath},
      );
      final playerDur = (loadRes?['durationMs'] as num?)?.toInt() ?? decodedDurationMs;
      _durationMs = playerDur > 0 ? playerDur : decodedDurationMs;
      _keyframes = keyframes;
      _positionMs = 0;
      _anchorPosMs = 0;
      _playbackSpeed = 1.0;
      _state = AudioSyncState.ready;
      _statusMessage = 'Synced ${keyframes.length} note anchors';
      setPracticeSectionLoop(activeSection, timeline);
      _updatePositionState(0, notifyScroll: true);
      notifyListeners();
      return true;
    } catch (e) {
      _state = AudioSyncState.error;
      _statusMessage = 'Audio sync failed: $e';
      notifyListeners();
      return false;
    } finally {
      if (tempPcm != null) {
        try {
          if (await tempPcm.exists()) await tempPcm.delete();
        } catch (_) {}
      }
    }
  }

  /// Load a freshly recorded live sight-reading session (WAV audio + live-tracked hits)
  /// directly into the synced player and video exporter without re-decoding.
  Future<bool> loadRecordedSession({
    required SightReadingRecording recording,
    required String displayName,
    required List<ScoreBeatEvent> timeline,
    PracticeSection? activeSection,
    bool deleteOnUnload = true,
  }) async {
    await unload();
    _audioPath = recording.audioPath;
    _ownsAudioFile = deleteOnUnload;
    _audioName = displayName;
    _timeline = List<ScoreBeatEvent>.unmodifiable(timeline);
    _eventCount = timeline.length;

    final rawAnchors = recording.rawHits
        .map((h) => AudioSyncKeyframe(timeMs: h.$1, eventIndex: h.$2))
        .toList();
    final keyframes = AudioScoreAligner.buildSmoothKeyframes(
      rawAnchors: rawAnchors,
      eventCount: timeline.length,
      durationMs: recording.durationMs,
      extrapolateToEnd: false,
    );

    try {
      int playerDur = recording.durationMs;
      if (isSupportedPlatform) {
        final loadRes = await _channel.invokeMapMethod<String, dynamic>(
          'loadAudio',
          {'audioPath': recording.audioPath},
        );
        final nativeDur = (loadRes?['durationMs'] as num?)?.toInt() ?? 0;
        if (nativeDur > 0) playerDur = nativeDur;
      }
      _durationMs = math.max(500, playerDur);
      _keyframes = keyframes;
      _positionMs = 0;
      _anchorPosMs = 0;
      _playbackSpeed = 1.0;
      _state = AudioSyncState.ready;
      _statusMessage = 'Sight-reading recorded';
      setPracticeSectionLoop(activeSection, timeline);
      _updatePositionState(0, notifyScroll: true);
      notifyListeners();
      return true;
    } catch (e) {
      _state = AudioSyncState.error;
      _statusMessage = 'Could not load recording: $e';
      notifyListeners();
      return false;
    }
  }

  /// Change audio playback speed (e.g. `1.0`..`3.0` or slower `0.5`..`0.75`).
  /// Re-anchors the local scroll timer seamlessly so cursor velocity matches the new speed.
  Future<void> setPlaybackSpeed(double speed) async {
    final clamped = speed.clamp(0.5, 3.0).toDouble();
    if ((clamped - _playbackSpeed).abs() < 1e-6) return;

    if (isPlaying) {
      final currentEst = (_anchorPosMs +
              (_playStopwatch.elapsedMilliseconds * _playbackSpeed).round())
          .clamp(0, math.max(0, _durationMs))
          .toInt();
      _anchorPosMs = currentEst;
      _playStopwatch
        ..reset()
        ..start();
    }

    _playbackSpeed = clamped;
    if (isSupportedPlatform && hasAudio && !isAnalyzing) {
      try {
        await _channel.invokeMethod<bool>('setPlaybackSpeed', {'speed': clamped});
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> play() async {
    if (!hasAudio || isAnalyzing) return;
    if (_loopStartMs != null &&
        _loopEndMs != null &&
        (_positionMs < _loopStartMs! || _positionMs >= _loopEndMs!)) {
      await seekTo(_loopStartMs!);
    } else if (_durationMs > 0 && _positionMs >= _durationMs - 100) {
      await seekTo(0);
    }
    if (_playbackSpeed != 1.0) {
      try {
        await _channel.invokeMethod<bool>('setPlaybackSpeed', {'speed': _playbackSpeed});
      } catch (_) {}
    }
    await _channel.invokeMethod<bool>('playAudio');
    _anchorPosMs = _positionMs;
    _playStopwatch
      ..reset()
      ..start();
    _state = AudioSyncState.playing;
    _startTimers();
    notifyListeners();
  }

  Future<void> pause() async {
    if (_state != AudioSyncState.playing) return;
    final currentEst = (_anchorPosMs +
            (_playStopwatch.elapsedMilliseconds * _playbackSpeed).round())
        .clamp(0, math.max(0, _durationMs))
        .toInt();
    _stopTimers();
    _playStopwatch.stop();
    _anchorPosMs = currentEst;
    _positionMs = currentEst;
    await _channel.invokeMethod<bool>('pauseAudio');
    _state = AudioSyncState.paused;
    notifyListeners();
  }

  Future<void> togglePlayPause() async {
    if (isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> seekTo(int targetMs) async {
    if (!hasAudio || isAnalyzing) return;
    final clamped = targetMs.clamp(0, math.max(0, _durationMs)).toInt();
    await _channel.invokeMethod<bool>('seekAudio', {'positionMs': clamped});
    _anchorPosMs = clamped;
    _playStopwatch.reset();
    if (isPlaying) _playStopwatch.start();
    _updatePositionState(clamped, notifyScroll: true);
    notifyListeners();
  }

  void _startTimers() {
    _stopTimers();
    // 60 Hz smooth interpolation tick using local stopwatch scaled by playbackSpeed
    _frameTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (_state != AudioSyncState.playing) return;
      final estMs = (_anchorPosMs +
              (_playStopwatch.elapsedMilliseconds * _playbackSpeed).round())
          .clamp(0, math.max(0, _durationMs))
          .toInt();

      if (_loopStartMs != null && _loopEndMs != null && estMs >= _loopEndMs!) {
        unawaited(_wrapAudioLoop());
        return;
      }
      _updatePositionState(estMs, notifyScroll: true);
    });

    // Periodic native MediaPlayer clock re-sync to eliminate any drift
    _pollTimer = Timer.periodic(const Duration(milliseconds: 220), (_) async {
      if (_state != AudioSyncState.playing) return;
      try {
        final info = await _channel.invokeMapMethod<String, dynamic>('getAudioPosition');
        if (info == null || _state != AudioSyncState.playing) return;
        final pos = (info['positionMs'] as num?)?.toInt() ?? _positionMs;
        final playing = info['isPlaying'] == true;
        final completed = info['completed'] == true;
        if (completed || (!playing && pos >= _durationMs - 150)) {
          if (_loopStartMs != null && _loopEndMs != null) {
            await _wrapAudioLoop();
          } else {
            _stopTimers();
            _playStopwatch.stop();
            _state = AudioSyncState.paused;
            _updatePositionState(_durationMs, notifyScroll: true);
            notifyListeners();
          }
          return;
        }
        _anchorPosMs = pos;
        _playStopwatch
          ..reset()
          ..start();
        notifyListeners();
      } catch (_) {}
    });
  }

  Future<void> _wrapAudioLoop() async {
    final start = _loopStartMs;
    if (start == null) return;
    await seekTo(start);
    onLoopWrapped?.call();
  }

  void _updatePositionState(int posMs, {required bool notifyScroll}) {
    _positionMs = posMs;
    if (_keyframes.isEmpty || _eventCount == 0) return;
    final fracIdx = AudioScoreAligner.fractionalEventIndexAt(_keyframes, posMs);
    final evIdx = fracIdx.floor().clamp(0, _eventCount - 1);
    _currentPlayheadPosition = AudioScoreAligner.stripPositionForFractionalEvent(
      _timeline,
      fracIdx,
    );
    if (evIdx != _currentEventIndex || _playedEventIndices.isEmpty) {
      _currentEventIndex = evIdx;
      final startEv = _keyframes.first.eventIndex.clamp(0, evIdx);
      _playedEventIndices = {for (var i = startEv; i <= evIdx; i++) i};
    }
    if (notifyScroll) {
      onScrollFrame(fracIdx, evIdx);
    }
  }

  void _stopTimers() {
    _frameTimer?.cancel();
    _frameTimer = null;
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> unload() async {
    _stopTimers();
    _playStopwatch.stop();
    if (isSupportedPlatform) {
      try {
        await _channel.invokeMethod<bool>('stopAudio');
      } catch (_) {}
    }
    final oldPath = _audioPath;
    final shouldDelete = _ownsAudioFile;
    _audioPath = null;
    _ownsAudioFile = false;
    if (shouldDelete && oldPath != null && oldPath.isNotEmpty) {
      try {
        final f = File(oldPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    _audioName = '';
    _statusMessage = '';
    _durationMs = 0;
    _positionMs = 0;
    _playbackSpeed = 1.0;
    _keyframes = const [];
    _timeline = const [];
    _currentPlayheadPosition = null;
    _eventCount = 0;
    _currentEventIndex = 0;
    _playedEventIndices = const {};
    _loopStartMs = null;
    _loopEndMs = null;
    _state = AudioSyncState.idle;
    notifyListeners();
  }

  /// Export a 30 FPS H.264 + AAC scrolling-score MP4 video using native Android MediaCodec/MediaMuxer.
  Future<VideoExportResult> exportScrollingVideo({
    required String scoreName,
    required List<StaveStripSegment> segments,
    required List<ScoreBeatEvent> timeline,
    required Map<int, String> pageImagePaths,
    required int width,
    required int height,
    required bool showPlayhead,
    required bool showPlayedNoteBoxes,
    PracticeSection? sectionOnly,
    required void Function(VideoExportProgress) onProgress,
  }) async {
    if (_audioPath == null) {
      throw StateError('No audio file loaded.');
    }
    if (isPlaying) {
      await pause();
    }

    // Compute exact horizontal strip geometry for target video resolution (matches viewport layout!)
    const double staveGap = 4.0;
    const double playheadFrac = 0.28;
    final vh = height.toDouble();
    final cropHeights = segments.map((s) => s.cropHeight).toList()..sort();
    final medianCropH = math.max(1.0, cropHeights[cropHeights.length ~/ 2]);
    final refScale = vh / medianCropH;

    final segLefts = List<double>.filled(segments.length, 0.0);
    final segWidths = List<double>.filled(segments.length, 0.0);
    final segTops = List<double>.filled(segments.length, 0.0);
    final segHeights = List<double>.filled(segments.length, 0.0);

    final segmentMaps = <Map<String, dynamic>>[];
    double x = 0.0;
    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      final scale = math.min(vh / seg.cropHeight, refScale * 1.15);
      final h = seg.cropHeight * scale;
      final w = seg.cropWidth * scale;
      final top = (vh - h) / 2.0;
      segLefts[i] = x;
      segWidths[i] = w;
      segTops[i] = top;
      segHeights[i] = h;

      final norm = seg.normalizedSourceRect;
      segmentMaps.add({
        'pageIndex': seg.pageIndex,
        'srcLeft': norm.left,
        'srcTop': norm.top,
        'srcRight': norm.right,
        'srcBottom': norm.bottom,
        'left': x,
        'width': w,
        'top': top,
        'height': h,
      });
      x += w + staveGap;
    }
    final baseTotalWidth = math.max(width.toDouble(), x - staveGap);

    double docXForEventIdx(int idx) {
      if (timeline.isEmpty) return 0.0;
      final ev = timeline[idx.clamp(0, timeline.length - 1)];
      final s = ev.segmentIndex.clamp(0, segments.length - 1);
      return segLefts[s] + ev.segmentFracX * segWidths[s];
    }

    int startAudioMs = 0;
    int exportDurationMs = math.max(500, _durationMs);
    if (sectionOnly != null && timeline.isNotEmpty) {
      final bounds = sectionOnly.resolveTimelineBounds(timeline);
      if (bounds != null) {
        final sMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, bounds.$1);
        final eMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, bounds.$2);
        if (eMs > sMs + 400) {
          startAudioMs = sMs;
          exportDurationMs = eMs - sMs;
        }
      }
    }

    // Build video keyframes relative to startAudioMs
    final videoKeyframes = <Map<String, dynamic>>[];
    for (final kf in _keyframes) {
      final relMs = kf.timeMs - startAudioMs;
      if (relMs < -500 || relMs > exportDurationMs + 500) continue;
      videoKeyframes.add({
        'timeMs': relMs.clamp(0, exportDurationMs),
        'docX': docXForEventIdx(kf.eventIndex),
      });
    }
    if (videoKeyframes.isEmpty) {
      final startDocX = docXForEventIdx(
        AudioScoreAligner.eventIndexAt(_keyframes, startAudioMs, timeline.length),
      );
      final endDocX = docXForEventIdx(
        AudioScoreAligner.eventIndexAt(
          _keyframes,
          startAudioMs + exportDurationMs,
          timeline.length,
        ),
      );
      videoKeyframes.add({'timeMs': 0, 'docX': startDocX});
      videoKeyframes.add({'timeMs': exportDurationMs, 'docX': endDocX});
    }

    // Optional unfilled note outline boxes for the video
    final noteBoxes = <Map<String, dynamic>>[];
    if (showPlayedNoteBoxes && timeline.isNotEmpty) {
      for (var i = 0; i < timeline.length; i++) {
        final ev = timeline[i];
        final evTimeMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, i) - startAudioMs;
        if (evTimeMs < 0 || evTimeMs > exportDurationMs) continue;
        final nextTimeMs = (i + 1 < timeline.length)
            ? (AudioScoreAligner.timeMsForEventIndex(_keyframes, i + 1) - startAudioMs)
            : exportDurationMs;
        final sIdx = ev.segmentIndex.clamp(0, segments.length - 1);
        final seg = segments[sIdx];
        final sx = segWidths[sIdx] / seg.cropWidth;
        final sy = segHeights[sIdx] / seg.cropHeight;
        for (final note in ev.notes) {
          final r = note.rect;
          noteBoxes.add({
            'timeMs': evTimeMs,
            'endTimeMs': math.max(evTimeMs + 120, nextTimeMs),
            'left': segLefts[sIdx] + (r.left - seg.leftX) * sx - 2.5,
            'top': segTops[sIdx] + (r.top - seg.cropTopY) * sy - 2.5,
            'right': segLefts[sIdx] + (r.right - seg.leftX) * sx + 2.5,
            'bottom': segTops[sIdx] + (r.bottom - seg.cropTopY) * sy + 2.5,
          });
        }
      }
      noteBoxes.sort((a, b) => (a['timeMs'] as int).compareTo(b['timeMs'] as int));
    }

    final safeBase = scoreName.replaceAll(RegExp(r'[^a-zA-Z0-9._ -]'), '_').trim();
    final fileName = '${safeBase.isEmpty ? 'CheatMusic' : safeBase}_scrolling.mp4';

    StreamSubscription<dynamic>? progressSub;
    try {
      progressSub = _exportProgressChannel.receiveBroadcastStream().listen((event) {
        if (event is Map) {
          final prog = (event['progress'] as num?)?.toDouble() ?? 0.0;
          final stage = (event['stage'] as String?) ?? 'Rendering video...';
          onProgress(VideoExportProgress(progress: prog, stage: stage));
        }
      });

      final res = await _channel.invokeMapMethod<String, dynamic>('exportVideo', {
        'audioPath': _audioPath,
        'outputFileName': fileName,
        'width': width,
        'height': height,
        'fps': 30,
        'startAudioMs': startAudioMs,
        'durationMs': exportDurationMs,
        'showPlayhead': showPlayhead,
        'playheadFrac': playheadFrac,
        'baseTotalWidth': baseTotalWidth,
        'pageImagePaths': pageImagePaths.map((k, v) => MapEntry(k.toString(), v)),
        'segments': segmentMaps,
        'keyframes': videoKeyframes,
        'noteBoxes': noteBoxes,
      });
      if (res == null) {
        throw StateError('Video export returned no result.');
      }
      return VideoExportResult(
        uri: (res['uri'] as String?) ?? '',
        displayPath: (res['displayPath'] as String?) ?? 'Movies/CheatMusic/$fileName',
      );
    } finally {
      await progressSub?.cancel();
    }
  }

  Future<void> cancelVideoExport() async {
    if (!isSupportedPlatform) return;
    try {
      await _channel.invokeMethod<bool>('cancelExport');
    } catch (_) {}
  }

  Future<bool> openVideo(String uri) async {
    if (!isSupportedPlatform || uri.isEmpty) return false;
    try {
      return (await _channel.invokeMethod<bool>('openVideo', {'uri': uri})) == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> shareVideo(String uri, String title) async {
    if (!isSupportedPlatform || uri.isEmpty) return false;
    try {
      return (await _channel.invokeMethod<bool>('shareVideo', {
            'uri': uri,
            'title': title,
          })) ==
          true;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _stopTimers();
    _playStopwatch.stop();
    unawaited(unload());
    super.dispose();
  }
}
