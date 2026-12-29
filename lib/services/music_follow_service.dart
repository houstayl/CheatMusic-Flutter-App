import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../rendering/stave_strip_framing.dart';
import 'mic_follow_diagnostics.dart';
import 'midi_note_detector.dart';
import 'sequence_score_follower.dart';

export 'midi_note_detector.dart';
export 'sequence_score_follower.dart';

enum MusicFollowState { idle, listening, error }

enum MusicInputSource { microphone, midi }


/// Captured live sight-reading audio (WAV), sample-accurate tracked hits, and Mic Follow diagnostics.
class SightReadingRecording {
  final String audioPath;
  final int durationMs;
  final List<(int timeMs, int eventIndex)> rawHits;
  final int timelineLength;
  final int initialEventIndex;
  final List<MicDiagnosticTraceEntry> diagnosticTrace;
  final List<MicFollowErrorMarker> flaggedMarkers;
  final MicAudioHealthSummary? audioHealth;

  const SightReadingRecording({
    required this.audioPath,
    required this.durationMs,
    required this.rawHits,
    required this.timelineLength,
    required this.initialEventIndex,
    this.diagnosticTrace = const [],
    this.flaggedMarkers = const [],
    this.audioHealth,
  });
}

/// Live microphone pitch-tracking service that converts mic audio -> discrete exact-MIDI
/// notes -> rhythm-free sequence-history score alignment to smoothly auto-scroll the strip.
/// Optionally records live PCM audio to WAV alongside sample-accurate score keyframes and
/// diagnostic telemetry for offline algorithm tuning.
class MusicFollowService extends ChangeNotifier {
  static const EventChannel _micChannel =
      EventChannel('com.cheatmusic.cheatmusic_reader/mic_pcm');
  static const MethodChannel _midiChannel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/midi');
  static const EventChannel _midiEventsChannel =
      EventChannel('com.cheatmusic.cheatmusic_reader/midi_events');

  final ValueChanged<ScoreBeatEvent> onEventTracked;
  final ValueChanged<ScoreBeatEvent>? onLoopWrapped;
  final bool Function()? limitRecoveryToVisibleProvider;
  final (int, int)? Function()? visibleBoundsProvider;

  MusicFollowState _state = MusicFollowState.idle;
  MusicInputSource _inputSource = MusicInputSource.microphone;
  String _statusMessage = '';
  String _detectedPitchLabel = '';
  Set<int> _activeDetectedMidiNotes = const {};
  Timer? _detectedMidiDecayTimer;
  List<String> _connectedMidiDevices = const [];
  final MidiNoteDetector _detector = MidiNoteDetector();
  final MidiEventAssembler _midiAssembler = MidiEventAssembler();
  SequenceScoreFollower? _follower;
  StreamSubscription<dynamic>? _micSub;
  StreamSubscription<dynamic>? _midiSub;
  Timer? _midiFlushTimer;
  Timer? _autoLoopTimer;
  int? _loopStartIndex;
  int? _loopEndIndex;

  // Live sight-reading & diagnostic recording state (streams raw PCM16 chunks into a WAV file)
  bool _disposed = false;
  int _opToken = 0;
  bool _isRecording = false;
  IOSink? _wavSink;
  String? _recordingPath;
  int _recordedPcmBytes = 0;
  int _lastNotifiedRecSec = -1;
  int _recordingInitialIndex = 0;
  int _recordingTimelineLength = 0;
  final List<(int timeMs, int eventIndex)> _recordedHits = [];
  final List<MicDiagnosticTraceEntry> _diagnosticTrace = [];
  final List<MicFollowErrorMarker> _flaggedMarkers = [];
  int _flagCounter = 0;
  int? _activeDragStartTimeMs;
  int? _activeDragStartEventIndex;
  (int, int)? _activeDragStartVisibleBounds;

  MusicFollowService({
    required this.onEventTracked,
    this.onLoopWrapped,
    this.limitRecoveryToVisibleProvider,
    this.visibleBoundsProvider,
  });

