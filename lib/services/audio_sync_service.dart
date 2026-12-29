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
import 'audio_score_aligner.dart';
import 'music_follow_service.dart';

export 'audio_score_aligner.dart';

enum AudioSyncState { idle, analyzing, ready, playing, paused, error }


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
  List<double> _eventStartSec = const [];
  List<double> _eventDurationSec = const [];
  StripPosition? _currentPlayheadPosition;
  int _eventCount = 0;
  int _currentEventIndex = 0;
  double _fractionalEventIndex = 0.0;
  final Set<int> _playedSet = <int>{};
  int _lastPlayedEvIndex = -1;

  // Optional audio loop window derived from active PracticeSection
  int? _loopStartMs;
  int? _loopEndMs;

  Timer? _frameTimer;
  Timer? _pollTimer;
  final Stopwatch _playStopwatch = Stopwatch();
  int _anchorPosMs = 0;
  bool _disposed = false;
  bool _isWrappingLoop = false;
  int _playbackEpoch = 0;
  int _loadToken = 0;

  /// High-frequency 60 Hz progress tick for painters & MiniPianoStrip without
  /// triggering full-screen reader widget rebuilds.
  final ValueNotifier<int> progressTick = ValueNotifier<int>(0);

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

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
  bool get hasAudio =>
      _audioPath != null &&
      (_state == AudioSyncState.ready ||
          _state == AudioSyncState.playing ||
          _state == AudioSyncState.paused);
  bool get isAnalyzing => _state == AudioSyncState.analyzing;
  bool get isPlaying => _state == AudioSyncState.playing;
  List<AudioSyncKeyframe> get keyframes => List.unmodifiable(_keyframes);
  List<double> get eventStartSec => _eventStartSec;
  List<double> get eventDurationSec => _eventDurationSec;
  double get currentTimeSec => _positionMs / 1000.0;
  StripPosition? get currentPlayheadPosition => _currentPlayheadPosition;
  int get currentEventIndex => _currentEventIndex;
  double get fractionalEventIndex => _fractionalEventIndex;
  Set<int> get playedEventIndices => _playedSet;

  /// Precompute per-event `(startSec, durationSec)` from aligned audio [keyframes] in
  /// `O(N + K)` time using a single two-pointer sweep over monotonically non-decreasing
  /// keyframes (exact match to `AudioScoreAligner.timeMsForEventIndex`).
  static (List<double> startSec, List<double> durationSec) buildEventTimeSchedule(
    List<AudioSyncKeyframe> keyframes,
    int eventCount,
    int durationMs,
  ) {
    if (keyframes.isEmpty || eventCount <= 0) return (const [], const []);
    final starts = List<double>.filled(eventCount, 0.0);
    final durs = List<double>.filled(eventCount, 0.4);
    final kLen = keyframes.length;
    var kIdx = 0;
    for (var i = 0; i < eventCount; i++) {
      if (i <= keyframes.first.eventIndex) {
        starts[i] = keyframes.first.timeMs / 1000.0;
        continue;
      }
      if (i >= keyframes.last.eventIndex) {
        starts[i] = keyframes.last.timeMs / 1000.0;
        continue;
      }
      while (kIdx + 1 < kLen - 1 && keyframes[kIdx + 1].eventIndex < i) {
        kIdx++;
      }
      final a = keyframes[kIdx];
      final b = keyframes[kIdx + 1];
      if (i >= a.eventIndex && i <= b.eventIndex) {
        final de = b.eventIndex - a.eventIndex;
        final tMs = de <= 0
            ? a.timeMs
            : (a.timeMs + ((i - a.eventIndex) / de) * (b.timeMs - a.timeMs)).round();
        starts[i] = tMs / 1000.0;
      } else {
        starts[i] = AudioScoreAligner.timeMsForEventIndex(keyframes, i) / 1000.0;
      }
    }
    final totalSec = math.max(0.5, durationMs / 1000.0);
    for (var i = 0; i < eventCount; i++) {
      final rawDur = (i < eventCount - 1)
          ? (starts[i + 1] - starts[i])
          : (totalSec - starts[i]);
      durs[i] = rawDur.clamp(0.14, 2.2);
    }
    return (starts, durs);
  }

  static bool get isSupportedPlatform => !kIsWeb && Platform.isAndroid;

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
    if (_disposed) return false;
    if (!isSupportedPlatform) {
      _state = AudioSyncState.error;
      _statusMessage = 'Audio sync & video export is available on Android.';
      _safeNotify();
      return false;
    }

    final loadToken = ++_loadToken;
    await unload();
    if (_disposed || loadToken != _loadToken) return false;
    _audioPath = audioPath;
    _audioName = p.basename(audioPath);
    _timeline = List<ScoreBeatEvent>.unmodifiable(timeline);
    _eventCount = timeline.length;
    _state = AudioSyncState.analyzing;
    _statusMessage = 'Decoding audio...';
    _safeNotify();

    File? tempPcm;
    try {
      final tempDir = await getTemporaryDirectory();
      if (_disposed || loadToken != _loadToken) return false;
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
      if (_disposed || loadToken != _loadToken) return false;
      final decodedDurationMs = (decodeRes?['durationMs'] as num?)?.toInt() ?? 0;

      _statusMessage = 'Listening & mapping notes to score...';
      _safeNotify();

      final pcmPath = tempPcm.path;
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

      // Pass the PCM file path into the Isolate so we never copy 25–50+ MB across isolates.
      final keyframes = await Isolate.run(
        () => AudioScoreAligner.alignPcmFileToScore(
          pcmPath,
          timelineSnapshot,
          decodedDurationMs,
        ),
      );
      if (_disposed || loadToken != _loadToken) return false;

      final loadRes = await _channel.invokeMapMethod<String, dynamic>(
        'loadAudio',
        {'audioPath': audioPath},
      );
      if (_disposed || loadToken != _loadToken) return false;
      final playerDur = (loadRes?['durationMs'] as num?)?.toInt() ?? decodedDurationMs;
      _durationMs = playerDur > 0 ? playerDur : decodedDurationMs;
      _keyframes = keyframes;
      final (starts, durs) = buildEventTimeSchedule(keyframes, timeline.length, _durationMs);
      _eventStartSec = starts;
      _eventDurationSec = durs;
      _positionMs = 0;
      _anchorPosMs = 0;
      _playbackSpeed = 1.0;
      _state = AudioSyncState.ready;
      _statusMessage = 'Synced ${keyframes.length} note anchors';
      setPracticeSectionLoop(activeSection, timeline);
      _updatePositionState(0, notifyScroll: true);
      _safeNotify();
      return true;
    } catch (e) {
      if (!_disposed && loadToken == _loadToken) {
        _state = AudioSyncState.error;
        _statusMessage = 'Audio sync failed: $e';
        _safeNotify();
      }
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
    if (_disposed) return false;
    final loadToken = ++_loadToken;
    await unload();
    if (_disposed || loadToken != _loadToken) return false;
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
        if (_disposed || loadToken != _loadToken) return false;
        final nativeDur = (loadRes?['durationMs'] as num?)?.toInt() ?? 0;
        if (nativeDur > 0) playerDur = nativeDur;
      }
      _durationMs = math.max(500, playerDur);
      _keyframes = keyframes;
      final (starts, durs) = buildEventTimeSchedule(keyframes, timeline.length, _durationMs);
      _eventStartSec = starts;
      _eventDurationSec = durs;
      _positionMs = 0;
      _anchorPosMs = 0;
      _playbackSpeed = 1.0;
      _state = AudioSyncState.ready;
      _statusMessage = 'Sight-reading recorded';
      setPracticeSectionLoop(activeSection, timeline);
      _updatePositionState(0, notifyScroll: true);
      _safeNotify();
      return true;
    } catch (e) {
      if (!_disposed && loadToken == _loadToken) {
        _state = AudioSyncState.error;
        _statusMessage = 'Could not load recording: $e';
        _safeNotify();
      }
      return false;
    }
  }

  /// Change audio playback speed (e.g. `1.0`..`3.0` or slower `0.5`..`0.75`).
  /// Re-anchors the local scroll timer seamlessly so cursor velocity matches the new speed.
  Future<void> setPlaybackSpeed(double speed) async {
    if (_disposed) return;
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
    _safeNotify();
  }

  Future<void> play() async {
    if (_disposed || !hasAudio || isAnalyzing || !isSupportedPlatform) return;
    _playbackEpoch++;
    if (_loopStartMs != null &&
        _loopEndMs != null &&
        (_positionMs < _loopStartMs! || _positionMs >= _loopEndMs!)) {
      await seekTo(_loopStartMs!);
    } else if (_durationMs > 0 && _positionMs >= _durationMs - 100) {
      await seekTo(0);
    }
    if (_disposed || !hasAudio) return;
    if (_playbackSpeed != 1.0) {
      try {
        await _channel.invokeMethod<bool>('setPlaybackSpeed', {'speed': _playbackSpeed});
      } catch (_) {}
    }
    try {
      await _channel.invokeMethod<bool>('playAudio');
    } catch (_) {
      return;
    }
    if (_disposed) return;
    _anchorPosMs = _positionMs;
    _playStopwatch
      ..reset()
      ..start();
    _state = AudioSyncState.playing;
    _startTimers();
    _safeNotify();
  }

  Future<void> pause() async {
    if (_disposed || _state != AudioSyncState.playing) return;
    _playbackEpoch++;
    final currentEst = (_anchorPosMs +
            (_playStopwatch.elapsedMilliseconds * _playbackSpeed).round())
        .clamp(0, math.max(0, _durationMs))
        .toInt();
    _stopTimers();
    _playStopwatch.stop();
    _anchorPosMs = currentEst;
    _positionMs = currentEst;
    _state = AudioSyncState.paused;
    _safeNotify();
    if (isSupportedPlatform) {
      try {
        await _channel.invokeMethod<bool>('pauseAudio');
      } catch (_) {}
    }
  }

  Future<void> togglePlayPause() async {
    if (isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> seekTo(int targetMs) async {
    if (_disposed || !hasAudio || isAnalyzing || !isSupportedPlatform) return;
    final epoch = ++_playbackEpoch;
    final clamped = targetMs.clamp(0, math.max(0, _durationMs)).toInt();
    try {
      await _channel.invokeMethod<bool>('seekAudio', {'positionMs': clamped});
    } catch (_) {
      return;
    }
    if (_disposed || epoch != _playbackEpoch) return;
    _anchorPosMs = clamped;
    _playStopwatch.reset();
    if (isPlaying) _playStopwatch.start();
    _updatePositionState(clamped, notifyScroll: true);
    _safeNotify();
  }

  void _startTimers() {
    _stopTimers();
    // 60 Hz smooth interpolation tick using local stopwatch scaled by playbackSpeed
    _frameTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (_disposed || _state != AudioSyncState.playing) return;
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
      if (_disposed || _state != AudioSyncState.playing || _isWrappingLoop) return;
      final epoch = _playbackEpoch;
      try {
        final info = await _channel.invokeMapMethod<String, dynamic>('getAudioPosition');
        if (_disposed ||
            info == null ||
            _state != AudioSyncState.playing ||
            _isWrappingLoop ||
            epoch != _playbackEpoch) {
          return;
        }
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
            _safeNotify();
          }
          return;
        }
        _anchorPosMs = pos;
        _playStopwatch
          ..reset()
          ..start();
        _safeNotify();
      } catch (_) {}
    });
  }

  Future<void> _wrapAudioLoop() async {
    if (_disposed || _isWrappingLoop) return;
    final start = _loopStartMs;
    if (start == null) return;
    _isWrappingLoop = true;
    try {
      await seekTo(start);
      if (!_disposed) {
        onLoopWrapped?.call();
      }
    } finally {
      _isWrappingLoop = false;
    }
  }

  void _updatePositionState(int posMs, {required bool notifyScroll}) {
    _positionMs = posMs;
    if (_keyframes.isEmpty || _eventCount == 0) return;
    final fracIdx = AudioScoreAligner.fractionalEventIndexAt(_keyframes, posMs);
    _fractionalEventIndex = fracIdx;
    final evIdx = fracIdx.floor().clamp(0, _eventCount - 1);
    _currentPlayheadPosition = AudioScoreAligner.stripPositionForFractionalEvent(
      _timeline,
      fracIdx,
    );
    if (evIdx != _currentEventIndex || _playedSet.isEmpty) {
      final startEv = _keyframes.first.eventIndex.clamp(0, evIdx);
      if (_lastPlayedEvIndex < 0 || evIdx < _lastPlayedEvIndex || _playedSet.isEmpty) {
        _playedSet
          ..clear()
          ..addAll(Iterable<int>.generate(evIdx - startEv + 1, (k) => startEv + k));
      } else {
        for (var i = _lastPlayedEvIndex + 1; i <= evIdx; i++) {
          _playedSet.add(i);
        }
      }
      _lastPlayedEvIndex = evIdx;
      _currentEventIndex = evIdx;
    }
    if (!_disposed) {
      progressTick.value++;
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
    _playbackEpoch++;
    _isWrappingLoop = false;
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
    _eventStartSec = const [];
    _eventDurationSec = const [];
    _currentPlayheadPosition = null;
    _eventCount = 0;
    _currentEventIndex = 0;
    _fractionalEventIndex = 0.0;
    _playedSet.clear();
    _lastPlayedEvIndex = -1;
    _loopStartMs = null;
    _loopEndMs = null;
    _state = AudioSyncState.idle;
    _safeNotify();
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
    if (!isSupportedPlatform) {
      throw UnsupportedError('Video export is supported on Android.');
    }
    if (_audioPath == null) {
      throw StateError('No audio file loaded.');
    }
    if (isPlaying) {
      await pause();
    }

    // Align export resolution to multiples of 16 BEFORE computing layout geometry
    // so Dart layout matches Android MediaCodec encoder dimensions pixel-for-pixel
    // (e.g. 1080 -> 1072 without clipping 8 px off the bottom).
    final alignedWidth = math.max(16, (width ~/ 16) * 16);
    final alignedHeight = math.max(16, (height ~/ 16) * 16);

    // Compute exact horizontal strip geometry for target video resolution (matches viewport layout!)
    const double staveGap = 4.0;
    const double playheadFrac = 0.28;
    final vh = alignedHeight.toDouble();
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
    final baseTotalWidth = math.max(alignedWidth.toDouble(), x - staveGap);

    double docXForFractionalEventIdx(double fracIdx) {
      if (timeline.isEmpty) return 0.0;
      final clamped = fracIdx.clamp(0.0, (timeline.length - 1).toDouble());
      final lo = clamped.floor();
      final hi = math.min(timeline.length - 1, lo + 1);
      final frac = clamped - lo;
      final evA = timeline[lo];
      final sA = evA.segmentIndex.clamp(0, segments.length - 1);
      final xA = segLefts[sA] + evA.segmentFracX * segWidths[sA];
      if (hi == lo || frac <= 1e-6) return xA;
      final evB = timeline[hi];
      final sB = evB.segmentIndex.clamp(0, segments.length - 1);
      final xB = segLefts[sB] + evB.segmentFracX * segWidths[sB];
      return xA + (xB - xA) * frac;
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

    // Build video keyframes relative to startAudioMs with exact interpolated boundary
    // keyframes at t = 0 and t = exportDurationMs (avoiding frame 0->1 camera teleports).
    final videoKeyframes = <Map<String, dynamic>>[];
    final startDocX = docXForFractionalEventIdx(
      AudioScoreAligner.fractionalEventIndexAt(_keyframes, startAudioMs),
    );
    videoKeyframes.add({'timeMs': 0, 'docX': startDocX});
    for (final kf in _keyframes) {
      final relMs = kf.timeMs - startAudioMs;
      if (relMs <= 0 || relMs >= exportDurationMs) continue;
      videoKeyframes.add({
        'timeMs': relMs,
        'docX': docXForFractionalEventIdx(kf.eventIndex.toDouble()),
      });
    }
    final endDocX = docXForFractionalEventIdx(
      AudioScoreAligner.fractionalEventIndexAt(_keyframes, startAudioMs + exportDurationMs),
    );
    videoKeyframes.add({'timeMs': exportDurationMs, 'docX': endDocX});

    // Optional unfilled note outline boxes for the video (O(N + K) precomputed schedule).
    final noteBoxes = <Map<String, dynamic>>[];
    if (showPlayedNoteBoxes && timeline.isNotEmpty) {
      final evTimesMs = _eventStartSec.length == timeline.length
          ? _eventStartSec
          : buildEventTimeSchedule(_keyframes, timeline.length, _durationMs).$1;
      for (var i = 0; i < timeline.length; i++) {
        final ev = timeline[i];
        final evTimeMs = (evTimesMs[i] * 1000.0).round() - startAudioMs;
        if (evTimeMs < 0 || evTimeMs > exportDurationMs) continue;
        final nextTimeMs = (i + 1 < timeline.length)
            ? ((evTimesMs[i + 1] * 1000.0).round() - startAudioMs)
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
        'width': alignedWidth,
        'height': alignedHeight,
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
    _disposed = true;
    _loadToken++;
    _playbackEpoch++;
    _stopTimers();
    _playStopwatch.stop();
    final oldPath = _audioPath;
    final shouldDelete = _ownsAudioFile;
    _audioPath = null;
    _ownsAudioFile = false;
    _state = AudioSyncState.idle;
    if (isSupportedPlatform) {
      unawaited(_channel.invokeMethod<bool>('stopAudio').catchError((_) => false));
    }
    if (shouldDelete && oldPath != null && oldPath.isNotEmpty) {
      unawaited(File(oldPath).delete().catchError((_) => File(oldPath)));
    }
    progressTick.dispose();
    super.dispose();
  }
}
