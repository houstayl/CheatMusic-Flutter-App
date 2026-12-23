import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../rendering/stave_strip_framing.dart';
import 'mic_follow_diagnostics.dart';

enum MusicFollowState { idle, listening, error }

enum MusicInputSource { microphone, midi }

/// Assembles raw MIDI Note On / Note Off messages from a USB or Bluetooth keyboard into
/// discrete [DetectedPlayedEvent] chord/note events with zero audio-FFT latency.
class MidiEventAssembler {
  final Set<int> _heldNotes = <int>{};
  final Set<int> _pendingNewNotes = <int>{};
  DateTime? _pendingStart;

  /// Chord grouping window: notes struck within this window are batched into one chord event.
  static const int chordWindowMs = 35;

  Set<int> get heldNotes => Set<int>.unmodifiable(_heldNotes);

  String get activeLabel {
    if (_heldNotes.isEmpty) return '';
    final sorted = _heldNotes.toList()..sort();
    return sorted.take(3).map(DetectedPlayedEvent.midiToName).join(' ');
  }

  void reset() {
    _heldNotes.clear();
    _pendingNewNotes.clear();
    _pendingStart = null;
  }

  /// Record a MIDI Note On (`isNoteOn == true`, `velocity > 0`) or Note Off.
  ///
  /// Returns an immediate [DetectedPlayedEvent] when the previous pending chord window has
  /// elapsed before this new attack; callers using live streams should also schedule a
  /// [chordWindowMs] flush timer calling [flushPending] so standalone notes fire promptly.
  DetectedPlayedEvent? handleNote({
    required bool isNoteOn,
    required int midiNote,
    int velocity = 100,
    DateTime? nowOverride,
  }) {
    final now = nowOverride ?? DateTime.now();
    if (midiNote < 0 || midiNote > 127) return null;

    if (!isNoteOn || velocity <= 0) {
      _heldNotes.remove(midiNote);
      return null;
    }

    DetectedPlayedEvent? emitted;
    if (_pendingNewNotes.isNotEmpty && _pendingStart != null) {
      final elapsed = now.difference(_pendingStart!).inMilliseconds;
      if (elapsed > chordWindowMs) {
        emitted = flushPending();
      }
    }

    _heldNotes.add(midiNote);
    _pendingNewNotes.add(midiNote);
    _pendingStart ??= now;
    return emitted;
  }

  /// Flush any pending struck MIDI notes as one discrete [DetectedPlayedEvent].
  DetectedPlayedEvent? flushPending() {
    if (_pendingNewNotes.isEmpty) return null;
    final struck = Set<int>.from(_pendingNewNotes);
    final held = Set<int>.from(_heldNotes)..addAll(struck);
    final pcs = struck.map((m) => ((m % 12) + 12) % 12).toSet();
    final sorted = struck.toList()..sort();
    _pendingNewNotes.clear();
    _pendingStart = null;
    return DetectedPlayedEvent(
      midiNotes: held,
      newMidiNotes: struck,
      pitchClasses: pcs,
      label: sorted.take(3).map(DetectedPlayedEvent.midiToName).join(' '),
    );
  }
}

/// One discrete played note or chord detected from live microphone or MIDI input.
class DetectedPlayedEvent {
  /// Notes that were **newly struck** on this beat (never stale sustained notes from earlier beats!).
  final Set<int> newMidiNotes;

  /// All currently sounding MIDI notes (newly struck + still-sustained notes).
  final Set<int> midiNotes;

  /// Pitch classes (`0..11`) corresponding to [newMidiNotes].
  final Set<int> pitchClasses;

  /// Human-readable label (e.g. `C4` or `C3 E4`).
  final String label;

  const DetectedPlayedEvent({
    required this.midiNotes,
    Set<int>? newMidiNotes,
    required this.pitchClasses,
    required this.label,
  }) : newMidiNotes = newMidiNotes ?? midiNotes;

  static const List<String> pitchNames = [
    'C',
    'C♯',
    'D',
    'D♯',
    'E',
    'F',
    'F♯',
    'G',
    'G♯',
    'A',
    'A♯',
    'B',
  ];

  static String midiToName(int midi) {
    final pc = ((midi % 12) + 12) % 12;
    final octave = (midi ~/ 12) - 1;
    return '${pitchNames[pc]}$octave';
  }
}

/// Converts raw 22050 Hz PCM audio into discrete exact-MIDI played note/chord events
/// using iterative harmonic-cancelling pitch detection + two-hand-safe onset/release tracking.
///
/// Key improvements for two-hand piano playing:
/// - **Separates `newMidiNotes` from held/sustained notes**: a sustained left-hand chord or
///   pedal ring-out will NOT cause future beats to falsely trigger.
/// - **Acoustic-beating hysteresis** (~320 ms release + per-note cooldown): prevents sustained
///   polyphonic notes from flickering off and re-triggering as fake new notes.
/// - **Strict polyphonic harmonic cancellation**: suppresses `2f..6f` overtones cleanly.
class MidiNoteDetector {
  static const int sampleRate = 22050;
  static const int fftSize = 4096;
  static const int minMidi = 36; // C2 (65.4 Hz)
  static const int maxMidi = 96; // C7 (2093 Hz)

  final Float64List _ring = Float64List(fftSize);
  int _ringWrite = 0;
  int _samplesBuffered = 0;

  final Float64List _window = Float64List(fftSize);
  final Float64List _real = Float64List(fftSize);
  final Float64List _imag = Float64List(fftSize);
  final Float64List _mag = Float64List(fftSize ~/ 2);
  final Int32List _bitRev = Int32List(fftSize);

  // Per-note stability, hold, spectral onset, and release hysteresis tracking.
  final Map<int, int> _candidateFrames = {};
  final Set<int> _activeNotes = {};
  final Map<int, int> _missingFrames = {};
  final Map<int, int> _lastActivatedFrame = {};
  final Float64List _prevMidiEnergy = Float64List(128);
  int _frameIndex = 0;

  /// Latest human-readable label of currently heard note(s), e.g. `C4` or `C3 E4`.
  String currentActiveLabel = '';
  double lastFrameRms = 0.0;
  double lastFrameMaxMag = 0.0;

  MidiNoteDetector() {
    for (var i = 0; i < fftSize; i++) {
      _window[i] = 0.5 * (1.0 - math.cos(2.0 * math.pi * i / (fftSize - 1)));
    }
    final bits = (math.log(fftSize) / math.ln2).round();
    for (var i = 0; i < fftSize; i++) {
      int rev = 0;
      int x = i;
      for (var b = 0; b < bits; b++) {
        rev = (rev << 1) | (x & 1);
        x >>= 1;
      }
      _bitRev[i] = rev;
    }
  }

