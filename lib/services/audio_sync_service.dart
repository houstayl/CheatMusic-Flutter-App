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

/// Pure-Dart offline audio-to-score aligner using exact-MIDI pitch detection and
/// rhythm-free sequence alignment (safe to run inside a background Isolate).
class AudioScoreAligner {
  static const int hopSamples = 1024;
  static const int sampleRate = MidiNoteDetector.sampleRate; // 22050 Hz

  /// Align raw 22050 Hz 16-bit mono little-endian PCM bytes to [timeline].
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

  /// Build a clean, strictly monotonic, start-to-end keyframe list from raw alignment hits.
  static List<AudioSyncKeyframe> buildSmoothKeyframes({
    required List<AudioSyncKeyframe> rawAnchors,
    required int eventCount,
    required int durationMs,
  }) {
    if (eventCount <= 0) return const [];
    final lastEv = eventCount - 1;
    final safeDuration = math.max(500, durationMs);

    // If audio is non-piano or too few beats matched, fall back cleanly to smooth linear scroll.
    if (rawAnchors.length < 3) {
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: lastEv),
      ];
    }

    // Keep monotonically increasing (timeMs, eventIndex) keyframes to avoid jarring reverse snaps
    // unless a genuine large jump occurred, and deduplicate same-timestamp/same-event entries.
    final filtered = <AudioSyncKeyframe>[];
    for (final k in rawAnchors) {
      if (k.timeMs < 0 || k.timeMs > safeDuration) continue;
      if (filtered.isEmpty) {
        filtered.add(k);
        continue;
      }
      final prev = filtered.last;
      if (k.eventIndex > prev.eventIndex && k.timeMs > prev.timeMs) {
        filtered.add(k);
      } else if (k.eventIndex == prev.eventIndex && k.timeMs > prev.timeMs) {
        // Keep earliest time for a given beat so playhead arrives on time.
        continue;
      }
    }

    if (filtered.length < 2) {
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: lastEv),
      ];
    }

    final result = <AudioSyncKeyframe>[];
    if (filtered.first.timeMs > 0) {
      result.add(const AudioSyncKeyframe(timeMs: 0, eventIndex: 0));
    }
    result.addAll(filtered);
    if (result.last.timeMs < safeDuration) {
      result.add(AudioSyncKeyframe(timeMs: safeDuration, eventIndex: lastEv));
    }
    return result;
  }

  /// Smoothly interpolate fractional event index at [timeMs] for butter-smooth horizontal scrolling.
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

  /// Estimate the audio timestamp (in ms) corresponding to a target [eventIndex].
  static int timeMsForEventIndex(List<AudioSyncKeyframe> keyframes, int eventIndex) {
    if (keyframes.isEmpty) return 0;
    if (eventIndex <= keyframes.first.eventIndex) return keyframes.first.timeMs;
    if (eventIndex >= keyframes.last.eventIndex) return keyframes.last.timeMs;

    for (var i = 0; i < keyframes.length - 1; i++) {
      final a = keyframes[i];
      final b = keyframes[i + 1];
      if (eventIndex >= a.eventIndex && eventIndex <= b.eventIndex) {
        final span = math.max(1, b.eventIndex - a.eventIndex);
        final frac = (eventIndex - a.eventIndex) / span;
        return (a.timeMs + (b.timeMs - a.timeMs) * frac).round();
      }
    }
    return keyframes.last.timeMs;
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

/// Manages selecting an audio file, decoding & syncing it to a `.cmusic` score,
/// playing it with continuous auto-scroll, and exporting a scrolling-score `.mp4` video.
class AudioSyncService extends ChangeNotifier {
  static const MethodChannel _channel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/audio_sync');
  static const EventChannel _exportProgressChannel =
      EventChannel('com.cheatmusic.cheatmusic_reader/export_progress');

  final void Function(double fractionalEventIndex, int discreteEventIndex) onScrollFrame;
  final VoidCallback? onLoopWrapped;

  AudioSyncState _state = AudioSyncState.idle;
  String? _audioPath;
  String _audioName = '';
  String _statusMessage = '';
  int _durationMs = 0;
  int _positionMs = 0;
  List<AudioSyncKeyframe> _keyframes = const [];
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
  bool get hasAudio => _audioPath != null && _state != AudioSyncState.idle;
  bool get isAnalyzing => _state == AudioSyncState.analyzing;
  bool get isPlaying => _state == AudioSyncState.playing;
  List<AudioSyncKeyframe> get keyframes => List.unmodifiable(_keyframes);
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

  /// Load an audio file, decode to PCM natively, and align it to [timeline] in a background Isolate.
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

      _statusMessage = 'Aligning audio notes with score...';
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
      _state = AudioSyncState.ready;
      _statusMessage = 'Synced ${keyframes.length} anchors';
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

  Future<void> play() async {
    if (!hasAudio || isAnalyzing) return;
    if (_loopStartMs != null &&
        _loopEndMs != null &&
        (_positionMs < _loopStartMs! || _positionMs >= _loopEndMs!)) {
      await seekTo(_loopStartMs!);
    } else if (_durationMs > 0 && _positionMs >= _durationMs - 100) {
      await seekTo(0);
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
    _stopTimers();
    _playStopwatch.stop();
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
    // 60 Hz smooth interpolation tick using local stopwatch anchored to MediaPlayer
    _frameTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (_state != AudioSyncState.playing) return;
      final estMs = (_anchorPosMs + _playStopwatch.elapsedMilliseconds)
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
    if (evIdx != _currentEventIndex) {
      _currentEventIndex = evIdx;
      _playedEventIndices = {for (var i = 0; i <= evIdx; i++) i};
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
    _audioPath = null;
    _audioName = '';
    _statusMessage = '';
    _durationMs = 0;
    _positionMs = 0;
    _keyframes = const [];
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
