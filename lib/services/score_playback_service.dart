import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../rendering/stave_strip_framing.dart';

enum ScorePlaybackState { idle, playing, paused }

/// Built-in MP3-free score playback engine that synthesizes piano chords directly from
/// a `.cmusic` score's [ScoreBeatEvent] timeline, smoothly scrolls the sheet at 60 FPS,
/// and drives the color-coded Mini Piano Strip & Synthesia note waterfall.
class ScorePlaybackService extends ChangeNotifier {
  static const MethodChannel _synthChannel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/piano_synth');

  static const int minBpm = 30;
  static const int maxBpm = 240;

  final void Function(double fractionalEventIndex, int discreteEventIndex) onPlaybackFrame;
  final VoidCallback? onLoopWrapped;

  ScorePlaybackState _state = ScorePlaybackState.idle;
  List<ScoreBeatEvent> _timeline = const [];
  List<double> _eventStartBeats = const [];
  List<double> _eventDurationBeats = const [];
  int _bpm;
  int? _loopStartIndex;
  int? _loopEndIndex;

  double _currentBeatPos = 0.0;
  double _fractionalEventIndex = 0.0;
  int _currentEventIndex = 0;
  int _lastTriggeredEventIndex = -1;
  final Set<int> _playedSet = <int>{};
  bool _disposed = false;

  /// High-frequency 60 Hz frame tick for MiniPianoStrip and sheet painters without
  /// triggering full-screen reader widget rebuilds on every 16 ms tick.
  final ValueNotifier<int> frameTick = ValueNotifier<int>(0);

  Timer? _tickTimer;
  final Stopwatch _stopwatch = Stopwatch();
  int _lastTickMs = 0;

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  ScorePlaybackService({
    required this.onPlaybackFrame,
    this.onLoopWrapped,
    int bpm = 100,
  }) : _bpm = bpm.clamp(minBpm, maxBpm);

  ScorePlaybackState get state => _state;
  bool get isPlaying => _state == ScorePlaybackState.playing;
  bool get isPaused => _state == ScorePlaybackState.paused;
  bool get isActive => _state == ScorePlaybackState.playing || _state == ScorePlaybackState.paused;
  int get bpm => _bpm;
  int get currentEventIndex => _currentEventIndex;
  double get fractionalEventIndex => _fractionalEventIndex;
  double get currentBeatPos => _currentBeatPos;
  Set<int> get playedEventIndices => _playedSet;
  List<double> get eventStartBeats => _eventStartBeats;
  List<double> get eventDurationBeats => _eventDurationBeats;

  ScoreBeatEvent? get currentEvent =>
      (_currentEventIndex >= 0 && _currentEventIndex < _timeline.length)
          ? _timeline[_currentEventIndex]
          : null;

  static bool get _useNativeSynth => !kIsWeb && Platform.isAndroid;

  /// Trigger a single preview note or chord on the built-in piano synthesizer.
  static Future<void> previewNotes(
    Iterable<int> midis, {
    int durationMs = 550,
    double velocity = 0.78,
  }) async {
    final list = midis.where((m) => m >= 21 && m <= 108).toList(growable: false);
    if (list.isEmpty || !_useNativeSynth) return;
    try {
      await _synthChannel.invokeMethod<bool>('playChord', {
        'midis': list,
        'durationMs': durationMs,
        'velocity': velocity,
      });
    } catch (_) {}
  }

  /// Estimate musical beat durations for every event in [timeline] using note types
  /// (`whole`, `half`, `quarter`) and horizontal spacing within each stave.
  static (List<double> startBeats, List<double> durationBeats) buildBeatSchedule(
    List<ScoreBeatEvent> timeline,
  ) {
    final n = timeline.length;
    if (n == 0) return (const [], const []);

    // Compute per-segment median inter-event X spacing so relative rhythm tracks engraving density.
    final segGaps = <int, List<double>>{};
    for (var i = 0; i < n - 1; i++) {
      final a = timeline[i];
      final b = timeline[i + 1];
      if (a.segmentIndex == b.segmentIndex) {
        final dx = b.nativeX - a.nativeX;
        if (dx > 2.0) {
          segGaps.putIfAbsent(a.segmentIndex, () => []).add(dx);
        }
      }
    }
    final segMedianGap = <int, double>{};
    for (final entry in segGaps.entries) {
      final sorted = entry.value..sort();
      segMedianGap[entry.key] = math.max(12.0, sorted[sorted.length ~/ 2]);
    }

    final starts = List<double>.filled(n, 0.0);
    final durations = List<double>.filled(n, 1.0);
    double cursorBeat = 0.0;

    for (var i = 0; i < n; i++) {
      final ev = timeline[i];
      starts[i] = cursorBeat;

      // Infer baseline beat duration from notehead types in this chord.
      double noteTypeBeats = 1.0;
      if (ev.notes.isNotEmpty) {
        var hasQuarter = false;
        var hasHalf = false;
        var hasWhole = false;
        for (final note in ev.notes) {
          if (note.noteType == 'whole') {
            hasWhole = true;
          } else if (note.noteType == 'half') {
            hasHalf = true;
          } else {
            hasQuarter = true;
          }
        }
        if (!hasQuarter && hasWhole && !hasHalf) {
          noteTypeBeats = 2.5;
        } else if (!hasQuarter && hasHalf) {
          noteTypeBeats = 1.75;
        }
      }

      double spacingBeats = noteTypeBeats;
      if (i < n - 1 && timeline[i + 1].segmentIndex == ev.segmentIndex) {
        final dx = timeline[i + 1].nativeX - ev.nativeX;
        final med = segMedianGap[ev.segmentIndex] ?? 48.0;
        final ratio = (dx / med).clamp(0.45, 2.2);
        spacingBeats = (0.55 * ratio + 0.45 * noteTypeBeats).clamp(0.42, 2.6);
      }

      durations[i] = spacingBeats;
      cursorBeat += spacingBeats;
    }

    return (starts, durations);
  }