  void reset() {
    _ring.fillRange(0, fftSize, 0.0);
    _prevMidiEnergy.fillRange(0, _prevMidiEnergy.length, 0.0);
    _ringWrite = 0;
    _samplesBuffered = 0;
    _candidateFrames.clear();
    _activeNotes.clear();
    _missingFrames.clear();
    _lastActivatedFrame.clear();
    _frameIndex = 0;
    currentActiveLabel = '';
    lastFrameRms = 0.0;
    lastFrameMaxMag = 0.0;
  }

  static double midiToHz(int midi) => 440.0 * math.pow(2.0, (midi - 69) / 12.0);

  /// Feed normalized `[-1..1]` samples (typically 1024 samples = ~46 ms hop).
  /// Returns a new [DetectedPlayedEvent] ONLY when genuinely new note(s) are struck.
  DetectedPlayedEvent? pushSamples(List<double> samples) {
    for (var i = 0; i < samples.length; i++) {
      _ring[_ringWrite] = samples[i];
      _ringWrite = (_ringWrite + 1) & (fftSize - 1);
    }
    _samplesBuffered = math.min(fftSize, _samplesBuffered + samples.length);
    if (_samplesBuffered < fftSize ~/ 2) return null;

    _frameIndex++;

    double sumSq = 0.0;
    for (var i = 0; i < fftSize; i++) {
      final s = _ring[(_ringWrite + i) & (fftSize - 1)];
      sumSq += s * s;
      _real[i] = s * _window[i];
      _imag[i] = 0.0;
    }
    final rms = math.sqrt(sumSq / fftSize);
    lastFrameRms = rms;

    // Silence gate: release held notes cleanly after quiet frames.
    if (rms < 0.008) {
      lastFrameMaxMag = 0.0;
      _candidateFrames.clear();
      for (var m = minMidi; m <= maxMidi; m++) {
        _prevMidiEnergy[m] *= 0.5;
      }
      for (final m in _activeNotes.toList()) {
        final miss = (_missingFrames[m] ?? 0) + 1;
        if (miss >= 2) {
          _activeNotes.remove(m);
          _missingFrames.remove(m);
        } else {
          _missingFrames[m] = miss;
        }
      }
      if (_activeNotes.isEmpty) {
        currentActiveLabel = '';
      }
      return null;
    }

    _fftInPlace(_real, _imag);

    final half = fftSize ~/ 2;
    double maxMag = 0.0;
    for (var k = 1; k < half; k++) {
      final m = math.sqrt(_real[k] * _real[k] + _imag[k] * _imag[k]);
      _mag[k] = m;
      if (m > maxMag) maxMag = m;
    }
    lastFrameMaxMag = maxMag;

    if (maxMag < 1e-4) return null;

    // Scale-invariant spectral tonality (crest factor): real piano notes concentrate energy in
    // harmonic peaks (median maxMag/rms ~830, p1 ~198), whereas hammer thumps, pedal clicks,
    // speech, and room noise smear energy across all bins (maxMag/rms ~30..170).
    final tonality = maxMag / math.max(1e-6, rms);
    if (tonality < 180.0) {
      _candidateFrames.clear();
      return null;
    }

    final binHz = sampleRate / fftSize;
    double rawMidiEnergy(int midi) {
      final f0 = midiToHz(midi);
      final c = f0 / binHz;
      final hs = math.max(1, (c * 0.025).ceil());
      final lo = (c.round() - hs).clamp(1, half - 1);
      final hi = (c.round() + hs).clamp(1, half - 1);
      double best = 0.0;
      for (var k = lo; k <= hi; k++) {
        if (_mag[k] > best) best = _mag[k];
      }
      return best;
    }

    // Extract up to 4 fundamental MIDI pitches via iterative harmonic cancellation.
    final frameDetected = _extractFundamentalMidis(_mag, maxMag);

    // Per-note onset and re-attack tracking:
    // - Confirm new notes in 1 frame on a clean tonal sharp attack (catches fast 16th notes),
    //   or 2 consecutive frames on a gentler onset to reject hammer-strike transients.
    // - Detect repeated strikes on an already-active note strictly via its own spectral surge,
    //   never dumping unrelated decaying notes from _activeNotes.
    final newlyActivated = <int>{};
    for (final m in frameDetected) {
      _missingFrames.remove(m);
      final eNow = rawMidiEnergy(m);
      final ePrev = _prevMidiEnergy[m];
      final isSharpNoteAttack =
          tonality >= 360.0 && eNow > ePrev * 1.9 && eNow > maxMag * 0.22;

      if (!_activeNotes.contains(m)) {
        final streak = (_candidateFrames[m] ?? 0) + 1;
        _candidateFrames[m] = streak;
        if (streak >= 2 || isSharpNoteAttack) {
          _activeNotes.add(m);
          final lastAct = _lastActivatedFrame[m];
          if (lastAct == null || (_frameIndex - lastAct) >= 4 || isSharpNoteAttack) {
            newlyActivated.add(m);
            _lastActivatedFrame[m] = _frameIndex;
          }
        }
      } else {
        final lastAct = _lastActivatedFrame[m] ?? -100;
        if (isSharpNoteAttack && (_frameIndex - lastAct) >= 4) {
          newlyActivated.add(m);
          _lastActivatedFrame[m] = _frameIndex;
        }
      }
    }

    for (var m = minMidi; m <= maxMidi; m++) {
      final eNow = rawMidiEnergy(m);
      _prevMidiEnergy[m] = _prevMidiEnergy[m] * 0.55 + eNow * 0.45;
    }

    // Decay candidates not seen in this frame.
    for (final m in _candidateFrames.keys.toList()) {
      if (!frameDetected.contains(m)) {
        _candidateFrames.remove(m);
      }
    }

    // Release active notes after 4 consecutive missing frames (~185 ms) so fast
    // polyphonic runs clear promptly without acoustic-beating re-triggers.
    for (final m in _activeNotes.toList()) {
      if (!frameDetected.contains(m)) {
        final miss = (_missingFrames[m] ?? 0) + 1;
        if (miss >= 4) {
          _activeNotes.remove(m);
          _missingFrames.remove(m);
        } else {
          _missingFrames[m] = miss;
        }
      }
    }

    if (_activeNotes.isEmpty) {
      currentActiveLabel = '';
      return null;
    }

    final sortedActive = _activeNotes.toList()..sort();
    currentActiveLabel = sortedActive.take(3).map(DetectedPlayedEvent.midiToName).join(' ');

    if (newlyActivated.isEmpty) return null;

    final allMidis = Set<int>.from(_activeNotes);
    final pcs = newlyActivated.map((m) => ((m % 12) + 12) % 12).toSet();
    final sortedLabel = newlyActivated.toList()..sort();
    return DetectedPlayedEvent(
      midiNotes: allMidis,
      newMidiNotes: newlyActivated,
      pitchClasses: pcs,
      label: sortedLabel.take(3).map(DetectedPlayedEvent.midiToName).join(' '),
    );
  }

