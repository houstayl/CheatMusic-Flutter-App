import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../rendering/stave_strip_framing.dart';

enum MusicFollowState { idle, listening, error }

/// One discrete played note or chord detected from live microphone audio.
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
  final Float64List _prevMag = Float64List(fftSize ~/ 2);
  bool _hasPrevMag = false;
  final Int32List _bitRev = Int32List(fftSize);

  // Per-note stability, hold, and release hysteresis tracking.
  final Map<int, int> _candidateFrames = {};
  final Set<int> _activeNotes = {};
  final Map<int, int> _missingFrames = {};
  final Map<int, int> _lastActivatedFrame = {};
  int _frameIndex = 0;

  double _prevRms = 0.0;
  double _avgFlux = 0.0;
  int _framesSinceLastEmit = 100;
  int _framesSinceReAttack = 100;

  /// Latest human-readable label of currently heard note(s), e.g. `C4` or `C3 E4`.
  String currentActiveLabel = '';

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
    _prevMag.fillRange(0, _prevMag.length, 0.0);
    _ringWrite = 0;
    _samplesBuffered = 0;
    _hasPrevMag = false;
    _candidateFrames.clear();
    _activeNotes.clear();
    _missingFrames.clear();
    _lastActivatedFrame.clear();
    _frameIndex = 0;
    _prevRms = 0.0;
    _avgFlux = 0.0;
    _framesSinceLastEmit = 100;
    _framesSinceReAttack = 100;
    currentActiveLabel = '';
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
    _framesSinceLastEmit++;
    _framesSinceReAttack++;

    double sumSq = 0.0;
    for (var i = 0; i < fftSize; i++) {
      final s = _ring[(_ringWrite + i) & (fftSize - 1)];
      sumSq += s * s;
      _real[i] = s * _window[i];
      _imag[i] = 0.0;
    }
    final rms = math.sqrt(sumSq / fftSize);

    // Silence gate: release held notes cleanly after quiet frames.
    if (rms < 0.009) {
      _prevRms = rms;
      _candidateFrames.clear();
      for (final m in _activeNotes.toList()) {
        final miss = (_missingFrames[m] ?? 0) + 1;
        if (miss >= 3) {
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
    double flux = 0.0;
    double maxMag = 0.0;
    for (var k = 1; k < half; k++) {
      final m = math.sqrt(_real[k] * _real[k] + _imag[k] * _imag[k]);
      _mag[k] = m;
      if (m > maxMag) maxMag = m;
      if (_hasPrevMag) {
        final d = m - _prevMag[k];
        if (d > 0) flux += d;
      }
      _prevMag[k] = m;
    }
    _hasPrevMag = true;

    final isRmsAttack = rms > _prevRms * 1.50 && rms > 0.020;
    final isFluxAttack = _avgFlux > 0 && flux > _avgFlux * 2.1;
    final isStrongAttack = isRmsAttack || isFluxAttack;

    _prevRms = _prevRms * 0.65 + rms * 0.35;
    _avgFlux = _avgFlux == 0 ? flux : (_avgFlux * 0.85 + flux * 0.15);

    if (maxMag < 1e-4) return null;

    // Extract up to 4 fundamental MIDI pitches via iterative harmonic cancellation.
    final frameDetected = _extractFundamentalMidis(_mag, maxMag);

    // Confirm notes over 2 consecutive frames; enforce a per-note re-activation
    // cooldown (7 frames ~320 ms) unless a strong attack occurred so two-hand
    // acoustic beating NEVER flickers a sustained note into fake repeated events!
    final newlyActivated = <int>{};
    for (final m in frameDetected) {
      _missingFrames.remove(m);
      final streak = (_candidateFrames[m] ?? 0) + 1;
      _candidateFrames[m] = streak;
      if (streak >= 2 && !_activeNotes.contains(m)) {
        _activeNotes.add(m);
        final lastAct = _lastActivatedFrame[m];
        final cooledDown = lastAct == null || (_frameIndex - lastAct) >= 7;
        if (cooledDown || isStrongAttack) {
          newlyActivated.add(m);
          _lastActivatedFrame[m] = _frameIndex;
        }
      }
    }

    // Decay candidates not seen in this frame.
    for (final m in _candidateFrames.keys.toList()) {
      if (!frameDetected.contains(m)) {
        _candidateFrames.remove(m);
      }
    }

    // Release active notes only after 7 consecutive missing frames (~320 ms)
    // so brief amplitude dips during two-hand polyphony do NOT drop and re-trigger notes.
    for (final m in _activeNotes.toList()) {
      if (!frameDetected.contains(m)) {
        final miss = (_missingFrames[m] ?? 0) + 1;
        if (miss >= 7) {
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

    // Emit a discrete played event ONLY when:
    // (a) genuinely new MIDI note(s) appeared, OR
    // (b) a strong re-attack occurred on held note(s) after >= 6 frames (~280 ms).
    final bool isReAttackEmit =
        newlyActivated.isEmpty && isStrongAttack && _framesSinceReAttack >= 6 && _framesSinceLastEmit >= 6;
    if (newlyActivated.isEmpty && !isReAttackEmit) return null;

    _framesSinceLastEmit = 0;
    if (isStrongAttack) _framesSinceReAttack = 0;

    final newNotesForEvent =
        newlyActivated.isNotEmpty ? newlyActivated : Set<int>.from(_activeNotes);
    final allMidis = Set<int>.from(_activeNotes);
    final pcs = newNotesForEvent.map((m) => ((m % 12) + 12) % 12).toSet();
    final sortedLabel = newNotesForEvent.toList()..sort();
    return DetectedPlayedEvent(
      midiNotes: allMidis,
      newMidiNotes: newNotesForEvent,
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
        final halfSpan = math.max(2, (centerBin * 0.034).ceil());
        final lo = (centerBin.round() - halfSpan).clamp(1, half - 1);
        final hi = (centerBin.round() + halfSpan).clamp(1, half - 1);
        final attenuation = h == 1 ? 0.0 : 0.10;
        for (var k = lo; k <= hi; k++) {
          residual[k] *= attenuation;
        }
      }
    }

    final minPrimaryScore = globalMaxMag * 0.40;

    for (var poly = 0; poly < 4; poly++) {
      int bestMidi = -1;
      double bestScore = 0.0;

      for (var midi = minMidi; midi <= maxMidi; midi++) {
        if (found.contains(midi)) continue;
        final f0 = midiToHz(midi);
        final p1 = peakNearFreq(f0);

        final minF0 = poly == 0
            ? (midi < 48 ? globalMaxMag * 0.14 : globalMaxMag * 0.25)
            : (midi < 48 ? globalMaxMag * 0.18 : globalMaxMag * 0.30);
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
          bestScore < (poly == 0 ? minPrimaryScore : globalMaxMag * 0.52)) {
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

/// Rhythm-free sequence-history score follower designed for both single-hand and two-hand piano.
///
/// Key anti-skip safeguards for two-hand playing:
/// 1. Matches using **newly struck notes** (`newMidiNotes`)—never stale sustained bass/pedal notes.
/// 2. Merges slightly rolled two-hand chords within `180 ms` into a single played event.
/// 3. Uses balanced precision/recall similarity so a 1-of-4 accidental overlap cannot advance.
/// 4. Tracks `matchedEventIndices` and `skippedEventIndices` so the UI can draw evaluation boxes
///    around every note already played!
class SequenceScoreFollower {
  static const int maxHistory = 10;

  final List<ScoreBeatEvent> timeline;
  final List<DetectedPlayedEvent> _playedHistory = [];
  final Set<int> _matchedEventIndices = {};
  final Set<int> _skippedEventIndices = {};
  int _sessionStartIndex = 0;
  int _currentIndex = 0;
  int? _loopStartIndex;
  int? _loopEndIndex;
  int _loopCount = 0;
  int _stalledEventCount = 0;
  bool _didWrapOnLastStep = false;
  bool _didRelocalizeOnLastStep = false;
  DateTime? _lastEmitTime;

  SequenceScoreFollower(
    this.timeline, {
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
  }) {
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
  bool get isAtCompletedLoopEnd =>
      hasLoopBounds &&
      _currentIndex >= _loopEndIndex! &&
      _matchedEventIndices.contains(_loopEndIndex!);
  ScoreBeatEvent? get currentEvent =>
      timeline.isNotEmpty ? timeline[_currentIndex] : null;
  List<DetectedPlayedEvent> get playedHistory => List.unmodifiable(_playedHistory);
  Set<int> get matchedEventIndices => Set.unmodifiable(_matchedEventIndices);
  Set<int> get skippedEventIndices => Set.unmodifiable(_skippedEventIndices);

  void setLoopBounds(int? startIndex, int? endIndex) {
    if (timeline.isEmpty || startIndex == null || endIndex == null) {
      _loopStartIndex = null;
      _loopEndIndex = null;
      _loopCount = 0;
      _didWrapOnLastStep = false;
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
  }

  /// Balanced rhythm-free similarity between newly struck note(s) in [played] and [score]
  /// in `[-1.5 .. +2.0]`, prioritizing exact MIDI pitch (including octave!).
  static double eventSimilarity(DetectedPlayedEvent played, ScoreBeatEvent score) {
    final playedNew = played.newMidiNotes.isNotEmpty ? played.newMidiNotes : played.midiNotes;

    if (score.midiNotes.isNotEmpty && playedNew.isNotEmpty) {
      int newExactMatches = 0;
      int newOctaveOffMatches = 0;
      for (final pMidi in playedNew) {
        if (score.midiNotes.contains(pMidi)) {
          newExactMatches++;
        } else if (score.midiNotes.contains(pMidi + 12) ||
            score.midiNotes.contains(pMidi - 12)) {
          newOctaveOffMatches++;
        }
      }

      // A stale sustained note alone MUST NOT count as matching a new score beat:
      // at least one newly struck note must match!
      if (newExactMatches > 0) {
        // Also give credit for any simultaneously held notes that belong to this chord
        // (e.g. LH already holding C3 when RH strikes E4 on a {C3, E4} beat).
        int totalChordMatches = newExactMatches;
        for (final hMidi in played.midiNotes) {
          if (!playedNew.contains(hMidi) && score.midiNotes.contains(hMidi)) {
            totalChordMatches++;
          }
        }
        final recall = (totalChordMatches / score.midiNotes.length).clamp(0.0, 1.0);
        final precision = (newExactMatches / playedNew.length).clamp(0.0, 1.0);
        final f1 = (2.0 * precision * recall) / math.max(1e-6, precision + recall);
        return 2.0 * f1;
      }

      if (newOctaveOffMatches > 0) {
        final precision = (newOctaveOffMatches / playedNew.length).clamp(0.0, 1.0);
        return 0.35 * precision;
      }
      return -1.2;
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
        final f1 = (2.0 * precision * recall) / math.max(1e-6, precision + recall);
        return 1.8 * f1;
      }
      return -1.2;
    }

    return -1.0;
  }

  /// Process one newly detected discrete [DetectedPlayedEvent] and return the updated
  /// [ScoreBeatEvent] if the score position changed (or current beat just matched), or `null`.
  ///
  /// When [limitRecoveryToVisible] is `true`, stuck-cursor re-localization will never look
  /// outside [visibleBounds] (the events currently visible on screen).
  ScoreBeatEvent? processPlayedEvent(
    DetectedPlayedEvent played, {
    DateTime? nowOverride,
    bool limitRecoveryToVisible = false,
    (int, int)? visibleBounds,
  }) {
    if (timeline.isEmpty) return null;
    _didWrapOnLastStep = false;
    _didRelocalizeOnLastStep = false;

    final now = nowOverride ?? DateTime.now();
    bool isRolledMerge = false;

    // Merge rolled two-hand chords (notes struck within 180 ms of each other) into
    // ONE played event so LH + RH landing slightly staggered never double-steps!
    if (_playedHistory.isNotEmpty &&
        _lastEmitTime != null &&
        now.difference(_lastEmitTime!) < const Duration(milliseconds: 180)) {
      isRolledMerge = true;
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
    } else {
      _playedHistory.add(played);
      if (_playedHistory.length > maxHistory) {
        _playedHistory.removeAt(0);
      }
      _lastEmitTime = now;
    }

    final latest = _playedHistory.last;

    // If the starting beat hasn't been matched yet and this event matches it strongly,
    // mark it played without jumping past it!
    if (!_matchedEventIndices.contains(_currentIndex)) {
      final curSim = eventSimilarity(latest, timeline[_currentIndex]);
      if (curSim >= 0.90) {
        _matchedEventIndices.add(_currentIndex);
        _stalledEventCount = 0;
        return timeline[_currentIndex];
      }
    }

    // If this rolled-chord update still strongly explains _currentIndex (e.g. second hand
    // of the current chord just landed), stay on _currentIndex instead of jumping ahead!
    final curExactSim = eventSimilarity(latest, timeline[_currentIndex]);

    final boundMin = _loopStartIndex ?? 0;
    final boundMax = _loopEndIndex ?? (timeline.length - 1);

    // If a practice loop is active and the musician already completed the final beat of
    // the section, playing the section's opening note(s) seamlessly wraps back to start!
    if (hasLoopBounds &&
        _currentIndex == boundMax &&
        _matchedEventIndices.contains(boundMax)) {
      final loopStartSim = eventSimilarity(latest, timeline[boundMin]);
      if (loopStartSim >= 0.90 && (boundMin != boundMax || _playedHistory.length >= 2)) {
        _loopCount++;
        _currentIndex = boundMin;
        _sessionStartIndex = boundMin;
        _playedHistory
          ..clear()
          ..add(latest);
        _matchedEventIndices
          ..clear()
          ..add(boundMin);
        _skippedEventIndices.clear();
        _stalledEventCount = 0;
        _didWrapOnLastStep = true;
        return timeline[_currentIndex];
      }
    }

    // Conservative forward window: +1 normal, +2..+3 ONLY with multi-note history proof,
    // constrained to the active practice section when looping.
    final minCand = math.max(boundMin, _currentIndex - 1);
    final maxCand = math.min(boundMax, _currentIndex + 3);

    final stayScore = _scoreHistoryEndingAt(_currentIndex) + 0.45;
    int bestPos = _currentIndex;
    double bestTotal = stayScore;

    for (var pos = minCand; pos <= maxCand; pos++) {
      if (pos == _currentIndex) continue;

      final latestSim = eventSimilarity(latest, timeline[pos]);
      // Hard gate #1: latest newly-struck note(s) must genuinely match target beat!
      if (latestSim < 0.90) continue;

      final step = pos - _currentIndex;

      // Hard gate #2: jumping > 1 beat requires strong multi-note history agreement
      // (prevents two-hand chord notes from skipping across measures!).
      if (step == 2 && _playedHistory.length < 3) continue;
      if (step >= 3 && _playedHistory.length < 4) continue;
      if (step < 0 && _playedHistory.length < 3) continue;

      // If current beat matches at least as well as the candidate on a rolled-chord update,
      // don't jump away from it.
      if (step > 1 && curExactSim >= latestSim) continue;

      final histScore = _scoreHistoryEndingAt(pos);

      final double transitionPenalty;
      if (step == 1) {
        transitionPenalty = 0.0;
      } else if (step == 2) {
        transitionPenalty = 1.6;
      } else if (step >= 3) {
        transitionPenalty = 3.2;
      } else {
        transitionPenalty = 2.0;
      }

      final total = histScore - transitionPenalty;
      if (total > bestTotal) {
        bestTotal = total;
        bestPos = pos;
      }
    }

    if (bestPos != _currentIndex) {
      if (bestPos > _currentIndex + 1) {
        for (var s = _currentIndex + 1; s < bestPos; s++) {
          if (!_matchedEventIndices.contains(s)) {
            _skippedEventIndices.add(s);
          }
        }
      }
      _currentIndex = bestPos;
      _skippedEventIndices.remove(bestPos);
      _matchedEventIndices.add(bestPos);
      _stalledEventCount = 0;
      return timeline[_currentIndex];
    }

    // Did not advance locally: track stalled distinct played events and run wide/full-score
    // rhythm-free sequence re-localization if the musician has moved far away from cursor!
    if (!isRolledMerge) {
      _stalledEventCount++;
    }
    if (_stalledEventCount >= 3 && _playedHistory.length >= 3) {
      final recovered = _tryRelocalize(
        boundMin: boundMin,
        boundMax: boundMax,
        latest: latest,
        limitRecoveryToVisible: limitRecoveryToVisible,
        visibleBounds: visibleBounds,
      );
      if (recovered != null) {
        return recovered;
      }
    }

    return null;
  }

  /// Wide / full-score recovery when tracking stalls for 3+ distinct played events
  /// (e.g., missed notes or musician jumped ahead/back to another measure or page).
  /// When [limitRecoveryToVisible] is true, search is strictly constrained to [visibleBounds].
  ScoreBeatEvent? _tryRelocalize({
    required int boundMin,
    required int boundMax,
    required DetectedPlayedEvent latest,
    bool limitRecoveryToVisible = false,
    (int, int)? visibleBounds,
  }) {
    int searchMin;
    int searchMax;
    final int tailCount;
    if (limitRecoveryToVisible) {
      if (visibleBounds == null) return null;
      searchMin = math.max(boundMin, visibleBounds.$1);
      searchMax = math.min(boundMax, visibleBounds.$2);
      if (searchMin > searchMax) return null;
      tailCount = math.min(_playedHistory.length, _stalledEventCount >= 4 ? 5 : 4);
    } else if (_stalledEventCount >= 5) {
      searchMin = boundMin;
      searchMax = boundMax;
      tailCount = math.min(_playedHistory.length, 6);
    } else if (_stalledEventCount == 4) {
      searchMin = math.max(boundMin, _currentIndex - 32);
      searchMax = math.min(boundMax, _currentIndex + 60);
      tailCount = math.min(_playedHistory.length, 5);
    } else {
      searchMin = math.max(boundMin, _currentIndex - 12);
      searchMax = math.min(boundMax, _currentIndex + 16);
      tailCount = math.min(_playedHistory.length, 4);
    }

    final stayAlign = _alignTailEndingAt(_currentIndex, tailCount, boundMin);
    final stayRaw = stayAlign.$1;

    final candidates = <(int pos, double ranked, double raw, List<int> matched)>[];
    for (var pos = searchMin; pos <= searchMax; pos++) {
      if (pos == _currentIndex) continue;
      if (eventSimilarity(latest, timeline[pos]) < 0.90) continue;

      final dist = (pos - _currentIndex).abs();
      final minStrong = dist <= 12
          ? 3
          : dist <= 40
              ? 4
              : 5;
      if (tailCount < minStrong) continue;

      final (rawScore, strongMatches, matchedScoreIndices) =
          _alignTailEndingAt(pos, tailCount, boundMin);
      if (strongMatches < minStrong) continue;
      if (rawScore < tailCount * 0.95) continue;
      if (rawScore < stayRaw + 2.0) continue;

      final distPenalty = pos > _currentIndex
          ? math.min(1.2, dist * 0.015)
          : math.min(1.6, dist * 0.025);
      candidates.add((pos, rawScore - distPenalty, rawScore, matchedScoreIndices));
    }

    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => b.$2.compareTo(a.$2));
    final best = candidates.first;

    // Require clear margin over any distinct second-best repeat elsewhere in the score.
    final minMargin = _stalledEventCount >= 6 ? 0.35 : 0.70;
    for (var i = 1; i < candidates.length; i++) {
      if ((candidates[i].$1 - best.$1).abs() > 2) {
        if (best.$2 - candidates[i].$2 < minMargin) {
          return null;
        }
        break;
      }
    }

    final targetPos = best.$1;
    final matchedSet = best.$4.toSet();
    if (targetPos > _currentIndex && (targetPos - _currentIndex) <= 10) {
      for (var s = _currentIndex + 1; s < targetPos; s++) {
        if (!matchedSet.contains(s) && !_matchedEventIndices.contains(s)) {
          _skippedEventIndices.add(s);
        }
      }
      _matchedEventIndices.addAll(matchedSet);
      _skippedEventIndices.removeAll(matchedSet);
    } else {
      // Far recovery jump: clear stale boxes from the old region and highlight cleanly here.
      _matchedEventIndices
        ..clear()
        ..addAll(matchedSet);
      _skippedEventIndices.clear();
    }

    _currentIndex = targetPos;
    _stalledEventCount = 0;
    _didRelocalizeOnLastStep = true;
    return timeline[_currentIndex];
  }

  /// Rhythm-free DP alignment of the last [tailCount] played events ending specifically
  /// at [endScorePos], returning `(score, strongMatchCount, matchedScoreIndices)`.
  (double, int, List<int>) _alignTailEndingAt(
    int endScorePos,
    int tailCount,
    int boundMin,
  ) {
    final k = math.min(tailCount, _playedHistory.length);
    if (k <= 0) return (0.0, 0, const []);

    final historyOffset = _playedHistory.length - k;
    final sliceStart = math.max(boundMin, endScorePos - (k + 2));
    final scoreLen = endScorePos - sliceStart + 1;
    if (scoreLen <= 0) return (-10.0, 0, const []);

    const double skipScorePenalty = -0.95;
    const double extraPlayedPenalty = -0.95;

    final dp = List<List<double>>.generate(
      k + 1,
      (_) => List<double>.filled(scoreLen + 1, double.negativeInfinity),
    );
    // Backpointers: 0 = diag, 1 = skipScore (left), 2 = extraPlayed (up)
    final bt = List<List<int>>.generate(
      k + 1,
      (_) => List<int>.filled(scoreLen + 1, 0),
    );
    final simGrid = List<List<double>>.generate(
      k + 1,
      (_) => List<double>.filled(scoreLen + 1, -1.2),
    );

    for (var j = 0; j <= scoreLen; j++) {
      dp[0][j] = 0.0;
    }
    for (var i = 1; i <= k; i++) {
      dp[i][0] = i * extraPlayedPenalty;
      bt[i][0] = 2;
    }

    for (var i = 1; i <= k; i++) {
      final playedEv = _playedHistory[historyOffset + i - 1];
      for (var j = 1; j <= scoreLen; j++) {
        final scoreEv = timeline[sliceStart + j - 1];
        final sim = eventSimilarity(playedEv, scoreEv);
        simGrid[i][j] = sim;

        final diag = dp[i - 1][j - 1] + sim;
        final skipScore = dp[i][j - 1] + skipScorePenalty;
        final extraPlayed = dp[i - 1][j] + extraPlayedPenalty;

        if (i == k && j == scoreLen) {
          dp[i][j] = diag;
          bt[i][j] = 0;
        } else if (diag >= skipScore && diag >= extraPlayed) {
          dp[i][j] = diag;
          bt[i][j] = 0;
        } else if (skipScore >= extraPlayed) {
          dp[i][j] = skipScore;
          bt[i][j] = 1;
        } else {
          dp[i][j] = extraPlayed;
          bt[i][j] = 2;
        }
      }
    }

    int strongMatches = 0;
    final matchedIndices = <int>[];
    int ci = k;
    int cj = scoreLen;
    while (ci > 0 && cj > 0) {
      final move = bt[ci][cj];
      if (move == 0) {
        if (simGrid[ci][cj] >= 0.90) {
          strongMatches++;
          matchedIndices.add(sliceStart + cj - 1);
        }
        ci--;
        cj--;
      } else if (move == 1) {
        cj--;
      } else {
        ci--;
      }
    }

    return (dp[k][scoreLen], strongMatches, matchedIndices);
  }

  /// Rhythm-free dynamic programming alignment comparing `_playedHistory` against
  /// the past score notes ending specifically at [endScorePos].
  double _scoreHistoryEndingAt(int endScorePos) {
    final boundMin = _loopStartIndex ?? 0;
    return _alignTailEndingAt(endScorePos, _playedHistory.length, boundMin).$1;
  }
}

/// Live microphone pitch-tracking service that converts mic audio -> discrete exact-MIDI
/// notes -> rhythm-free sequence-history score alignment to smoothly auto-scroll the strip.
class MusicFollowService extends ChangeNotifier {
  static const EventChannel _micChannel =
      EventChannel('com.cheatmusic.cheatmusic_reader/mic_pcm');

  final ValueChanged<ScoreBeatEvent> onEventTracked;
  final ValueChanged<ScoreBeatEvent>? onLoopWrapped;
  final bool Function()? limitRecoveryToVisibleProvider;
  final (int, int)? Function()? visibleBoundsProvider;

  MusicFollowState _state = MusicFollowState.idle;
  String _statusMessage = '';
  String _detectedPitchLabel = '';
  final MidiNoteDetector _detector = MidiNoteDetector();
  SequenceScoreFollower? _follower;
  StreamSubscription<dynamic>? _micSub;
  Timer? _autoLoopTimer;
  int? _loopStartIndex;
  int? _loopEndIndex;

  MusicFollowService({
    required this.onEventTracked,
    this.onLoopWrapped,
    this.limitRecoveryToVisibleProvider,
    this.visibleBoundsProvider,
  });

  MusicFollowState get state => _state;
  String get statusMessage => _statusMessage;
  String get detectedPitchLabel => _detectedPitchLabel;
  bool get isListening => _state == MusicFollowState.listening;
  bool get isActive => _state == MusicFollowState.listening;
  int get currentEventIndex => _follower?.currentIndex ?? 0;
  int get loopCount => _follower?.loopCount ?? 0;
  ScoreBeatEvent? get currentEvent => _follower?.currentEvent;
  Set<int> get matchedEventIndices => _follower?.matchedEventIndices ?? const {};
  Set<int> get skippedEventIndices => _follower?.skippedEventIndices ?? const {};

  static bool get isSupportedPlatform => Platform.isAndroid;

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
    _follower?.syncToIndex(index);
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

  void _scheduleAutoLoopWrap() {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = Timer(const Duration(milliseconds: 650), () {
      if (_state != MusicFollowState.listening) return;
      final follower = _follower;
      if (follower == null || !follower.isAtCompletedLoopEnd) return;
      final startEv = follower.resetToLoopStart(incrementLoop: true);
      if (startEv != null) {
        onLoopWrapped?.call(startEv);
        onEventTracked(startEv);
        notifyListeners();
      }
    });
  }

  void _onPcmChunk(dynamic raw) {
    if (_state != MusicFollowState.listening || raw is! Uint8List) return;
    final playedEvent = _detector.pushPcm16Bytes(raw);

    final nextLabel = _detector.currentActiveLabel;
    if (nextLabel != _detectedPitchLabel) {
      _detectedPitchLabel = nextLabel;
      notifyListeners();
    }

    if (playedEvent != null) {
      final follower = _follower;
      final limitVis = limitRecoveryToVisibleProvider?.call() ?? false;
      final visBounds = limitVis ? visibleBoundsProvider?.call() : null;
      final matched = follower?.processPlayedEvent(
        playedEvent,
        limitRecoveryToVisible: limitVis,
        visibleBounds: visBounds,
      );
      if (matched != null && follower != null) {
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
  }

  Future<void> stop() async {
    _autoLoopTimer?.cancel();
    _autoLoopTimer = null;
    await _micSub?.cancel();
    _micSub = null;
    _detectedPitchLabel = '';
    if (_state != MusicFollowState.idle) {
      _setState(MusicFollowState.idle, '');
    }
  }

  @override
  void dispose() {
    _autoLoopTimer?.cancel();
    unawaited(_micSub?.cancel());
    super.dispose();
  }
}