  MusicFollowState get state => _state;
  MusicInputSource get inputSource => _inputSource;
  String get statusMessage => _statusMessage;
  String get detectedPitchLabel => _detectedPitchLabel;
  Set<int> get activeDetectedMidiNotes => _activeDetectedMidiNotes;
  List<String> get connectedMidiDevices => List.unmodifiable(_connectedMidiDevices);
  bool get isListening => _state == MusicFollowState.listening;
  bool get isActive => _state == MusicFollowState.listening;
  bool get isMidiActive => isActive && _inputSource == MusicInputSource.midi;
  bool get isMicActive => isActive && _inputSource == MusicInputSource.microphone;
  bool get isRecording => _isRecording;
  int get flaggedErrorCount => _flaggedMarkers.length;
  int get manualDragCount => _flaggedMarkers.where((m) => m.isManualDrag).length;
  int get recordingDurationMs =>
      ((_recordedPcmBytes ~/ 2) * 1000) ~/ MidiNoteDetector.sampleRate;
  int get currentEventIndex => _follower?.currentIndex ?? 0;
  int get loopCount => _follower?.loopCount ?? 0;
  ScoreBeatEvent? get currentEvent => _follower?.currentEvent;
  Set<int> get matchedEventIndices => _follower?.matchedEventIndices ?? const {};
  Set<int> get skippedEventIndices => _follower?.skippedEventIndices ?? const {};

  static bool get isSupportedPlatform => !kIsWeb && Platform.isAndroid;

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  /// Query currently attached USB/Bluetooth MIDI keyboard names on Android.
  static Future<List<String>> listMidiDevices() async {
    if (!isSupportedPlatform) return const [];
    try {
      final raw = await _midiChannel.invokeListMethod<dynamic>('listDevices');
      return raw?.map((e) => e.toString()).toList(growable: false) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  /// Build a standard 44-byte RIFF/WAVE PCM16 header for [pcmDataBytes] of raw PCM audio.
  static Uint8List buildWavHeader({
    required int pcmDataBytes,
    int sampleRate = MidiNoteDetector.sampleRate,
    int channels = 1,
    int bitsPerSample = 16,
  }) {
    final byteRate = sampleRate * channels * (bitsPerSample ~/ 8);
    final blockAlign = channels * (bitsPerSample ~/ 8);
    final header = Uint8List(44);
    final bd = ByteData.sublistView(header);

    // "RIFF"
    header[0] = 0x52;
    header[1] = 0x49;
    header[2] = 0x46;
    header[3] = 0x46;
    bd.setUint32(4, 36 + pcmDataBytes, Endian.little);
    // "WAVE"
    header[8] = 0x57;
    header[9] = 0x41;
    header[10] = 0x56;
    header[11] = 0x45;
    // "fmt "
    header[12] = 0x66;
    header[13] = 0x6D;
    header[14] = 0x74;
    header[15] = 0x20;
    bd.setUint32(16, 16, Endian.little); // PCM subchunk size
    bd.setUint16(20, 1, Endian.little); // PCM format = 1
    bd.setUint16(22, channels, Endian.little);
    bd.setUint32(24, sampleRate, Endian.little);
    bd.setUint32(28, byteRate, Endian.little);
    bd.setUint16(32, blockAlign, Endian.little);
    bd.setUint16(34, bitsPerSample, Endian.little);
    // "data"
    header[36] = 0x64;
    header[37] = 0x61;
    header[38] = 0x74;
    header[39] = 0x61;
    bd.setUint32(40, pcmDataBytes, Endian.little);

    return header;
  }

  void _setState(MusicFollowState next, [String message = '']) {
    if (_disposed) return;
    _state = next;
    _statusMessage = message;
    _safeNotify();
  }

  /// Configure optional inclusive timeline bounds `[startIndex, endIndex]` for section looping.
  void setLoopBounds(int? startIndex, int? endIndex) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    _loopStartIndex = startIndex;
    _loopEndIndex = endIndex;
    _follower?.setLoopBounds(startIndex, endIndex);
    _safeNotify();
  }

  /// Sync the follower's timeline position when the user manually scrolls the viewport.
  void syncToEventIndex(int index) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    final prevIdx = _follower?.currentIndex ?? 0;
    final visBounds = visibleBoundsProvider?.call();
    _follower?.syncToIndex(index);
    if (_isRecording) {
      final nowMs = recordingDurationMs;
      final ev = _follower?.currentEvent;
      _recordedHits.add((nowMs, index));
      if (index != prevIdx) {
        _diagnosticTrace.add(
          MicDiagnosticTraceEntry(
            timeMs: nowMs,
            type: 'manual_scroll',
            prevEventIndex: prevIdx,
            nextEventIndex: index,
            delta: index - prevIdx,
            visibleBounds: visBounds != null ? [visBounds.$1, visBounds.$2] : null,
            pageIndex: ev?.pageIndex,
            segmentIndex: ev?.segmentIndex,
          ),
        );
      }
    }
    _safeNotify();
  }