  /// Convenience wrapper for raw little-endian 16-bit PCM bytes from Android `AudioRecord`.
  DetectedPlayedEvent? pushPcm16Bytes(Uint8List bytes) {
    final count = bytes.length ~/ 2;
    if (count == 0) return null;
    final bd = ByteData.sublistView(bytes);
    final samples = Float64List(count);
    for (var i = 0; i < count; i++) {
      samples[i] = bd.getInt16(i * 2, Endian.little) / 32768.0;
    }
    return pushSamples(samples);
  }

  /// Iterative harmonic-cancellation multi-pitch estimator (`C2..C7`).
  Set<int> _extractFundamentalMidis(Float64List fullMag, double globalMaxMag) {
    final residual = Float64List.fromList(fullMag);
    final half = residual.length;
    final binHz = sampleRate / fftSize;
    final found = <int>{};

    double peakNearFreq(double freqHz) {
      final centerBin = freqHz / binHz;
      final halfSpan = math.max(1, (centerBin * 0.025).ceil());
      final lo = (centerBin.round() - halfSpan).clamp(1, half - 1);
      final hi = (centerBin.round() + halfSpan).clamp(1, half - 1);
      double best = 0.0;
      for (var k = lo; k <= hi; k++) {
        if (residual[k] > best) best = residual[k];
      }
      return best;
    }

    void subtractHarmonics(double f0) {
      for (var h = 1; h <= 6; h++) {
        final fh = f0 * h;
        if (fh >= sampleRate / 2.0) break;
        final centerBin = fh / binHz;
        final baseSpan = (h == 1 && centerBin < 35.0) ? 3 : 2;
        final halfSpan = math.max(baseSpan, (centerBin * 0.034).ceil());
        final lo = (centerBin.round() - halfSpan).clamp(1, half - 1);
        final hi = (centerBin.round() + halfSpan).clamp(1, half - 1);
        final attenuation = h == 1 ? 0.0 : 0.10;
        for (var k = lo; k <= hi; k++) {
          residual[k] *= attenuation;
        }
      }
    }

    final minPrimaryScore = globalMaxMag * 0.36;

    for (var poly = 0; poly < 4; poly++) {
      int bestMidi = -1;
      double bestScore = 0.0;

      for (var midi = minMidi; midi <= maxMidi; midi++) {
        if (found.contains(midi)) continue;
        final f0 = midiToHz(midi);
        final p1 = peakNearFreq(f0);

        final adjacentToFound = found.any((f) => (f - midi).abs() <= 1);
        final minF0 = adjacentToFound
            ? globalMaxMag * 0.38
            : (poly == 0
                ? (midi < 48 ? globalMaxMag * 0.14 : globalMaxMag * 0.22)
                : (midi < 48 ? globalMaxMag * 0.20 : globalMaxMag * 0.26));
        if (p1 < minF0) continue;

        final p2 = f0 * 2 < sampleRate / 2 ? peakNearFreq(f0 * 2) : 0.0;
        final p3 = f0 * 3 < sampleRate / 2 ? peakNearFreq(f0 * 3) : 0.0;
        final p4 = f0 * 4 < sampleRate / 2 ? peakNearFreq(f0 * 4) : 0.0;

        final score = p1 + 0.55 * p2 + 0.32 * p3 + 0.18 * p4;
        if (score > bestScore) {
          bestScore = score;
          bestMidi = midi;
        }
      }

      if (bestMidi < 0 ||
          bestScore < (poly == 0 ? minPrimaryScore : globalMaxMag * 0.46)) {
        break;
      }

      // Guard against sub-harmonic octave-below hallucination.
      final f0 = midiToHz(bestMidi);
      final p1 = peakNearFreq(f0);
      final p2 = f0 * 2 < sampleRate / 2 ? peakNearFreq(f0 * 2) : 0.0;
      final p3 = f0 * 3 < sampleRate / 2 ? peakNearFreq(f0 * 3) : 0.0;
      if (bestMidi + 12 <= maxMidi && p2 > p1 * 2.5 && p3 < p2 * 0.25) {
        bestMidi += 12;
      }

      found.add(bestMidi);
      subtractHarmonics(midiToHz(bestMidi));
    }

    return found;
  }

  void _fftInPlace(Float64List re, Float64List im) {
    final n = fftSize;
    for (var i = 0; i < n; i++) {
      final j = _bitRev[i];
      if (j > i) {
        final tr = re[i];
        re[i] = re[j];
        re[j] = tr;
        final ti = im[i];
        im[i] = im[j];
        im[j] = ti;
      }
    }
    for (var len = 2; len <= n; len <<= 1) {
      final halfLen = len >> 1;
      final angle = -2.0 * math.pi / len;
      final wStepRe = math.cos(angle);
      final wStepIm = math.sin(angle);
      for (var i = 0; i < n; i += len) {
        double wRe = 1.0;
        double wIm = 0.0;
        for (var j = 0; j < halfLen; j++) {
          final uRe = re[i + j];
          final uIm = im[i + j];
          final vIdx = i + j + halfLen;
          final vRe = re[vIdx] * wRe - im[vIdx] * wIm;
          final vIm = re[vIdx] * wIm + im[vIdx] * wRe;
          re[i + j] = uRe + vRe;
          im[i + j] = uIm + vIm;
          re[vIdx] = uRe - vRe;
          im[vIdx] = uIm - vIm;
          final nextWRe = wRe * wStepRe - wIm * wStepIm;
          wIm = wRe * wStepIm + wIm * wStepRe;
          wRe = nextWRe;
        }
      }
    }
  }
}