  /// Configure or update the active score timeline and optional loop bounds.
  void setTimeline(
    List<ScoreBeatEvent> timeline, {
    int? loopStartIndex,
    int? loopEndIndex,
  }) {
    _timeline = timeline;
    final (starts, durs) = buildBeatSchedule(timeline);
    _eventStartBeats = starts;
    _eventDurationBeats = durs;
    setLoopBounds(loopStartIndex, loopEndIndex);
    if (_timeline.isEmpty) {
      unawaited(stop());
    } else if (_currentEventIndex >= _timeline.length) {
      _currentEventIndex = _timeline.length - 1;
      _fractionalEventIndex = _currentEventIndex.toDouble();
      _currentBeatPos = _eventStartBeats[_currentEventIndex];
    }
  }

  void setLoopBounds(int? startIndex, int? endIndex) {
    if (_timeline.isEmpty || startIndex == null || endIndex == null) {
      _loopStartIndex = null;
      _loopEndIndex = null;
      return;
    }
    final s = startIndex.clamp(0, _timeline.length - 1);
    final e = endIndex.clamp(0, _timeline.length - 1);
    _loopStartIndex = math.min(s, e);
    _loopEndIndex = math.max(s, e);
  }

  void setBpm(int value) {
    final clamped = value.clamp(minBpm, maxBpm);
    if (_bpm == clamped) return;
    _bpm = clamped;
    _safeNotify();
  }

  /// Start or resume playback from [startIndex] (if provided) or the current event index.
  Future<void> play({
    required List<ScoreBeatEvent> timeline,
    int? startIndex,
    int? loopStartIndex,
    int? loopEndIndex,
  }) async {
    if (_disposed || timeline.isEmpty) return;
    if (!identical(timeline, _timeline)) {
      setTimeline(
        timeline,
        loopStartIndex: loopStartIndex,
        loopEndIndex: loopEndIndex,
      );
    } else {
      setLoopBounds(loopStartIndex, loopEndIndex);
    }

    final minBound = _loopStartIndex ?? 0;
    final maxBound = _loopEndIndex ?? (_timeline.length - 1);
    final outOfBounds = _currentEventIndex < minBound || _currentEventIndex > maxBound;
    final idx = (startIndex ?? _currentEventIndex).clamp(minBound, maxBound);
    final shouldReanchor = _state != ScorePlaybackState.paused || startIndex != null || outOfBounds;

    if (shouldReanchor) {
      _currentEventIndex = idx;
      _fractionalEventIndex = idx.toDouble();
      _currentBeatPos = _eventStartBeats[idx];
      _lastTriggeredEventIndex = -1;
      _playedSet
        ..clear()
        ..add(idx);
    }

    _state = ScorePlaybackState.playing;
    _stopwatch
      ..reset()
      ..start();
    _lastTickMs = 0;

    // Fire the initial beat immediately when starting fresh or re-anchored (avoid
    // double-striking the current chord when resuming mid-beat from pause).
    if (shouldReanchor || _lastTriggeredEventIndex != _currentEventIndex) {
      _triggerEventAudio(_currentEventIndex);
    }
    if (!_disposed) {
      frameTick.value++;
    }
    onPlaybackFrame(_fractionalEventIndex, _currentEventIndex);
    _safeNotify();

    _tickTimer?.cancel();
    _tickTimer = Timer.periodic(const Duration(milliseconds: 16), (_) => _onTick());
  }

  Future<void> pause() async {
    if (_disposed || _state != ScorePlaybackState.playing) return;
    _tickTimer?.cancel();
    _tickTimer = null;
    _stopwatch.stop();
    _state = ScorePlaybackState.paused;
    _safeNotify();
    await _stopSynth();
  }

  Future<void> stop() async {
    _tickTimer?.cancel();
    _tickTimer = null;
    _stopwatch.stop();
    _stopwatch.reset();
    _state = ScorePlaybackState.idle;
    _lastTriggeredEventIndex = -1;
    _playedSet.clear();
    _safeNotify();
    await _stopSynth();
  }