  /// Mark the beginning of a user's manual cursor drag so the entire gesture is logged
  /// cleanly as a single ground-truth intervention on [endCursorDrag].
  void beginCursorDrag({int? startEventIndex, int? timeMsOverride}) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    _activeDragStartEventIndex = startEventIndex ?? _follower?.currentIndex ?? 0;
    _activeDragStartTimeMs = timeMsOverride ?? recordingDurationMs;
    _activeDragStartVisibleBounds = visibleBoundsProvider?.call();
  }

  /// Move the follower live while the user is dragging the cursor handle without emitting
  /// intermediate diagnostic trace spam.
  void updateCursorDragPreview(int index) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    _follower?.syncToIndex(index);
    _safeNotify();
  }

  /// Finish a manual cursor drag gesture at [toIndex].
  ///
  /// When recording (or when [recordEvenIfNotRecording] is true in tests) and the cursor
  /// actually moved (`toIndex != fromIdx`), records ONE atomic `cursor_drag` trace entry and
  /// ground-truth [MicFollowErrorMarker] capturing before/after beat, stave, page, visible
  /// screen bounds, drag duration, and recently heard notes. Returns `true` if a drag
  /// intervention was recorded.
  bool endCursorDrag(
    int toIndex, {
    int? timeMsOverride,
    bool recordEvenIfNotRecording = false,
  }) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    final fromIdx = _activeDragStartEventIndex ?? _follower?.currentIndex ?? toIndex;
    final startMs = _activeDragStartTimeMs ?? timeMsOverride ?? recordingDurationMs;
    final boundsBefore = _activeDragStartVisibleBounds ?? visibleBoundsProvider?.call();
    _activeDragStartEventIndex = null;
    _activeDragStartTimeMs = null;
    _activeDragStartVisibleBounds = null;

    _follower?.syncToIndex(toIndex);
    final nowMs = timeMsOverride ?? recordingDurationMs;
    final delta = toIndex - fromIdx;
    var recorded = false;

    if ((_isRecording || recordEvenIfNotRecording) && delta != 0) {
      final tl = _follower?.timeline ?? const <ScoreBeatEvent>[];
      final fromEv = (fromIdx >= 0 && fromIdx < tl.length) ? tl[fromIdx] : null;
      final toEv = (toIndex >= 0 && toIndex < tl.length) ? tl[toIndex] : null;
      final dragDurMs = math.max(0, nowMs - startMs);
      final wasOffScreen = boundsBefore != null
          ? (toIndex < boundsBefore.$1 || toIndex > boundsBefore.$2)
          : null;

      // Capture the last 4 detected notes right before the user started dragging.
      final recentHeard = <String>[];
      for (var i = _diagnosticTrace.length - 1; i >= 0 && recentHeard.length < 4; i--) {
        final e = _diagnosticTrace[i];
        if (e.type == 'detected' && e.label.isNotEmpty && e.timeMs <= startMs + 250) {
          recentHeard.add('${e.label}@${MicFollowDiagnosticExporter.formatTimestamp(e.timeMs)}');
        }
      }
      final orderedRecent = recentHeard.reversed.toList(growable: false);

      // Dragging backward (delta < 0) means cursor was too far ahead; dragging forward (delta > 0)
      // means cursor fell behind / got stuck.
      final inferredIssue = wasOffScreen == true
          ? MicFollowIssueTypes.offScreen
          : (delta < 0 ? MicFollowIssueTypes.jumpedAhead : MicFollowIssueTypes.stuck);

      _recordedHits.add((nowMs, toIndex));
      _flagCounter++;
      _flaggedMarkers.add(
        MicFollowErrorMarker(
          id: 'drag_${nowMs}_$_flagCounter',
          timeMs: nowMs,
          eventIndex: toIndex,
          pageIndex: toEv?.pageIndex ?? 0,
          segmentIndex: toEv?.segmentIndex ?? 0,
          fromEventIndex: fromIdx,
          fromPageIndex: fromEv?.pageIndex,
          fromSegmentIndex: fromEv?.segmentIndex,
          delta: delta,
          heardLabel: _detectedPitchLabel,
          autoDetected: false,
          source: MicFollowMarkerSource.cursorDrag,
          issueType: inferredIssue,
          dragStartTimeMs: startMs,
          dragDurationMs: dragDurMs,
          wasTargetOffScreen: wasOffScreen,
          visibleBoundsBefore: boundsBefore != null ? [boundsBefore.$1, boundsBefore.$2] : null,
          recentHeardNotes: orderedRecent,
        ),
      );
      _diagnosticTrace.add(
        MicDiagnosticTraceEntry(
          timeMs: nowMs,
          type: 'cursor_drag',
          label: _detectedPitchLabel,
          prevEventIndex: fromIdx,
          nextEventIndex: toIndex,
          delta: delta,
          visibleBounds: boundsBefore != null ? [boundsBefore.$1, boundsBefore.$2] : null,
          pageIndex: toEv?.pageIndex,
          segmentIndex: toEv?.segmentIndex,
          dragStartTimeMs: startMs,
          dragDurationMs: dragDurMs,
          wasTargetOffScreen: wasOffScreen,
        ),
      );
      recorded = true;
    } else if (_isRecording) {
      _recordedHits.add((nowMs, toIndex));
    }

    _safeNotify();
    return recorded;
  }

  /// Drop a timestamped user note marker while a recording session is active.
  void flagDiagnosticError({
    String issueType = MicFollowIssueTypes.jumpedAhead,
    String note = '',
  }) {
    if (!_isRecording) return;
    final nowMs = recordingDurationMs;
    final evIdx = currentEventIndex;
    final ev = currentEvent;
    _flagCounter++;
    _flaggedMarkers.add(
      MicFollowErrorMarker(
        id: 'user_${nowMs}_$_flagCounter',
        timeMs: nowMs,
        eventIndex: evIdx,
        pageIndex: ev?.pageIndex ?? 0,
        segmentIndex: ev?.segmentIndex ?? 0,
        heardLabel: _detectedPitchLabel,
        autoDetected: false,
        source: MicFollowMarkerSource.manualNote,
        issueType: issueType,
        note: note,
      ),
    );
    _diagnosticTrace.add(
      MicDiagnosticTraceEntry(
        timeMs: nowMs,
        type: 'error_flag',
        label: _detectedPitchLabel,
        prevEventIndex: evIdx,
        nextEventIndex: evIdx,
        delta: 0,
        pageIndex: ev?.pageIndex,
        segmentIndex: ev?.segmentIndex,
      ),
    );
    _safeNotify();
  }

  /// Update the active score timeline (e.g. after editing notes or changing stave padding).
  void updateTimeline(
    List<ScoreBeatEvent> timeline, {
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
    bool clearLoopBounds = false,
  }) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    if (clearLoopBounds) {
      _loopStartIndex = null;
      _loopEndIndex = null;
    } else {
      if (loopStartIndex != null) _loopStartIndex = loopStartIndex;
      if (loopEndIndex != null) _loopEndIndex = loopEndIndex;
    }
    _follower = SequenceScoreFollower(
      timeline,
      initialIndex: initialIndex,
      loopStartIndex: _loopStartIndex,
      loopEndIndex: _loopEndIndex,
    );
  }

  Future<void> start({
    required List<ScoreBeatEvent> timeline,
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
  }) async {
    if (_disposed) return;
    if (!isSupportedPlatform) {
      _setState(MusicFollowState.error, 'Live mic auto-scroll is available on Android.');
      return;
    }
    if (timeline.isEmpty) {
      _setState(MusicFollowState.error, 'No labeled notes in this score to follow.');
      return;
    }

    final token = ++_opToken;
    final perm = await Permission.microphone.request();
    if (_disposed || token != _opToken) return;
    if (!perm.isGranted) {
      _setState(MusicFollowState.error, 'Microphone permission denied.');
      return;
    }

    await stop();
    if (_disposed) return;
    final startToken = ++_opToken;
    _inputSource = MusicInputSource.microphone;
    _detector.reset();
    _loopStartIndex = loopStartIndex;
    _loopEndIndex = loopEndIndex;
    _follower = SequenceScoreFollower(
      timeline,
      initialIndex: initialIndex,
      loopStartIndex: loopStartIndex,
      loopEndIndex: loopEndIndex,
    );
    _detectedPitchLabel = '';

    try {
      _micSub = _micChannel.receiveBroadcastStream().listen(
        _onPcmChunk,
        onError: (Object err) {
          if (_disposed || startToken != _opToken) return;
          unawaited(_finalizeWavFile());
          _isRecording = false;
          _setState(MusicFollowState.error, 'Mic error: $err');
          unawaited(_micSub?.cancel());
          _micSub = null;
        },
        cancelOnError: true,
      );
      _setState(MusicFollowState.listening, 'Listening for music...');
    } catch (e) {
      _setState(MusicFollowState.error, 'Could not start mic listener: $e');
    }
  }

  /// Start live USB / Bluetooth MIDI keyboard score following (no mic permission required).
  Future<void> startMidi({
    required List<ScoreBeatEvent> timeline,
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
  }) async {
    if (_disposed) return;
    if (!isSupportedPlatform) {
      _setState(MusicFollowState.error, 'USB & Bluetooth MIDI input is available on Android.');
      return;
    }
    if (timeline.isEmpty) {
      _setState(MusicFollowState.error, 'No labeled notes in this score to follow.');
      return;
    }

    await stop();
    if (_disposed) return;
    final startToken = ++_opToken;
    _inputSource = MusicInputSource.midi;
    _midiAssembler.reset();
    _loopStartIndex = loopStartIndex;
    _loopEndIndex = loopEndIndex;
    _follower = SequenceScoreFollower(
      timeline,
      initialIndex: initialIndex,
      loopStartIndex: loopStartIndex,
      loopEndIndex: loopEndIndex,
    );
    _detectedPitchLabel = '';
    final devices = await listMidiDevices();
    if (_disposed || startToken != _opToken) return;
    _connectedMidiDevices = devices;

    try {
      _midiSub = _midiEventsChannel.receiveBroadcastStream().listen(
        _onMidiEvent,
        onError: (Object err) {
          if (_disposed || startToken != _opToken) return;
          _setState(MusicFollowState.error, 'MIDI error: $err');
          unawaited(_midiSub?.cancel());
          _midiSub = null;
        },
        cancelOnError: true,
      );
      final msg = _connectedMidiDevices.isEmpty
          ? 'Waiting for USB or Bluetooth MIDI keyboard...'
          : 'MIDI connected: ${_connectedMidiDevices.join(", ")}';
      _setState(MusicFollowState.listening, msg);
    } catch (e) {
      _setState(MusicFollowState.error, 'Could not start MIDI listener: $e');
    }
  }

  /// Start live sight-reading recording: opens the WAV file BEFORE subscribing to the mic
  /// stream so initial PCM frames are never dropped and cancelled starts never leak handles.
  Future<bool> startRecording({
    required List<ScoreBeatEvent> timeline,
    required String outputWavPath,
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
  }) async {
    if (_disposed) return false;
    if (!isSupportedPlatform) {
      _setState(MusicFollowState.error, 'Live mic auto-scroll is available on Android.');
      return false;
    }
    if (timeline.isEmpty) {
      _setState(MusicFollowState.error, 'No labeled notes in this score to follow.');
      return false;
    }

    final token = ++_opToken;
    final perm = await Permission.microphone.request();
    if (_disposed || token != _opToken) return false;
    if (!perm.isGranted) {
      _setState(MusicFollowState.error, 'Microphone permission denied.');
      return false;
    }

    await stop();
    if (_disposed) return false;
    final startToken = ++_opToken;

    IOSink? sink;
    try {
      final outFile = File(outputWavPath);
      await outFile.parent.create(recursive: true);
      sink = outFile.openWrite(mode: FileMode.write);
      sink.add(buildWavHeader(pcmDataBytes: 0));

      _inputSource = MusicInputSource.microphone;
      _detector.reset();
      _loopStartIndex = loopStartIndex;
      _loopEndIndex = loopEndIndex;
      _follower = SequenceScoreFollower(
        timeline,
        initialIndex: initialIndex,
        loopStartIndex: loopStartIndex,
        loopEndIndex: loopEndIndex,
      );
      _detectedPitchLabel = '';

      _wavSink = sink;
      _recordingPath = outputWavPath;
      _recordedPcmBytes = 0;
      _lastNotifiedRecSec = 0;
      _recordingInitialIndex = _follower?.currentIndex ?? initialIndex;
      _recordingTimelineLength = timeline.length;
      _recordedHits
        ..clear()
        ..add((0, _recordingInitialIndex));
      _diagnosticTrace.clear();
      _flaggedMarkers.clear();
      _flagCounter = 0;
      _isRecording = true;

      _micSub = _micChannel.receiveBroadcastStream().listen(
        _onPcmChunk,
        onError: (Object err) {
          if (_disposed || startToken != _opToken) return;
          unawaited(_finalizeWavFile());
          _isRecording = false;
          _setState(MusicFollowState.error, 'Mic error: $err');
          unawaited(_micSub?.cancel());
          _micSub = null;
        },
        cancelOnError: true,
      );
      _setState(MusicFollowState.listening, 'Recording sight-reading...');
      return true;
    } catch (e) {
      if (sink != null && identical(_wavSink, sink)) {
        _wavSink = null;
      }
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      _isRecording = false;
      _recordingPath = null;
      try {
        final f = File(outputWavPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
      await stop();
      _setState(MusicFollowState.error, 'Could not start recording: $e');
      return false;
    }
  }

  /// Stop an active sight-reading recording, finalize the WAV header on disk, and return
  /// the captured audio path, keyframes, and full Mic Follow diagnostic trace.
  Future<SightReadingRecording?> stopRecording() async {
    if (!_isRecording) {
      await stop();
      return null;
    }
    final path = _recordingPath;
    final durMs = recordingDurationMs;
    final hits = List<(int, int)>.from(_recordedHits);
    final trace = List<MicDiagnosticTraceEntry>.from(_diagnosticTrace);
    final markers = List<MicFollowErrorMarker>.from(_flaggedMarkers);
    final audioHealth = _inputSource == MusicInputSource.microphone
        ? _detector.buildAudioHealthSummary()
        : null;
    final tlLen = _recordingTimelineLength;
    final initIdx = _recordingInitialIndex;
    if (hits.isEmpty || hits.last.$1 < durMs) {
      hits.add((durMs, currentEventIndex));
    }

    await stop();

    if (path == null || durMs < 200) {
      if (path != null) {
        try {
          await File(path).delete();
        } catch (_) {}
      }
      return null;
    }
    return SightReadingRecording(
      audioPath: path,
      durationMs: durMs,
      rawHits: hits,
      timelineLength: tlLen,
      initialEventIndex: initIdx,
      diagnosticTrace: trace,
      flaggedMarkers: markers,
      audioHealth: audioHealth,
    );
  }

  Future<void> _finalizeWavFile() async {
    final sink = _wavSink;
    final path = _recordingPath;
    final pcmBytes = _recordedPcmBytes;
    _wavSink = null;
    if (sink == null) return;
    try {
      await sink.flush();
      await sink.close();
      if (path != null && path.isNotEmpty) {
        final raf = await File(path).open(mode: FileMode.append);
        try {
          await raf.setPosition(0);
          await raf.writeFrom(buildWavHeader(pcmDataBytes: pcmBytes));
          await raf.flush();
        } finally {
          await raf.close();
        }
      }
    } catch (_) {}
  }

  void _scheduleAutoLoopWrap() {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = Timer(const Duration(milliseconds: 650), () {
      if (_disposed || _state != MusicFollowState.listening) return;
      final follower = _follower;
      if (follower == null || !follower.isAtCompletedLoopEnd) return;
      final prevIdx = follower.currentIndex;
      final startEv = follower.resetToLoopStart(incrementLoop: true);
      if (startEv != null) {
        if (_isRecording) {
          _diagnosticTrace.add(
            MicDiagnosticTraceEntry(
              timeMs: recordingDurationMs,
              type: 'loop_wrap',
              prevEventIndex: prevIdx,
              nextEventIndex: startEv.index,
              delta: startEv.index - prevIdx,
              didWrap: true,
              pageIndex: startEv.pageIndex,
              segmentIndex: startEv.segmentIndex,
            ),
          );
        }
        onLoopWrapped?.call(startEv);
        onEventTracked(startEv);
        _safeNotify();
      }
    });
  }

  void _onMidiEvent(dynamic raw) {
    if (_disposed || _state != MusicFollowState.listening || raw is! Map) return;
    final type = raw['type']?.toString() ?? '';
    if (type == 'devices') {
      final devs = (raw['devices'] as List?)?.map((e) => e.toString()).toList(growable: false) ??
          const <String>[];
      _connectedMidiDevices = devs;
      _statusMessage = devs.isEmpty
          ? 'Waiting for USB or Bluetooth MIDI keyboard...'
          : 'MIDI connected: ${devs.join(", ")}';
      _safeNotify();
      return;
    }

    if (type == 'note_on' || type == 'note_off') {
      final note = (raw['note'] as num?)?.toInt();
      final velocity = (raw['velocity'] as num?)?.toInt() ?? 0;
      if (note == null) return;
      final tsMs = (raw['timestampMs'] as num?)?.toInt();
      processMidiNoteMessage(
        isNoteOn: type == 'note_on' && velocity > 0,
        midiNote: note,
        velocity: velocity,
        nowOverride: tsMs != null && tsMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(tsMs)
            : null,
      );
    }
  }

  /// Process one MIDI Note On / Note Off message through [MidiEventAssembler] and the active
  /// [SequenceScoreFollower]. Exposed for deterministic unit tests as well as live MIDI input.
  void processMidiNoteMessage({
    required bool isNoteOn,
    required int midiNote,
    int velocity = 100,
    DateTime? nowOverride,
    bool flushImmediately = false,
  }) {
    if (_disposed) return;
    final immediate = _midiAssembler.handleNote(
      isNoteOn: isNoteOn,
      midiNote: midiNote,
      velocity: velocity,
      nowOverride: nowOverride,
    );

    final nextLabel = _midiAssembler.activeLabel;
    final nextHeld = _midiAssembler.heldNotes;
    final changed = nextLabel != _detectedPitchLabel ||
        nextHeld.length != _activeDetectedMidiNotes.length ||
        !nextHeld.containsAll(_activeDetectedMidiNotes);
    if (changed) {
      _detectedPitchLabel = nextLabel;
      _activeDetectedMidiNotes = nextHeld;
      _safeNotify();
    }

    if (immediate != null) {
      _dispatchPlayedEvent(immediate, nowOverride: nowOverride);
    }

    if (isNoteOn && velocity > 0) {
      if (flushImmediately) {
        _midiFlushTimer?.cancel();
        _midiFlushTimer = null;
        final flushed = _midiAssembler.flushPending();
        if (flushed != null) {
          _dispatchPlayedEvent(flushed, nowOverride: nowOverride);
        }
      } else if (_midiFlushTimer == null || !_midiFlushTimer!.isActive) {
        // Do not restart an active chord-window timer when subsequent notes of a
        // chord arrive so chord latency remains bounded at chordWindowMs.
        _midiFlushTimer = Timer(
          const Duration(milliseconds: MidiEventAssembler.chordWindowMs),
          () {
            _midiFlushTimer = null;
            if (_disposed || _state != MusicFollowState.listening) return;
            final flushed = _midiAssembler.flushPending();
            if (flushed != null) {
              _dispatchPlayedEvent(flushed);
            }
          },
        );
      }
    }
  }

  void _onPcmChunk(dynamic raw) {
    if (_disposed || _state != MusicFollowState.listening || raw is! Uint8List) return;

    if (_isRecording && _wavSink != null) {
      try {
        _wavSink!.add(raw);
        _recordedPcmBytes += raw.length;
        final sec = recordingDurationMs ~/ 1000;
        if (sec != _lastNotifiedRecSec) {
          _lastNotifiedRecSec = sec;
          _safeNotify();
        }
      } catch (_) {}
    }

    final playedEvent = _detector.pushPcm16Bytes(raw);

    final nextLabel = _detector.currentActiveLabel;
    if (playedEvent != null && playedEvent.midiNotes.isNotEmpty) {
      _activeDetectedMidiNotes = Set<int>.unmodifiable(playedEvent.midiNotes);
      _detectedMidiDecayTimer?.cancel();
      _detectedMidiDecayTimer = Timer(const Duration(milliseconds: 480), () {
        if (_disposed) return;
        if (_activeDetectedMidiNotes.isNotEmpty) {
          _activeDetectedMidiNotes = const {};
          _safeNotify();
        }
      });
      _detectedPitchLabel = nextLabel;
      _safeNotify();
    } else if (nextLabel != _detectedPitchLabel) {
      _detectedPitchLabel = nextLabel;
      _safeNotify();
    }

    if (playedEvent != null) {
      _dispatchPlayedEvent(playedEvent);
    }
  }

  void _dispatchPlayedEvent(DetectedPlayedEvent playedEvent, {DateTime? nowOverride}) {
    if (_disposed) return;
    final follower = _follower;
    if (follower == null) return;
    final prevIdx = follower.currentIndex;
    final limitVis = limitRecoveryToVisibleProvider?.call() ?? false;
    final visBounds = visibleBoundsProvider?.call();
    final matched = follower.processPlayedEvent(
      playedEvent,
      nowOverride: nowOverride,
      limitRecoveryToVisible: limitVis,
      visibleBounds: limitVis ? visBounds : null,
      acousticMicInput: _inputSource == MusicInputSource.microphone,
    );

    if (_isRecording) {
      final tl = follower.timeline;
      final expectedPrev = (prevIdx >= 0 && prevIdx < tl.length)
          ? (tl[prevIdx].midiNotes.toList()..sort())
          : const <int>[];
      final expectedNext = (matched != null)
          ? (matched.midiNotes.toList()..sort())
          : (prevIdx + 1 < tl.length
              ? (tl[prevIdx + 1].midiNotes.toList()..sort())
              : const <int>[]);
      _diagnosticTrace.add(
        MicDiagnosticTraceEntry(
          timeMs: recordingDurationMs,
          type: 'detected',
          newMidiNotes: (playedEvent.newMidiNotes.toList()..sort()),
          allMidiNotes: (playedEvent.midiNotes.toList()..sort()),
          label: playedEvent.label,
          rms: _inputSource == MusicInputSource.microphone ? _detector.lastFrameRms : null,
          maxMag: _inputSource == MusicInputSource.microphone ? _detector.lastFrameMaxMag : null,
          tonality: _inputSource == MusicInputSource.microphone
              ? _detector.lastFrameTonality
              : null,
          peakPowerRatio: _inputSource == MusicInputSource.microphone
              ? _detector.lastFramePeakPowerRatio
              : null,
          prevEventIndex: prevIdx,
          nextEventIndex: matched?.index,
          delta: matched != null ? matched.index - prevIdx : 0,
          bestCandidateIndex: follower.lastBestCandidateIndex,
          bestCandidateSim: follower.lastBestCandidateSim,
          currentIndexSim: follower.lastCurrentIndexSim,
          nextIndexSim: follower.lastNextIndexSim,
          stalledCount: follower.stalledEventCount,
          didRelocalize: follower.didRelocalizeOnLastStep,
          didWrap: follower.didWrapOnLastStep,
          visibleBounds: visBounds != null ? [visBounds.$1, visBounds.$2] : null,
          expectedPrevMidis: expectedPrev,
          expectedNextMidis: expectedNext,
          pageIndex: matched?.pageIndex ??
              (prevIdx >= 0 && prevIdx < tl.length ? tl[prevIdx].pageIndex : null),
          segmentIndex: matched?.segmentIndex ??
              (prevIdx >= 0 && prevIdx < tl.length ? tl[prevIdx].segmentIndex : null),
        ),
      );
    }

    if (matched != null) {
      if (_isRecording) {
        _recordedHits.add((recordingDurationMs, matched.index));
      }
      if (follower.didWrapOnLastStep) {
        _autoLoopTimer?.cancel();
        _autoLoopTimer = null;
        onLoopWrapped?.call(matched);
      }
      onEventTracked(matched);
      if (follower.isAtCompletedLoopEnd) {
        _scheduleAutoLoopWrap();
      } else {
        _autoLoopTimer?.cancel();
        _autoLoopTimer = null;
      }
      _safeNotify();
    }
  }

  Future<void> stop() async {
    _opToken++;
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    _midiFlushTimer?.cancel();
    _midiFlushTimer = null;
    _detectedMidiDecayTimer?.cancel();
    _detectedMidiDecayTimer = null;
    _activeDetectedMidiNotes = const {};
    await _micSub?.cancel();
    _micSub = null;
    await _midiSub?.cancel();
    _midiSub = null;
    _midiAssembler.reset();
    await _finalizeWavFile();
    final wasRec = _isRecording;
    _isRecording = false;
    _recordingPath = null;
    _recordedPcmBytes = 0;
    _lastNotifiedRecSec = -1;
    _recordedHits.clear();
    _diagnosticTrace.clear();
    _flaggedMarkers.clear();
    _flagCounter = 0;
    _activeDragStartTimeMs = null;
    _activeDragStartEventIndex = null;
    _activeDragStartVisibleBounds = null;
    _detectedPitchLabel = '';
    if (_state != MusicFollowState.idle) {
      _setState(MusicFollowState.idle, '');
    } else if (wasRec) {
      _safeNotify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _opToken++;
    _state = MusicFollowState.idle;
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    _midiFlushTimer?.cancel();
    _midiFlushTimer = null;
    _detectedMidiDecayTimer?.cancel();
    _detectedMidiDecayTimer = null;
    unawaited(_finalizeWavFile());
    unawaited(_micSub?.cancel());
    _micSub = null;
    unawaited(_midiSub?.cancel());
    _midiSub = null;
    super.dispose();
  }
}