/// Causal rhythm-free Online Forward-Viterbi score follower designed for both live
/// microphone listening and uploaded-audio syncing across single-hand & two-hand piano.
///
/// Key improvements:
/// 1. Maintains a causal Forward-Viterbi belief distribution across the score (zero future
///    lookahead) so masked 16th notes, ornaments, trills, or asynchronous two-hand voices
///    never derail tracking or cause false teleports to repeated motifs.
/// 2. Smart rolled-chord merge only merges `< 120 ms` notes that genuinely belong to the
///    current multi-note chord (never swallowing consecutive fast melody notes).
/// 3. Smoothly recovers when a musician intentionally jumps ahead or back (respecting
///    `limitRecoveryToVisible` / `visibleBounds` and active `PracticeSection` loop bounds).
class SequenceScoreFollower {
  static const int maxHistory = 10;
  static const double _negInf = -1e9;

  final List<ScoreBeatEvent> timeline;
  final List<DetectedPlayedEvent> _playedHistory = [];
  final Set<int> _matchedEventIndices = {};
  final Set<int> _skippedEventIndices = {};
  late Float64List _belief;
  late Int32List _matchStreak;
  int _sessionStartIndex = 0;
  int _currentIndex = 0;
  int? _loopStartIndex;
  int? _loopEndIndex;
  int _loopCount = 0;
  int _stalledEventCount = 0;
  bool _didWrapOnLastStep = false;
  bool _didRelocalizeOnLastStep = false;
  int _lastBestCandidateIndex = 0;
  double _lastBestCandidateSim = 0.0;
  double _lastCurrentIndexSim = 0.0;
  double _lastNextIndexSim = 0.0;
  DateTime? _lastEmitTime;

  SequenceScoreFollower(
    this.timeline, {
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
  }) {
    _belief = Float64List(timeline.length)..fillRange(0, timeline.length, _negInf);
    _matchStreak = Int32List(timeline.length);
    if (timeline.isNotEmpty) {
      if (loopStartIndex != null && loopEndIndex != null) {
        final s = loopStartIndex.clamp(0, timeline.length - 1);
        final e = loopEndIndex.clamp(0, timeline.length - 1);
        _loopStartIndex = math.min(s, e);
        _loopEndIndex = math.max(s, e);
      }
      final minBound = _loopStartIndex ?? 0;
      final maxBound = _loopEndIndex ?? (timeline.length - 1);
      _currentIndex = initialIndex.clamp(minBound, maxBound);
      _sessionStartIndex = _currentIndex;
      _resetBeliefAround(_currentIndex);
    }
  }

  int get currentIndex => _currentIndex;
  int get sessionStartIndex => _sessionStartIndex;
  int? get loopStartIndex => _loopStartIndex;
  int? get loopEndIndex => _loopEndIndex;
  bool get hasLoopBounds => _loopStartIndex != null && _loopEndIndex != null;
  int get loopCount => _loopCount;
  int get stalledEventCount => _stalledEventCount;
  bool get didWrapOnLastStep => _didWrapOnLastStep;
  bool get didRelocalizeOnLastStep => _didRelocalizeOnLastStep;
  int get lastBestCandidateIndex => _lastBestCandidateIndex;
  double get lastBestCandidateSim => _lastBestCandidateSim;
  double get lastCurrentIndexSim => _lastCurrentIndexSim;
  double get lastNextIndexSim => _lastNextIndexSim;
  bool get isAtCompletedLoopEnd =>
      hasLoopBounds &&
      _currentIndex >= _loopEndIndex! &&
      _matchedEventIndices.contains(_loopEndIndex!);
  ScoreBeatEvent? get currentEvent =>
      timeline.isNotEmpty ? timeline[_currentIndex] : null;
  List<DetectedPlayedEvent> get playedHistory => List.unmodifiable(_playedHistory);
  Set<int> get matchedEventIndices => Set.unmodifiable(_matchedEventIndices);
  Set<int> get skippedEventIndices => Set.unmodifiable(_skippedEventIndices);

  void _resetBeliefAround(int anchor) {
    final n = timeline.length;
    if (n == 0) return;
    final boundMin = _loopStartIndex ?? 0;
    final boundMax = _loopEndIndex ?? (n - 1);
    for (var j = 0; j < n; j++) {
      _matchStreak[j] = 0;
      if (j < boundMin || j > boundMax) {
        _belief[j] = _negInf;
      } else {
        _belief[j] = -2.5 * (j - anchor).abs();
      }
    }
  }

  void setLoopBounds(int? startIndex, int? endIndex) {
    if (timeline.isEmpty || startIndex == null || endIndex == null) {
      _loopStartIndex = null;
      _loopEndIndex = null;
      _loopCount = 0;
      _didWrapOnLastStep = false;
      _resetBeliefAround(_currentIndex);
      return;
    }
    final s = startIndex.clamp(0, timeline.length - 1);
    final e = endIndex.clamp(0, timeline.length - 1);
    _loopStartIndex = math.min(s, e);
    _loopEndIndex = math.max(s, e);
    _loopCount = 0;
    _didWrapOnLastStep = false;
    if (_currentIndex < _loopStartIndex! || _currentIndex > _loopEndIndex!) {
      syncToIndex(_loopStartIndex!);
    } else {
      _resetBeliefAround(_currentIndex);
    }
  }

  /// Reset back to the start of the active loop section (for auto-looping reps).
  ScoreBeatEvent? resetToLoopStart({bool incrementLoop = true}) {
    if (timeline.isEmpty || !hasLoopBounds) return null;
    if (incrementLoop) _loopCount++;
    _currentIndex = _loopStartIndex!;
    _sessionStartIndex = _currentIndex;
    _playedHistory.clear();
    _matchedEventIndices.clear();
    _skippedEventIndices.clear();
    _lastEmitTime = null;
    _stalledEventCount = 0;
    _didWrapOnLastStep = true;
    _didRelocalizeOnLastStep = false;
    _resetBeliefAround(_currentIndex);
    return timeline[_currentIndex];
  }

  void syncToIndex(int index) {
    if (timeline.isEmpty) return;
    final minBound = _loopStartIndex ?? 0;
    final maxBound = _loopEndIndex ?? (timeline.length - 1);
    _currentIndex = index.clamp(minBound, maxBound);
    _sessionStartIndex = _currentIndex;
    _playedHistory.clear();
    _matchedEventIndices.clear();
    _skippedEventIndices.clear();
    _lastEmitTime = null;
    _stalledEventCount = 0;
    _didWrapOnLastStep = false;
    _didRelocalizeOnLastStep = false;
    _resetBeliefAround(_currentIndex);
  }