  Future<void> togglePlayPause({
    required List<ScoreBeatEvent> timeline,
    int? startIndex,
    int? loopStartIndex,
    int? loopEndIndex,
  }) async {
    if (_state == ScorePlaybackState.playing) {
      await pause();
    } else {
      await play(
        timeline: timeline,
        startIndex: _state == ScorePlaybackState.paused ? null : startIndex,
        loopStartIndex: loopStartIndex,
        loopEndIndex: loopEndIndex,
      );
    }
  }

  void seekToEventIndex(int index) {
    if (_disposed || _timeline.isEmpty) return;
    final minBound = _loopStartIndex ?? 0;
    final maxBound = _loopEndIndex ?? (_timeline.length - 1);
    final clamped = index.clamp(minBound, maxBound);
    _currentEventIndex = clamped;
    _fractionalEventIndex = clamped.toDouble();
    _currentBeatPos = _eventStartBeats[clamped];
    _lastTriggeredEventIndex = -1;
    _playedSet
      ..clear()
      ..addAll(Iterable<int>.generate(clamped - minBound + 1, (k) => minBound + k));
    if (_state == ScorePlaybackState.playing) {
      _triggerEventAudio(clamped);
    }
    frameTick.value++;
    onPlaybackFrame(_fractionalEventIndex, _currentEventIndex);
    _safeNotify();
  }

  void _onTick() {
    if (_disposed || _state != ScorePlaybackState.playing || _timeline.isEmpty) return;
    final nowMs = _stopwatch.elapsedMilliseconds;
    // Clamp dtMs to <= 100 ms so brief app backgrounding or UI stalls cannot leap
    // past the rest of the score or terminate playback prematurely.
    final dtMs = math.min(100, math.max(0, nowMs - _lastTickMs));
    _lastTickMs = nowMs;
    if (dtMs == 0) return;

    final beatsPerMs = _bpm / 60000.0;
    _currentBeatPos += dtMs * beatsPerMs;

    final minBound = _loopStartIndex ?? 0;
    final maxBound = _loopEndIndex ?? (_timeline.length - 1);
    final endBeat = _eventStartBeats[maxBound] + _eventDurationBeats[maxBound];

    if (_currentBeatPos >= endBeat) {
      if (_loopStartIndex != null && _loopEndIndex != null) {
        // Wrap back to Practice Section loop start!
        _currentEventIndex = minBound;
        _fractionalEventIndex = minBound.toDouble();
        _currentBeatPos = _eventStartBeats[minBound];
        _lastTriggeredEventIndex = -1;
        _playedSet
          ..clear()
          ..add(minBound);
        _triggerEventAudio(minBound);
        frameTick.value++;
        onLoopWrapped?.call();
        onPlaybackFrame(_fractionalEventIndex, _currentEventIndex);
        _safeNotify();
        return;
      } else {
        unawaited(stop());
        return;
      }
    }

    // Advance event index to match currentBeatPos
    final prevIdx = _currentEventIndex.clamp(minBound, maxBound);
    var idx = prevIdx;
    while (idx < maxBound && _currentBeatPos >= _eventStartBeats[idx + 1]) {
      idx++;
    }
    while (idx > minBound && _currentBeatPos < _eventStartBeats[idx]) {
      idx--;
    }

    final segDur = math.max(0.05, _eventDurationBeats[idx]);
    final fracWithin = ((_currentBeatPos - _eventStartBeats[idx]) / segDur).clamp(0.0, 0.999);
    _fractionalEventIndex = idx + fracWithin;

    bool beatChanged = false;
    if (idx != _currentEventIndex || idx != _lastTriggeredEventIndex) {
      // Mark any intermediate beats passed during a frame stall as played.
      if (idx > prevIdx) {
        for (var passed = prevIdx + 1; passed <= idx; passed++) {
          _playedSet.add(passed);
        }
      } else {
        _playedSet.add(idx);
      }
      _currentEventIndex = idx;
      if (idx != _lastTriggeredEventIndex) {
        _triggerEventAudio(idx);
        beatChanged = true;
      }
    }

    frameTick.value++;
    onPlaybackFrame(_fractionalEventIndex, _currentEventIndex);
    // Only notify coarse ChangeNotifier listeners on discrete beat transitions;
    // 60 FPS continuous painters & MiniPianoStrip subscribe to frameTick instead.
    if (beatChanged) {
      _safeNotify();
    }
  }

  void _triggerEventAudio(int index) {
    if (index < 0 || index >= _timeline.length) return;
    _lastTriggeredEventIndex = index;
    final ev = _timeline[index];
    if (ev.midiNotes.isEmpty) return;
    final beatDurMs = ((_eventDurationBeats[index] * 60000.0) / _bpm).round().clamp(160, 2600);
    unawaited(previewNotes(ev.midiNotes, durationMs: (beatDurMs * 1.15).round(), velocity: 0.78));
  }

  Future<void> _stopSynth() async {
    if (!_useNativeSynth) return;
    try {
      await _synthChannel.invokeMethod<bool>('stopAll');
    } catch (_) {}
  }

  @override
  void dispose() {
    _disposed = true;
    _tickTimer?.cancel();
    _tickTimer = null;
    _stopwatch.stop();
    unawaited(_stopSynth());
    frameTick.dispose();
    super.dispose();
  }
}