  /// Balanced rhythm-free similarity between newly struck note(s) in [played] and [score]
  /// in `[-1.1 .. +2.2]`, prioritizing exact MIDI pitch while tolerating partial two-hand
  /// chords and ±1 octave harmonic confusion on real instruments.
  static double eventSimilarity(DetectedPlayedEvent played, ScoreBeatEvent score) {
    final playedNew = played.newMidiNotes.isNotEmpty ? played.newMidiNotes : played.midiNotes;

    if (score.midiNotes.isNotEmpty && playedNew.isNotEmpty) {
      double newExactEquiv = 0.0;
      int newOctaveOffMatches = 0;
      for (final pMidi in playedNew) {
        if (score.midiNotes.contains(pMidi)) {
          newExactEquiv += 1.0;
        } else if (pMidi - 12 < MidiNoteDetector.minMidi &&
            score.midiNotes.contains(pMidi - 12)) {
          // Deep bass notes below C2 (minMidi = 36) radiate primarily at their 2nd harmonic
          // on acoustic pianos and phone microphones; treat +12 as a primary bass match.
          newExactEquiv += 0.85;
        } else if (pMidi - 24 < 28 && score.midiNotes.contains(pMidi - 24)) {
          // Sub-40 Hz contra-octave bass (A0..D#1): 4th harmonic (+24) fallback.
          newExactEquiv += 0.70;
        } else if (score.midiNotes.contains(pMidi + 12) ||
            score.midiNotes.contains(pMidi - 12)) {
          newOctaveOffMatches++;
        }
      }

      // At least one newly struck note must match (prevents stale held notes from advancing).
      if (newExactEquiv > 0.0) {
        int heldMatches = 0;
        for (final hMidi in played.midiNotes) {
          if (!playedNew.contains(hMidi) && score.midiNotes.contains(hMidi)) {
            heldMatches++;
          }
        }
        final recall = ((newExactEquiv + heldMatches) / score.midiNotes.length).clamp(0.0, 1.0);
        final precision = (newExactEquiv / playedNew.length).clamp(0.0, 1.0);
        return 1.2 * precision + 1.0 * recall;
      }

      if (newOctaveOffMatches > 0) {
        final precision = (newOctaveOffMatches / playedNew.length).clamp(0.0, 1.0);
        return 0.55 * precision;
      }
      return -1.1;
    }

    // Fallback: pitch-class overlap if score page had no stafflines for octave derivation.
    if (score.pitchClasses.isNotEmpty && played.pitchClasses.isNotEmpty) {
      int matches = 0;
      for (final pc in played.pitchClasses) {
        if (score.pitchClasses.contains(pc)) matches++;
      }
      if (matches > 0) {
        final recall = (matches / score.pitchClasses.length).clamp(0.0, 1.0);
        final precision = (matches / played.pitchClasses.length).clamp(0.0, 1.0);
        return 1.0 * precision + 0.8 * recall;
      }
      return -1.1;
    }

    return -1.0;
  }

  /// Process one newly detected discrete [DetectedPlayedEvent] causally and return the
  /// updated [ScoreBeatEvent] if the score position advanced/matched, or `null`.
  ///
  /// When [limitRecoveryToVisible] is `true`, far-jump recovery never searches outside
  /// [visibleBounds] (the events currently visible on screen).
  ScoreBeatEvent? processPlayedEvent(
    DetectedPlayedEvent played, {
    DateTime? nowOverride,
    bool limitRecoveryToVisible = false,
    (int, int)? visibleBounds,
  }) {
    final n = timeline.length;
    if (n == 0) return null;
    _didWrapOnLastStep = false;
    _didRelocalizeOnLastStep = false;

    final now = nowOverride ?? DateTime.now();
    final dtMs = _lastEmitTime == null ? 1000 : now.difference(_lastEmitTime!).inMilliseconds;
    final boundMin = _loopStartIndex ?? 0;
    final boundMax = _loopEndIndex ?? (n - 1);

    // Smart rolled-chord merge: ONLY merge a fast consecutive note (< 120 ms) into the
    // previous chord when the current score beat is a multi-note chord that explains it
    // AND the next beat does not cleanly match it (so fast 16th-note runs are never swallowed!).
    final nextIdx = math.min(boundMax, _currentIndex + 1);
    final explainsCur = eventSimilarity(played, timeline[_currentIndex]) >= 1.1;
    final explainsNext =
        nextIdx != _currentIndex && eventSimilarity(played, timeline[nextIdx]) >= 1.1;
    if (_playedHistory.isNotEmpty &&
        dtMs < 120 &&
        timeline[_currentIndex].midiNotes.length > 1 &&
        explainsCur &&
        !explainsNext) {
      final prev = _playedHistory.last;
      final mergedNew = {...prev.newMidiNotes, ...played.newMidiNotes};
      final mergedAll = {...prev.midiNotes, ...played.midiNotes};
      final mergedPcs = mergedNew.map((m) => ((m % 12) + 12) % 12).toSet();
      final sorted = mergedNew.toList()..sort();
      _playedHistory[_playedHistory.length - 1] = DetectedPlayedEvent(
        midiNotes: mergedAll,
        newMidiNotes: mergedNew,
        pitchClasses: mergedPcs,
        label: sorted.take(3).map(DetectedPlayedEvent.midiToName).join(' '),
      );
      _lastEmitTime = now;
      return null;
    }

    _playedHistory.add(played);
    if (_playedHistory.length > maxHistory) {
      _playedHistory.removeAt(0);
    }
    _lastEmitTime = now;

    // Practice loop wrap: when the final beat of the loop has been completed and the user
    // strikes the loop's opening beat, seamlessly wrap back to boundMin.
    if (hasLoopBounds &&
        _currentIndex == boundMax &&
        _matchedEventIndices.contains(boundMax)) {
      final loopStartSim = eventSimilarity(played, timeline[boundMin]);
      if (loopStartSim >= 1.1 && (boundMin != boundMax || _playedHistory.length >= 2)) {
        _loopCount++;
        _currentIndex = boundMin;
        _sessionStartIndex = boundMin;
        _playedHistory
          ..clear()
          ..add(played);
        _matchedEventIndices
          ..clear()
          ..add(boundMin);
        _skippedEventIndices.clear();
        _stalledEventCount = 0;
        _didWrapOnLastStep = true;
        _resetBeliefAround(boundMin);
        return timeline[_currentIndex];
      }
    }

    // If the starting beat has not been matched yet and this event strongly explains it,
    // lock onto it before advancing past it.
    if (!_matchedEventIndices.contains(_currentIndex)) {
      final curSim = eventSimilarity(played, timeline[_currentIndex]);
      if (curSim >= 1.0) {
        _matchedEventIndices.add(_currentIndex);
        _stalledEventCount = 0;
        _resetBeliefAround(_currentIndex);
        return timeline[_currentIndex];
      }
    }

    // Causal Online Forward-Viterbi belief update over [boundMin .. boundMax].
    double globalBest = _negInf;
    int globalBestIdx = _currentIndex;
    for (var i = boundMin; i <= boundMax; i++) {
      if (_belief[i] > globalBest) {
        globalBest = _belief[i];
        globalBestIdx = i;
      }
    }

    final visMin = (limitRecoveryToVisible && visibleBounds != null)
        ? math.max(boundMin, visibleBounds.$1)
        : boundMin;
    final visMax = (limitRecoveryToVisible && visibleBounds != null)
        ? math.min(boundMax, visibleBounds.$2)
        : boundMax;

    // When limitRecoveryToVisible is enabled, prune off-screen zombie belief paths so a
    // repeated theme from an earlier/later page can never survive and teleport the cursor
    // off-screen, while keeping a small local margin around _currentIndex for smooth paging.
    final activeMin = (limitRecoveryToVisible && visibleBounds != null)
        ? math.max(boundMin, math.min(visMin, _currentIndex - 2))
        : boundMin;
    final activeMax = (limitRecoveryToVisible && visibleBounds != null)
        ? math.min(boundMax, math.max(visMax, _currentIndex + 3))
        : boundMax;

    final nextBelief = Float64List(n)..fillRange(0, n, _negInf);
    final nextStreak = Int32List(n);

    for (var j = activeMin; j <= activeMax; j++) {
      final em = eventSimilarity(played, timeline[j]);
      final dist = (j - globalBestIdx).abs();

      // Background far-jump floor allows intentional skips/recovery after sustained
      // multi-note agreement, while blocking off-screen jumps when limitRecoveryToVisible is on.
      double bestPrev = _negInf;
      int bestOrigin = -1; // -1 = far jump, 0 = stay, 1/2/3 = fwd step, -2 = back step
      final allowFarJump = !limitRecoveryToVisible ||
          (visibleBounds != null && j >= visMin && j <= visMax);
      if (allowFarJump && dist > 0) {
        bestPrev = globalBest - (8.2 + math.min(9.0, dist * 0.10));
        bestOrigin = -1;
      }

      // Stay on same beat: free on mismatched/extraneous notes so mistakes anchor belief in place,
      // and gentle when re-striking or rolling notes of the current chord.
      final stayPen = em <= 0.0
          ? 0.0
          : (dtMs < 240 && timeline[j].midiNotes.length > 1)
              ? 0.20
              : 0.45;
      if (_belief[j] > _negInf / 2 && _belief[j] - stayPen > bestPrev) {
        bestPrev = _belief[j] - stayPen;
        bestOrigin = 0;
      }
      // Step +1 (normal progression; heavily penalized on mismatch so wrong notes never drift)
      final step1Pen = em <= 0.0 ? 1.60 : 0.0;
      if (j - 1 >= activeMin &&
          _belief[j - 1] > _negInf / 2 &&
          _belief[j - 1] - step1Pen > bestPrev) {
        bestPrev = _belief[j - 1] - step1Pen;
        bestOrigin = 1;
      }
      // Step +2 (1 missed/masked fast note; blocked from drifting on mismatches)
      final step2Pen = em <= 0.0 ? 2.80 : 1.20;
      if (j - 2 >= activeMin &&
          _belief[j - 2] > _negInf / 2 &&
          _belief[j - 2] - step2Pen > bestPrev) {
        bestPrev = _belief[j - 2] - step2Pen;
        bestOrigin = 2;
      }
      // Step +3 (2 missed fast notes; blocked from drifting on mismatches)
      final step3Pen = em <= 0.0 ? 4.50 : 2.65;
      if (j - 3 >= activeMin &&
          _belief[j - 3] > _negInf / 2 &&
          _belief[j - 3] - step3Pen > bestPrev) {
        bestPrev = _belief[j - 3] - step3Pen;
        bestOrigin = 3;
      }
      // Step -1 (tiny local step back; blocked from drifting on mismatches)
      final stepBackPen = em <= 0.0 ? 3.50 : 2.80;
      if (j + 1 <= activeMax &&
          _belief[j + 1] > _negInf / 2 &&
          _belief[j + 1] - stepBackPen > bestPrev) {
        bestPrev = _belief[j + 1] - stepBackPen;
        bestOrigin = -2;
      }

      if (bestPrev > _negInf / 2) {
        nextBelief[j] = bestPrev + em;
        final isCleanMatch = em >= 0.90;
        if (bestOrigin == 1 || bestOrigin == 2) {
          final prevIdx = j - bestOrigin;
          nextStreak[j] = isCleanMatch ? (_matchStreak[prevIdx] + 1) : 0;
        } else if (bestOrigin == 3) {
          nextStreak[j] = isCleanMatch ? (_matchStreak[j - 3] + 1) : 0;
        } else if (bestOrigin == 0) {
          nextStreak[j] = isCleanMatch ? _matchStreak[j] : math.max(0, _matchStreak[j] - 1);
        } else {
          // Far jump or backward step starts a fresh sequential confirmation count.
          nextStreak[j] = isCleanMatch ? 1 : 0;
        }
      }
    }

    // Normalize belief so max == 0.0 (and clear pruned off-screen entries)
    double maxVal = _negInf;
    int bestPos = _currentIndex;
    for (var j = activeMin; j <= activeMax; j++) {
      if (nextBelief[j] > maxVal) {
        maxVal = nextBelief[j];
        bestPos = j;
      }
    }
    if (maxVal > _negInf / 2) {
      for (var j = boundMin; j <= boundMax; j++) {
        _matchStreak[j] = nextStreak[j];
        if (nextBelief[j] > _negInf / 2) {
          _belief[j] = math.max(-40.0, nextBelief[j] - maxVal);
        } else {
          _belief[j] = _negInf;
        }
      }
    }

    final winEm = eventSimilarity(played, timeline[bestPos]);
    final curEm = eventSimilarity(played, timeline[_currentIndex]);
    final next1Em =
        (_currentIndex + 1 <= boundMax) ? eventSimilarity(played, timeline[_currentIndex + 1]) : -1.0;
    _lastBestCandidateIndex = bestPos;
    _lastBestCandidateSim = winEm;
    _lastCurrentIndexSim = curEm;
    _lastNextIndexSim = next1Em;

    ScoreBeatEvent commitStep(int targetPos, {bool reanchorBelief = false}) {
      final delta = targetPos - _currentIndex;
      if (delta.abs() > 10) {
        _didRelocalizeOnLastStep = true;
        _matchedEventIndices
          ..clear()
          ..add(targetPos);
        _skippedEventIndices.clear();
      } else {
        if (delta > 1) {
          for (var s = _currentIndex + 1; s < targetPos; s++) {
            if (!_matchedEventIndices.contains(s)) {
              _skippedEventIndices.add(s);
            }
          }
        }
        _skippedEventIndices.remove(targetPos);
        _matchedEventIndices.add(targetPos);
      }
      _currentIndex = targetPos;
      _stalledEventCount = 0;
      if (reanchorBelief) {
        _resetBeliefAround(targetPos);
      }
      return timeline[_currentIndex];
    }

    if (bestPos != _currentIndex) {
      final delta = bestPos - _currentIndex;
      final beliefLead = _belief[bestPos] - _belief[_currentIndex];
      final streak = _matchStreak[bestPos];

      // 1. Normal +1 beat progression: advance immediately on clean match.
      if (delta == 1 && winEm >= 0.75) {
        return commitStep(bestPos);
      }

      // 2. Local anchor protection: if the played note cleanly explains the very next beat (+1)
      //    or the current beat (e.g. re-striking a chord or repeated bar), NEVER teleport away!
      if (delta >= 2 || delta <= -1) {
        if (next1Em >= 1.1 && _currentIndex + 1 <= boundMax) {
          return commitStep(_currentIndex + 1);
        }
        if (curEm >= 1.1) {
          _matchedEventIndices.add(_currentIndex);
          _stalledEventCount = 0;
          return timeline[_currentIndex];
        }
      }

      // 3. Single masked/skipped note (+2): allow immediate advance during fluent playing
      //    when clearly matched, or require 2-note confirmation after a pause/fumble.
      if (delta == 2 && winEm >= 1.0) {
        final fluentSkip = dtMs < 700 && winEm >= 1.25 && (beliefLead >= 0.45 || _stalledEventCount >= 1);
        final confirmedSkip = streak >= 2 && beliefLead >= 0.35;
        if (fluentSkip || confirmedSkip) {
          return commitStep(bestPos);
        }
      }

      // 4. Medium / large / backward jumps require a genuine sequential forward-progressing
      //    match streak at the new location (tracked inside the DP so there is zero extra lag
      //    once belief overtakes the old anchor, while mistakes & wrong notes stay put!).
      if (winEm >= 0.90) {
        final requiredStreak = (delta == 3 || delta == -1)
            ? 2
            : (delta >= 4 && beliefLead >= 9.5)
                ? 2
                : 3;
        final minLead = delta <= -2 ? 1.5 : (delta >= 4 ? 0.9 : 0.4);
        if (streak >= requiredStreak && beliefLead >= minLead) {
          return commitStep(bestPos, reanchorBelief: delta.abs() >= 4 || delta < 0);
        }
      }
    } else if (winEm >= 1.0) {
      _matchedEventIndices.add(_currentIndex);
      _stalledEventCount = 0;
      return timeline[_currentIndex];
    }

    _stalledEventCount++;
    return null;
  }
}

/// Captured live sight-reading audio (WAV), sample-accurate tracked hits, and Mic Follow diagnostics.
class SightReadingRecording {
  final String audioPath;
  final int durationMs;
  final List<(int timeMs, int eventIndex)> rawHits;
  final int timelineLength;
  final int initialEventIndex;
  final List<MicDiagnosticTraceEntry> diagnosticTrace;
  final List<MicFollowErrorMarker> flaggedMarkers;

  const SightReadingRecording({
    required this.audioPath,
    required this.durationMs,
    required this.rawHits,
    required this.timelineLength,
    required this.initialEventIndex,
    this.diagnosticTrace = const [],
    this.flaggedMarkers = const [],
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
  bool _isRecording = false;
  RandomAccessFile? _wavFile;
  String? _recordingPath;
  int _recordedPcmBytes = 0;
  int _lastNotifiedRecSec = -1;
  int _recordingInitialIndex = 0;
  int _recordingTimelineLength = 0;
  final List<(int timeMs, int eventIndex)> _recordedHits = [];
  final List<MicDiagnosticTraceEntry> _diagnosticTrace = [];
  final List<MicFollowErrorMarker> _flaggedMarkers = [];
  int _flagCounter = 0;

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
  List<String> get connectedMidiDevices => List.unmodifiable(_connectedMidiDevices);
  bool get isListening => _state == MusicFollowState.listening;
  bool get isActive => _state == MusicFollowState.listening;
  bool get isMidiActive => isActive && _inputSource == MusicInputSource.midi;
  bool get isMicActive => isActive && _inputSource == MusicInputSource.microphone;
  bool get isRecording => _isRecording;
  int get flaggedErrorCount => _flaggedMarkers.length;
  int get recordingDurationMs =>
      ((_recordedPcmBytes ~/ 2) * 1000) ~/ MidiNoteDetector.sampleRate;
  int get currentEventIndex => _follower?.currentIndex ?? 0;
  int get loopCount => _follower?.loopCount ?? 0;
  ScoreBeatEvent? get currentEvent => _follower?.currentEvent;
  Set<int> get matchedEventIndices => _follower?.matchedEventIndices ?? const {};
  Set<int> get skippedEventIndices => _follower?.skippedEventIndices ?? const {};

  static bool get isSupportedPlatform => Platform.isAndroid;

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
    _state = next;
    _statusMessage = message;
    notifyListeners();
  }

  /// Configure optional inclusive timeline bounds `[startIndex, endIndex]` for section looping.
  void setLoopBounds(int? startIndex, int? endIndex) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    _loopStartIndex = startIndex;
    _loopEndIndex = endIndex;
    _follower?.setLoopBounds(startIndex, endIndex);
    notifyListeners();
  }

  /// Sync the follower's timeline position when the user manually scrolls.
  void syncToEventIndex(int index) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    final prevIdx = _follower?.currentIndex ?? 0;
    _follower?.syncToIndex(index);
    if (_isRecording) {
      final nowMs = recordingDurationMs;
      final ev = _follower?.currentEvent;
      _recordedHits.add((nowMs, index));
      if (index != prevIdx) {
        _diagnosticTrace.add(
          MicDiagnosticTraceEntry(
            timeMs: nowMs,
            type: 'manual_sync',
            prevEventIndex: prevIdx,
            nextEventIndex: index,
            delta: index - prevIdx,
            pageIndex: ev?.pageIndex,
            segmentIndex: ev?.segmentIndex,
          ),
        );
      }
    }
    notifyListeners();
  }

  /// Drop a timestamped user error marker while a recording session is active.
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
    notifyListeners();
  }

  /// Update the active score timeline (e.g. after editing notes or changing stave padding).
  void updateTimeline(
    List<ScoreBeatEvent> timeline, {
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
  }) {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    _loopStartIndex = loopStartIndex ?? _loopStartIndex;
    _loopEndIndex = loopEndIndex ?? _loopEndIndex;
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
    if (!isSupportedPlatform) {
      _setState(MusicFollowState.error, 'Live mic auto-scroll is available on Android.');
      return;
    }
    if (timeline.isEmpty) {
      _setState(MusicFollowState.error, 'No labeled notes in this score to follow.');
      return;
    }

    final perm = await Permission.microphone.request();
    if (!perm.isGranted) {
      _setState(MusicFollowState.error, 'Microphone permission denied.');
      return;
    }

    await stop();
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
          _finalizeWavFileSync();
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
    if (!isSupportedPlatform) {
      _setState(MusicFollowState.error, 'USB & Bluetooth MIDI input is available on Android.');
      return;
    }
    if (timeline.isEmpty) {
      _setState(MusicFollowState.error, 'No labeled notes in this score to follow.');
      return;
    }

    await stop();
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
    _connectedMidiDevices = await listMidiDevices();

    try {
      _midiSub = _midiEventsChannel.receiveBroadcastStream().listen(
        _onMidiEvent,
        onError: (Object err) {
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

  /// Start live sight-reading recording: captures mic audio to [outputWavPath] while tracking
  /// the score in real time and recording sample-accurate `(timeMs, eventIndex)` keyframes.
  Future<bool> startRecording({
    required List<ScoreBeatEvent> timeline,
    required String outputWavPath,
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
  }) async {
    await start(
      timeline: timeline,
      initialIndex: initialIndex,
      loopStartIndex: loopStartIndex,
      loopEndIndex: loopEndIndex,
    );
    if (_state != MusicFollowState.listening) return false;

    try {
      final raf = await File(outputWavPath).open(mode: FileMode.write);
      await raf.writeFrom(buildWavHeader(pcmDataBytes: 0));
      _wavFile = raf;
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
      _statusMessage = 'Recording sight-reading...';
      notifyListeners();
      return true;
    } catch (e) {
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
    );
  }

  void _finalizeWavFileSync() {
    final raf = _wavFile;
    _wavFile = null;
    if (raf == null) return;
    try {
      raf.setPositionSync(0);
      raf.writeFromSync(buildWavHeader(pcmDataBytes: _recordedPcmBytes));
      raf.flushSync();
    } catch (_) {
    } finally {
      try {
        raf.closeSync();
      } catch (_) {}
    }
  }

  void _scheduleAutoLoopWrap() {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = Timer(const Duration(milliseconds: 650), () {
      if (_state != MusicFollowState.listening) return;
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
        notifyListeners();
      }
    });
  }

  void _onMidiEvent(dynamic raw) {
    if (_state != MusicFollowState.listening || raw is! Map) return;
    final type = raw['type']?.toString() ?? '';
    if (type == 'devices') {
      final devs = (raw['devices'] as List?)?.map((e) => e.toString()).toList(growable: false) ??
          const <String>[];
      _connectedMidiDevices = devs;
      _statusMessage = devs.isEmpty
          ? 'Waiting for USB or Bluetooth MIDI keyboard...'
          : 'MIDI connected: ${devs.join(", ")}';
      notifyListeners();
      return;
    }

    if (type == 'note_on' || type == 'note_off') {
      final note = (raw['note'] as num?)?.toInt();
      final velocity = (raw['velocity'] as num?)?.toInt() ?? 0;
      if (note == null) return;
      processMidiNoteMessage(
        isNoteOn: type == 'note_on' && velocity > 0,
        midiNote: note,
        velocity: velocity,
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
    final immediate = _midiAssembler.handleNote(
      isNoteOn: isNoteOn,
      midiNote: midiNote,
      velocity: velocity,
      nowOverride: nowOverride,
    );

    final nextLabel = _midiAssembler.activeLabel;
    if (nextLabel != _detectedPitchLabel) {
      _detectedPitchLabel = nextLabel;
      notifyListeners();
    }

    if (immediate != null) {
      _dispatchPlayedEvent(immediate, nowOverride: nowOverride);
    }

    if (isNoteOn && velocity > 0) {
      _midiFlushTimer?.cancel();
      if (flushImmediately) {
        final flushed = _midiAssembler.flushPending();
        if (flushed != null) {
          _dispatchPlayedEvent(flushed, nowOverride: nowOverride);
        }
      } else {
        _midiFlushTimer = Timer(
          const Duration(milliseconds: MidiEventAssembler.chordWindowMs),
          () {
            if (_state != MusicFollowState.listening) return;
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
    if (_state != MusicFollowState.listening || raw is! Uint8List) return;

    if (_isRecording && _wavFile != null) {
      try {
        _wavFile!.writeFromSync(raw);
        _recordedPcmBytes += raw.length;
        final sec = recordingDurationMs ~/ 1000;
        if (sec != _lastNotifiedRecSec) {
          _lastNotifiedRecSec = sec;
          notifyListeners();
        }
      } catch (_) {}
    }

    final playedEvent = _detector.pushPcm16Bytes(raw);

    final nextLabel = _detector.currentActiveLabel;
    if (nextLabel != _detectedPitchLabel) {
      _detectedPitchLabel = nextLabel;
      notifyListeners();
    }

    if (playedEvent != null) {
      _dispatchPlayedEvent(playedEvent);
    }
  }

  void _dispatchPlayedEvent(DetectedPlayedEvent playedEvent, {DateTime? nowOverride}) {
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
      notifyListeners();
    }
  }

  Future<void> stop() async {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    _midiFlushTimer?.cancel();
    _midiFlushTimer = null;
    await _micSub?.cancel();
    _micSub = null;
    await _midiSub?.cancel();
    _midiSub = null;
    _midiAssembler.reset();
    _finalizeWavFileSync();
    final wasRec = _isRecording;
    _isRecording = false;
    _recordingPath = null;
    _recordedPcmBytes = 0;
    _lastNotifiedRecSec = -1;
    _recordedHits.clear();
    _diagnosticTrace.clear();
    _flaggedMarkers.clear();
    _flagCounter = 0;
    _detectedPitchLabel = '';
    if (_state != MusicFollowState.idle) {
      _setState(MusicFollowState.idle, '');
    } else if (wasRec) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _autoLoopTimer?.cancel();
    _midiFlushTimer?.cancel();
    _finalizeWavFileSync();
    unawaited(_micSub?.cancel());
    unawaited(_midiSub?.cancel());
    super.dispose();
  }
}
