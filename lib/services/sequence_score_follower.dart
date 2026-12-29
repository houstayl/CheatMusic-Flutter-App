import 'dart:math' as math;
import 'dart:typed_data';

import '../rendering/stave_strip_framing.dart';
import 'midi_note_detector.dart';

/// One timestamped played-MIDI entry recorded in [SequenceScoreFollower]'s rolling history.
class _TimestampedPlayedEntry {
  final int timeMs;
  final DetectedPlayedEvent event;

  const _TimestampedPlayedEntry({required this.timeMs, required this.event});
}

/// Barline-free causal score follower that maintains a timestamped log of played MIDI notes
/// (what was played and when) and aligns it against the score window the musician is looking at.
///
/// Key design principles:
/// 1. **Zero reliance on barlines**: aligns played MIDI note/chord sequences directly against
///    the score's chronological [ScoreBeatEvent] sequence.
/// 2. **Timestamped played-MIDI history alignment**: tracks exact inter-onset timing to merge
///    rolled two-hand chords cleanly, adapt to slow/fast playing pace, and verify any jump
///    against multi-note sequential agreement on the visible score.
/// 3. **Smooth, anti-jump cursor motion**: favors natural `0 / +1 / +2` progression, prevents
///    decoupled shadow belief paths from yanking the cursor backward, and resists teleporting
///    across identical repeated bars or during sight-reading fumbles.
class SequenceScoreFollower {
  static const int maxHistory = 32;
  static const double _negInf = -1e9;
  static const int _subC2MidiThreshold = 36; // C2 (65.4 Hz)
  static const int _bassC3MidiThreshold = 48; // C3 (130.8 Hz)

  final List<ScoreBeatEvent> timeline;
  final List<_TimestampedPlayedEntry> _playedLog = [];
  final List<int> _recentIoisMs = [];
  final Set<int> _matchedEventIndices = {};
  final Set<int> _skippedEventIndices = {};
  late Float64List _belief;
  late Int32List _matchStreak;
  late Float64List _localUniqueness;
  late Float64List _beatAmbiguity;
  int _sessionStartIndex = 0;
  int _currentIndex = 0;
  int? _loopStartIndex;
  int? _loopEndIndex;
  int _loopCount = 0;
  int _stalledEventCount = 0;
  int _eventsSinceAdvance = 0;
  int _forwardDivergeCount = 0;
  int _activeOctaveShift = 0;
  int _octUpStreak = 0;
  int _octDownStreak = 0;
  int _exactOctaveStreak = 0;
  int _lastOctCandPos = -1;
  bool _didWrapOnLastStep = false;
  bool _didRelocalizeOnLastStep = false;
  int _lastBestCandidateIndex = 0;
  double _lastBestCandidateSim = 0.0;
  double _lastCurrentIndexSim = 0.0;
  double _lastNextIndexSim = 0.0;
  int? _lastTimeMs;

  SequenceScoreFollower(
    this.timeline, {
    int initialIndex = 0,
    int? loopStartIndex,
    int? loopEndIndex,
  }) {
    _belief = Float64List(timeline.length)..fillRange(0, timeline.length, _negInf);
    _matchStreak = Int32List(timeline.length);
    _localUniqueness = Float64List(timeline.length);
    _beatAmbiguity = Float64List(timeline.length);
    if (timeline.isNotEmpty) {
      _precomputeLocalUniqueness();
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

  /// Score-structural uniqueness `[0.0 .. 1.0]` at beat [index]:
  /// - Near `0.0`: repetitive / similar adjacent phrases nearby (lean more on past history).
  /// - Near `1.0`: locally unique phrase with dissimilar neighbors (lean more on current input).
  double localUniquenessAt(int index) {
    if (index < 0 || index >= _localUniqueness.length) return 0.5;
    return _localUniqueness[index];
  }

  /// Symmetric pitch similarity `[0.0 .. 1.0]` between two score beat events.
  static double _scoreBeatSimilarity(ScoreBeatEvent a, ScoreBeatEvent b) {
    if (a.midiNotes.isNotEmpty && b.midiNotes.isNotEmpty) {
      double hitA = 0.0;
      for (final m in a.midiNotes) {
        if (b.midiNotes.contains(m)) {
          hitA += 1.0;
        } else if (b.pitchClasses.contains(((m % 12) + 12) % 12)) {
          hitA += 0.45;
        }
      }
      double hitB = 0.0;
      for (final m in b.midiNotes) {
        if (a.midiNotes.contains(m)) {
          hitB += 1.0;
        } else if (a.pitchClasses.contains(((m % 12) + 12) % 12)) {
          hitB += 0.45;
        }
      }
      return ((hitA / a.midiNotes.length) + (hitB / b.midiNotes.length)) * 0.5;
    }
    if (a.pitchClasses.isNotEmpty && b.pitchClasses.isNotEmpty) {
      int overlap = 0;
      for (final pc in a.pitchClasses) {
        if (b.pitchClasses.contains(pc)) overlap++;
      }
      return (2.0 * overlap) / (a.pitchClasses.length + b.pitchClasses.length);
    }
    return 0.0;
  }

  /// Precompute per-beat local phrase uniqueness & beat ambiguity across a ±22-beat
  /// neighborhood so repetitive phrases automatically demand longer past-input history
  /// while unique passages can lean more on current user input.
  void _precomputeLocalUniqueness() {
    final n = timeline.length;
    const radius = 22;
    for (var j = 0; j < n; j++) {
      final lo = math.max(0, j - radius);
      final hi = math.min(n - 1, j + radius);
      double maxBeatSim = 0.0;
      double maxPhraseSim = 0.0;

      for (var k = lo; k <= hi; k++) {
        if (k == j) continue;
        final dist = (j - k).abs();
        final distW = dist <= 12 ? 1.0 : 0.88;
        final s0 = _scoreBeatSimilarity(timeline[j], timeline[k]);
        final ws0 = s0 * distW;
        if (ws0 > maxBeatSim) maxBeatSim = ws0;

        if (dist >= 2) {
          // Compare 3-beat motif ending at j vs ending at k.
          double sum = s0;
          int count = 1;
          if (j >= 1 && k >= 1) {
            sum += _scoreBeatSimilarity(timeline[j - 1], timeline[k - 1]);
            count++;
          }
          if (j >= 2 && k >= 2) {
            sum += _scoreBeatSimilarity(timeline[j - 2], timeline[k - 2]);
            count++;
          }
          final pSim = (sum / count) * distW;
          if (pSim > maxPhraseSim) maxPhraseSim = pSim;
        }
      }

      // Slight distinctiveness boost for rich multi-note chords (>=3 notes) whose full chord
      // isn't duplicated nearby.
      final chordBonus = (timeline[j].midiNotes.length >= 3 && maxPhraseSim < 0.65) ? 0.08 : 0.0;
      final ambiguity = (0.65 * maxPhraseSim + 0.35 * maxBeatSim).clamp(0.0, 1.0);
      _beatAmbiguity[j] = maxBeatSim.clamp(0.0, 1.0);
      _localUniqueness[j] = (1.0 - ambiguity + chordBonus).clamp(0.0, 1.0);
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
  List<DetectedPlayedEvent> get playedHistory =>
      List.unmodifiable(_playedLog.map((e) => e.event));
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
        _belief[j] = -2.4 * (j - anchor).abs();
      }
    }
  }

  double _medianIoiMs() {
    if (_recentIoisMs.isEmpty) return 400.0;
    final sorted = List<int>.from(_recentIoisMs)..sort();
    return sorted[sorted.length ~/ 2].toDouble();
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

  void _resetTrackingCounters() {
    _recentIoisMs.clear();
    _stalledEventCount = 0;
    _eventsSinceAdvance = 0;
    _forwardDivergeCount = 0;
    _activeOctaveShift = 0;
    _octUpStreak = 0;
    _octDownStreak = 0;
    _exactOctaveStreak = 0;
    _lastOctCandPos = -1;
  }

  /// Reset back to the start of the active loop section (for auto-looping reps).
  ScoreBeatEvent? resetToLoopStart({bool incrementLoop = true}) {
    if (timeline.isEmpty || !hasLoopBounds) return null;
    if (incrementLoop) _loopCount++;
    _currentIndex = _loopStartIndex!;
    _sessionStartIndex = _currentIndex;
    _playedLog.clear();
    _matchedEventIndices.clear();
    _skippedEventIndices.clear();
    _lastTimeMs = null;
    _resetTrackingCounters();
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
    _playedLog.clear();
    _matchedEventIndices.clear();
    _skippedEventIndices.clear();
    _lastTimeMs = null;
    _resetTrackingCounters();
    _didWrapOnLastStep = false;
    _didRelocalizeOnLastStep = false;
    _resetBeliefAround(_currentIndex);
  }

  /// Balanced similarity between newly struck MIDI note(s) in [played] and [score]
  /// in `[-1.15 .. +2.20]`, prioritizing exact MIDI pitch while tolerating partial
  /// two-hand chords, low-bass 2nd/4th phone-mic harmonics, active `8va`/`8vb` shifts,
  /// and ±1 octave harmonics.
  static double eventSimilarity(
    DetectedPlayedEvent played,
    ScoreBeatEvent score, {
    int octaveShiftSemis = 0,
  }) {
    final playedNew = played.newMidiNotes.isNotEmpty ? played.newMidiNotes : played.midiNotes;

    if (score.midiNotes.isNotEmpty && playedNew.isNotEmpty) {
      double newExactEquiv = 0.0;
      double bassHarmEquiv = 0.0;
      int newOctaveOffMatches = 0;
      for (final pMidi in playedNew) {
        if (score.midiNotes.contains(pMidi)) {
          newExactEquiv += 1.0;
        } else if (octaveShiftSemis == 12 &&
            pMidi >= 84 &&
            score.midiNotes.contains(pMidi - 12)) {
          // Active confirmed treble 8va (+12) passage (written >= C5, played >= C6): strong match,
          // still strictly below exact pitch (+2.20) so returning to written octave wins cleanly.
          newExactEquiv += 0.68;
        } else if (octaveShiftSemis == -12 &&
            pMidi <= 48 &&
            score.midiNotes.contains(pMidi + 12)) {
          // Active confirmed bass 8vb (-12) passage (written <= C4, played <= C3).
          newExactEquiv += 0.68;
        } else if (pMidi - 12 < _subC2MidiThreshold &&
            score.midiNotes.contains(pMidi - 12)) {
          // Deep bass notes below C2 radiate strongly at their 2nd harmonic on acoustic
          // pianos and phone microphones; treat +12 as a primary bass match.
          newExactEquiv += 0.85;
        } else if (pMidi - 12 < _bassC3MidiThreshold &&
            score.midiNotes.contains(pMidi - 12)) {
          // Octave-2 bass (C2..B2, 65–123 Hz) 2nd harmonic (C3..B3): beats +1 threshold (0.75)
          // while staying strictly below exact-match anchors (>= 0.95) and above 4th harmonics.
          bassHarmEquiv += 0.84;
        } else if (pMidi - 24 < _subC2MidiThreshold &&
            score.midiNotes.contains(pMidi - 24)) {
          // Sub-C2 bass (A0..B1, e.g. G1 -> G3) 4th harmonic (+24): strictly below octave-2 2nd
          // harmonic so G3 never scores higher on G1 than on G2 during G1/G2 tremolos.
          bassHarmEquiv += 0.78;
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
        return 0.65 + 0.75 * precision + 0.80 * recall;
      }

      if (bassHarmEquiv > 0.0) {
        return (bassHarmEquiv / playedNew.length).clamp(0.0, 0.84);
      }

      if (newOctaveOffMatches > 0) {
        final precision = (newOctaveOffMatches / playedNew.length).clamp(0.0, 1.0);
        return 0.55 * precision;
      }
      return -1.15;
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
        return 0.50 + 0.70 * precision + 0.60 * recall;
      }
      return -1.15;
    }

    return -1.0;
  }

  static bool _matchesOnlyAtOctaveShift(
    DetectedPlayedEvent played,
    ScoreBeatEvent score,
    int shiftSemis,
  ) {
    final playedNew = played.newMidiNotes.isNotEmpty ? played.newMidiNotes : played.midiNotes;
    if (playedNew.isEmpty || score.midiNotes.isEmpty) return false;
    bool hasExact = false;
    bool hasShifted = false;
    for (final m in playedNew) {
      if (score.midiNotes.contains(m)) hasExact = true;
      // Only treat high-treble (+12, played >= C6 / written >= C5) as 8va and low-bass
      // (-12, played <= C3 / written <= C4) as 8vb so bass 2nd harmonics (e.g. C3 -> C4)
      // never falsely activate 8va mode.
      if (shiftSemis == 12 && m >= 84 && score.midiNotes.contains(m - 12)) {
        hasShifted = true;
      } else if (shiftSemis == -12 && m <= 48 && score.midiNotes.contains(m + 12)) {
        hasShifted = true;
      }
    }
    return hasShifted && !hasExact;
  }

  /// Semi-global sequence alignment of the recent timestamped played-MIDI log against
  /// candidate ending score positions in `[visMin .. visMax]` (the score the user is looking at).
  ///
  /// Returns `(bestEndIndex, bestRawScore, distinctMatchedBeats, bestLocalScore, bestCompetitorScore)`.
  (int bestEnd, double bestRaw, int distinctMatches, double localBest, double competitorBest)
      _alignRecentWindow({
    required int visMin,
    required int visMax,
    required int boundMin,
    int maxEvents = 7,
    int maxAgeMs = 8000,
    int minEvents = 3,
    double distScale = 1.0,
    bool preferCloserOnTie = true,
  }) {
    if (_playedLog.isEmpty || visMin > visMax) {
      return (_currentIndex, _negInf, 0, _negInf, _negInf);
    }

    final nowMs = _playedLog.last.timeMs;
    final rev = <_TimestampedPlayedEntry>[];
    for (var i = _playedLog.length - 1; i >= 0; i--) {
      final entry = _playedLog[i];
      if (rev.isNotEmpty && (rev.last.timeMs - entry.timeMs) > 4000 && rev.length >= minEvents) {
        break;
      }
      if ((nowMs - entry.timeMs) > maxAgeMs && rev.length >= minEvents) {
        break;
      }
      rev.add(entry);
      if (rev.length >= maxEvents) break;
    }
    final seqLen = rev.length;
    if (seqLen < minEvents) {
      return (_currentIndex, _negInf, 0, _negInf, _negInf);
    }
    final seq = rev.reversed.toList(growable: false);

    final bandLo = math.max(boundMin, visMin - seqLen);
    final bandHi = visMax;
    final width = bandHi - bandLo + 1;
    if (width <= 0) {
      return (_currentIndex, _negInf, 0, _negInf, _negInf);
    }

    var prevDp = Float64List(width)..fillRange(0, width, _negInf);
    var prevMc = Int32List(width);

    final firstEv = seq[0].event;
    for (var idx = 0; idx < width; idx++) {
      final em = eventSimilarity(
        firstEv,
        timeline[bandLo + idx],
        octaveShiftSemis: _activeOctaveShift,
      );
      prevDp[idx] = em;
      prevMc[idx] = em >= 0.90 ? 1 : 0;
    }

    for (var t = 1; t < seqLen; t++) {
      final curDp = Float64List(width)..fillRange(0, width, _negInf);
      final curMc = Int32List(width);
      final ev = seq[t].event;
      final dt = seq[t].timeMs - seq[t - 1].timeMs;

      for (var idx = 0; idx < width; idx++) {
        final em = eventSimilarity(
          ev,
          timeline[bandLo + idx],
          octaveShiftSemis: _activeOctaveShift,
        );
        final isClean = em >= 0.90 ? 1 : 0;
        double bestPrev = _negInf;
        int bestMc = 0;

        // Stay (delta = 0): cheap for rolled chords (< 160 ms) or an extra/stray played note.
        final stayPen = dt < 160 ? 0.05 : (em <= 0.0 ? 0.20 : 0.55);
        final stayCand = prevDp[idx] - stayPen + (em > 0.0 ? em : -0.45);
        if (stayCand > bestPrev) {
          bestPrev = stayCand;
          bestMc = prevMc[idx];
        }

        // Step +1 (normal beat-by-beat progression).
        if (idx >= 1) {
          final pen1 = em > 0.0 ? 0.0 : 1.80;
          final c1 = prevDp[idx - 1] - pen1 + em;
          if (c1 > bestPrev) {
            bestPrev = c1;
            bestMc = prevMc[idx - 1] + isClean;
          }
        }

        // Step +2 (1 skipped/masked score beat).
        if (idx >= 2) {
          final pen2 = em > 0.0 ? 1.15 : 3.20;
          final c2 = prevDp[idx - 2] - pen2 + em;
          if (c2 > bestPrev) {
            bestPrev = c2;
            bestMc = prevMc[idx - 2] + isClean;
          }
        }

        // Step +3 (2 skipped fast score beats).
        if (idx >= 3 && em > 0.70) {
          final c3 = prevDp[idx - 3] - 2.40 + em;
          if (c3 > bestPrev) {
            bestPrev = c3;
            bestMc = prevMc[idx - 3] + isClean;
          }
        }

        curDp[idx] = bestPrev;
        curMc[idx] = bestMc;
      }

      prevDp = curDp;
      prevMc = curMc;
    }

    int bestEnd = _currentIndex;
    double bestAdj = _negInf;
    double bestRaw = _negInf;
    int bestMc = 0;
    double localBest = _negInf;

    for (var j = visMin; j <= visMax; j++) {
      final idx = j - bandLo;
      final raw = prevDp[idx];
      final mc = prevMc[idx];
      if ((j - _currentIndex).abs() <= 2 && raw > localBest) {
        localBest = raw;
      }
      final d = j - _currentIndex;
      // Smooth, strictly increasing locality prior: prefers closer occurrences of identical
      // phrases even past 12 beats, preventing overshooting to the 2nd repetition.
      final double distPen;
      if (d == 0) {
        distPen = 0.0;
      } else if (d > 0) {
        final base = math.min(1.6, 0.14 * d) + math.max(0, d - 12) * 0.05;
        distPen = distScale * (base + (d >= 4 ? 0.50 : 0.0) + (d >= 8 ? 0.35 : 0.0));
      } else {
        final absD = d.abs();
        final base = 2.0 + math.min(3.6, 0.32 * absD) + math.max(0, absD - 12) * 0.05;
        distPen = distScale * base;
      }
      final adj = raw - distPen;
      if (adj > bestAdj) {
        bestAdj = adj;
        bestRaw = raw;
        bestEnd = j;
        bestMc = mc;
      }
    }

    // Closer-match anti-overshoot guard: if a forward jump picked a far occurrence of a
    // repeated phrase when a closer forward occurrence explains the sequence almost as well,
    // snap to the closer occurrence so we never overshoot past what the user is reading!
    if (preferCloserOnTie && bestEnd - _currentIndex >= 6) {
      final startScan = math.max(visMin, _currentIndex + 1);
      final endScan = bestEnd - 4;
      for (var j = startScan; j <= endScan; j++) {
        final idx = j - bandLo;
        final raw = prevDp[idx];
        final mc = prevMc[idx];
        if (raw >= bestRaw - 1.05 && mc >= math.max(2, bestMc - 1)) {
          bestEnd = j;
          bestRaw = raw;
          bestMc = mc;
          break;
        }
      }
    }

    // Best competing raw score outside [bestEnd - 2 .. bestEnd + 2] and outside
    // [_currentIndex - 2 .. _currentIndex + 2] (already measured by localBest).
    // For forward moves (bestEnd > _currentIndex), ignore competitors *even farther ahead*
    // (j > bestEnd + 2): a later repetition of the same phrase must never deadlock a stuck
    // cursor from catching up to the closest forward occurrence! Earlier forward occurrences
    // and backward positions ARE still checked to prevent overshooting or mis-jumping.
    double competitorBest = _negInf;
    final compHi = bestEnd > _currentIndex ? math.min(visMax, bestEnd - 3) : visMax;
    for (var j = visMin; j <= compHi; j++) {
      if ((j - bestEnd).abs() <= 2) continue;
      if ((j - _currentIndex).abs() <= 2) continue;
      final raw = prevDp[j - bandLo];
      if (raw > competitorBest) {
        competitorBest = raw;
      }
    }

    return (bestEnd, bestRaw, bestMc, localBest, competitorBest);
  }

  static double _marginOverLocal(double seqScore, double localSeq) =>
      localSeq > _negInf / 2 ? (seqScore - localSeq) : seqScore;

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
    bool acousticMicInput = true,
  }) {
    final n = timeline.length;
    if (n == 0) return null;
    _didWrapOnLastStep = false;
    _didRelocalizeOnLastStep = false;

    final nowMs = nowOverride?.millisecondsSinceEpoch ??
        played.timeMs ??
        DateTime.now().millisecondsSinceEpoch;
    final dtMs = _lastTimeMs == null ? 1000 : math.max(0, nowMs - _lastTimeMs!);
    final boundMin = _loopStartIndex ?? 0;
    final boundMax = _loopEndIndex ?? (n - 1);

    // Acoustic bass harmonic-echo filter: on acoustic pianos and phone mics, a loud low bass
    // note (< E3 / MIDI 52) frequently spawns a secondary 2nd-harmonic (+12) or 3rd-harmonic (+19)
    // onset 1–2 FFT frames (<= 115 ms) later. Suppressing pure harmonic echoes prevents double-
    // stepping the cursor ahead during octave/ostinato bass patterns (e.g. G2 -> G3 echo).
    // Disabled for clean USB/Bluetooth MIDI keyboards, and never advances _lastTimeMs on suppress
    // so echoes cannot chain suppression onto genuine subsequent notes.
    if (acousticMicInput && _playedLog.isNotEmpty && dtMs <= 115) {
      final prevNew = _playedLog.last.event.newMidiNotes;
      final curNew = played.newMidiNotes;
      if (prevNew.isNotEmpty && curNew.isNotEmpty) {
        final isPureBassEcho = curNew.every(
          (m) =>
              (m - 12 < 52 && prevNew.contains(m - 12)) ||
              (m - 19 < 48 && prevNew.contains(m - 19)),
        );
        if (isPureBassEcho) {
          return null;
        }
      }
    }

    // Smart rolled-chord merge: merge fast complementary attacks (< 130 ms) into the latest
    // played-MIDI log entry when the current multi-note chord explains them and cur+1 does not.
    final nextIdx = math.min(boundMax, _currentIndex + 1);
    final curEmPre = eventSimilarity(
      played,
      timeline[_currentIndex],
      octaveShiftSemis: _activeOctaveShift,
    );
    final next1EmPre = nextIdx != _currentIndex
        ? eventSimilarity(played, timeline[nextIdx], octaveShiftSemis: _activeOctaveShift)
        : -1.15;
    if (_playedLog.isNotEmpty &&
        dtMs < 130 &&
        timeline[_currentIndex].midiNotes.length > 1 &&
        curEmPre >= 0.90 &&
        next1EmPre < 0.90) {
      final prev = _playedLog.last.event;
      final mergedNew = {...prev.newMidiNotes, ...played.newMidiNotes};
      final mergedAll = {...prev.midiNotes, ...played.midiNotes};
      final mergedPcs = mergedNew.map((m) => ((m % 12) + 12) % 12).toSet();
      final sorted = mergedNew.toList()..sort();
      _playedLog[_playedLog.length - 1] = _TimestampedPlayedEntry(
        timeMs: nowMs,
        event: DetectedPlayedEvent(
          midiNotes: mergedAll,
          newMidiNotes: mergedNew,
          pitchClasses: mergedPcs,
          label: sorted.take(4).map(DetectedPlayedEvent.midiToName).join(' '),
          timeMs: nowMs,
        ),
      );
      _lastTimeMs = nowMs;
      return null;
    }

    // Automatic 8va (+12) / 8vb (-12) passage detection: if 2 consecutive forward beats match
    // strictly one octave above/below the written score (e.g. an unmarked 8va passage), enable
    // temporary octave-shift tolerance; clear automatically once exact-octave notes return.
    final probeBase = _lastOctCandPos >= _currentIndex && _lastOctCandPos <= _currentIndex + 3
        ? _lastOctCandPos
        : _currentIndex;
    int? hitOctUpPos;
    int? hitOctDownPos;
    for (var step = 1; step <= 2; step++) {
      final cand = probeBase + step;
      if (cand > boundMax) break;
      if (hitOctUpPos == null && _matchesOnlyAtOctaveShift(played, timeline[cand], 12)) {
        hitOctUpPos = cand;
      }
      if (hitOctDownPos == null && _matchesOnlyAtOctaveShift(played, timeline[cand], -12)) {
        hitOctDownPos = cand;
      }
    }
    final exactNextHit = nextIdx != _currentIndex &&
        eventSimilarity(played, timeline[nextIdx], octaveShiftSemis: 0) >= 0.95;
    if (exactNextHit) {
      _octUpStreak = 0;
      _octDownStreak = 0;
      _lastOctCandPos = -1;
      _exactOctaveStreak++;
      if (_activeOctaveShift != 0 && _exactOctaveStreak >= 2) {
        _activeOctaveShift = 0;
      }
    } else {
      _exactOctaveStreak = 0;
      if (hitOctUpPos != null) {
        _octUpStreak++;
        _octDownStreak = 0;
        _lastOctCandPos = hitOctUpPos;
        if (_octUpStreak >= 2) {
          _activeOctaveShift = 12;
        }
      } else if (hitOctDownPos != null) {
        _octDownStreak++;
        _octUpStreak = 0;
        _lastOctCandPos = hitOctDownPos;
        if (_octDownStreak >= 2) {
          _activeOctaveShift = -12;
        }
      } else {
        _octUpStreak = math.max(0, _octUpStreak - 1);
        _octDownStreak = math.max(0, _octDownStreak - 1);
        if (_octUpStreak == 0 && _octDownStreak == 0) {
          _lastOctCandPos = -1;
        }
      }
    }

    // Recompute cur/next1 emission if 8va/8vb just activated on this beat.
    final curEmNow = eventSimilarity(
      played,
      timeline[_currentIndex],
      octaveShiftSemis: _activeOctaveShift,
    );
    final next1EmNow = nextIdx != _currentIndex
        ? eventSimilarity(played, timeline[nextIdx], octaveShiftSemis: _activeOctaveShift)
        : -1.15;

    if (dtMs >= 80 && dtMs <= 2500) {
      _recentIoisMs.add(dtMs);
      if (_recentIoisMs.length > 12) {
        _recentIoisMs.removeAt(0);
      }
    }
    final medIoiMs = _medianIoiMs();

    _playedLog.add(_TimestampedPlayedEntry(timeMs: nowMs, event: played));
    if (_playedLog.length > maxHistory) {
      _playedLog.removeAt(0);
    }
    _lastTimeMs = nowMs;

    // Practice loop wrap: when the final beat of the loop has been completed and the user
    // strikes the loop's opening beat, seamlessly wrap back to boundMin.
    if (hasLoopBounds &&
        _currentIndex == boundMax &&
        _matchedEventIndices.contains(boundMax)) {
      final loopStartSim = eventSimilarity(played, timeline[boundMin]);
      if (loopStartSim >= 1.0 && (boundMin != boundMax || _playedLog.length >= 2)) {
        _loopCount++;
        _currentIndex = boundMin;
        _sessionStartIndex = boundMin;
        _playedLog
          ..clear()
          ..add(_TimestampedPlayedEntry(timeMs: nowMs, event: played));
        _matchedEventIndices
          ..clear()
          ..add(boundMin);
        _skippedEventIndices.clear();
        _resetTrackingCounters();
        _didWrapOnLastStep = true;
        _resetBeliefAround(boundMin);
        return timeline[_currentIndex];
      }
    }

    // Lock onto the initial beat first if not yet matched.
    if (!_matchedEventIndices.contains(_currentIndex) && curEmNow >= 0.90) {
      _matchedEventIndices.add(_currentIndex);
      _stalledEventCount = 0;
      _eventsSinceAdvance = 0;
      _resetBeliefAround(_currentIndex);
      return timeline[_currentIndex];
    }

    final visMin = (limitRecoveryToVisible && visibleBounds != null)
        ? math.max(boundMin, visibleBounds.$1)
        : boundMin;
    final visMax = (limitRecoveryToVisible && visibleBounds != null)
        ? math.min(boundMax, visibleBounds.$2)
        : boundMax;

    final activeMin = (limitRecoveryToVisible && visibleBounds != null)
        ? math.max(boundMin, math.min(visMin, _currentIndex - 2))
        : boundMin;
    final activeMax = (limitRecoveryToVisible && visibleBounds != null)
        ? math.min(boundMax, math.max(visMax, _currentIndex + 3))
        : boundMax;

    // 1. Causal local Forward-Viterbi belief update over [activeMin .. activeMax].
    double globalBest = _negInf;
    int globalBestIdx = _currentIndex;
    for (var i = activeMin; i <= activeMax; i++) {
      if (_belief[i] > globalBest) {
        globalBest = _belief[i];
        globalBestIdx = i;
      }
    }

    final nextBelief = Float64List(n)..fillRange(0, n, _negInf);
    final nextStreak = Int32List(n);

    for (var j = activeMin; j <= activeMax; j++) {
      final em = eventSimilarity(played, timeline[j], octaveShiftSemis: _activeOctaveShift);
      final isCleanMatch = em >= 0.85;
      final dist = (j - globalBestIdx).abs();

      double bestPrev = _negInf;
      int bestOrigin = -1; // -1 = far jump, 0 = stay, 1/2/3 = fwd step, -2 = back step

      final allowFarJump = !limitRecoveryToVisible ||
          (visibleBounds != null && j >= visMin && j <= visMax);
      if (allowFarJump && dist > 0) {
        // Unique targets can seed a recovery hypothesis faster than repetitive phrases!
        final uniq = _localUniqueness[j];
        final jumpBase = 8.6 - 1.6 * uniq;
        bestPrev = globalBest - (jumpBase + math.min(9.5, dist * 0.11));
        bestOrigin = -1;
      }

      // Stay (0)
      final stayPen = em <= 0.0
          ? 0.0
          : (dtMs < 220 && timeline[j].midiNotes.length > 1)
              ? 0.15
              : 0.50;
      if (_belief[j] > _negInf / 2 && _belief[j] - stayPen > bestPrev) {
        bestPrev = _belief[j] - stayPen;
        bestOrigin = 0;
      }

      // Step +1 (normal beat progression)
      final step1Pen = em <= 0.0 ? 1.75 : 0.0;
      if (j - 1 >= activeMin &&
          _belief[j - 1] > _negInf / 2 &&
          _belief[j - 1] - step1Pen > bestPrev) {
        bestPrev = _belief[j - 1] - step1Pen;
        bestOrigin = 1;
      }

      // Step +2 (1 skipped/masked note; adapts smoothly to playing pace)
      final step2Pen = em <= 0.0 ? 3.00 : (dtMs > medIoiMs * 1.25 ? 1.05 : 1.30);
      if (j - 2 >= activeMin &&
          _belief[j - 2] > _negInf / 2 &&
          _belief[j - 2] - step2Pen > bestPrev) {
        bestPrev = _belief[j - 2] - step2Pen;
        bestOrigin = 2;
      }

      // Step +3 (2 skipped fast notes)
      final step3Pen = em <= 0.0 ? 4.80 : 2.75;
      if (j - 3 >= activeMin &&
          _belief[j - 3] > _negInf / 2 &&
          _belief[j - 3] - step3Pen > bestPrev) {
        bestPrev = _belief[j - 3] - step3Pen;
        bestOrigin = 3;
      }

      // Step -1 (tiny local step back; strongly resisted to prevent jitter)
      final stepBackPen = em <= 0.0 ? 4.20 : 3.40;
      if (j + 1 <= activeMax &&
          _belief[j + 1] > _negInf / 2 &&
          _belief[j + 1] - stepBackPen > bestPrev) {
        bestPrev = _belief[j + 1] - stepBackPen;
        bestOrigin = -2;
      }

      if (bestPrev > _negInf / 2) {
        nextBelief[j] = bestPrev + em;
        if (bestOrigin == 1 || bestOrigin == 2 || bestOrigin == 3) {
          nextStreak[j] = isCleanMatch ? (_matchStreak[j - bestOrigin] + 1) : 0;
        } else if (bestOrigin == 0) {
          nextStreak[j] = isCleanMatch ? _matchStreak[j] : math.max(0, _matchStreak[j] - 1);
        } else {
          nextStreak[j] = isCleanMatch ? 1 : 0;
        }
      }
    }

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

    final winEm = eventSimilarity(played, timeline[bestPos], octaveShiftSemis: _activeOctaveShift);
    final curEm = curEmNow;
    final next1Em = next1EmNow;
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
      if (delta != 0) {
        _eventsSinceAdvance = 0;
      }
      if (reanchorBelief || bestPos < _currentIndex + 4) {
        _forwardDivergeCount = 0;
      }
      if (reanchorBelief) {
        _resetBeliefAround(targetPos);
      }
      return timeline[_currentIndex];
    }

    // Track sustained forward Viterbi divergence (even if local +1 creeps along a shared bass
    // ostinato while the real melody has already moved 4+ beats ahead).
    final viterbiDelta = bestPos - _currentIndex;
    final viterbiLead = _belief[bestPos] - _belief[_currentIndex];
    if (viterbiDelta >= 4 && viterbiLead >= 1.50) {
      _forwardDivergeCount++;
    } else if (viterbiDelta < 3) {
      _forwardDivergeCount = 0;
    }
    final effectiveStall = math.max(_eventsSinceAdvance, _forwardDivergeCount);

    /// Evaluate whether [targetPos] (`delta = targetPos - _currentIndex`) is confirmed by
    /// uniqueness-adaptive recent sequence alignment:
    /// - Repetitive / similar nearby phrases (`localUniqueness` low): lean heavily on LONGER
    ///   past-input history (`maxEvents = 14`) and require clear margin over competing phrases.
    /// - Locally unique phrases (`localUniqueness` high): lean more on current input
    ///   (`maxEvents = 5`) so stuck cursors catch up cleanly without needing manual drags.
    bool verifyMoveWithAdaptiveHistory({
      required int targetPos,
      required int delta,
      required int streak,
      required double beliefLead,
    }) {
      final curUniq = _localUniqueness[_currentIndex];
      final tgtUniq = _localUniqueness[targetPos];
      // Average uniqueness of the 3-beat target landing zone.
      double zoneUniq = tgtUniq;
      int uCnt = 1;
      if (targetPos >= 1) {
        zoneUniq += _localUniqueness[targetPos - 1];
        uCnt++;
      }
      if (targetPos >= 2) {
        zoneUniq += _localUniqueness[targetPos - 2];
        uCnt++;
      }
      zoneUniq /= uCnt;

      // Target has nearby similar phrases -> incorporate longer past-input history to disambiguate
      // WHICH occurrence of the phrase we are on. Unique target -> lean on current input!
      final isRepetitiveTarget = zoneUniq < 0.45;
      final isRepetitiveBoth = curUniq < 0.42 && zoneUniq < 0.50;
      final useLongHistory = isRepetitiveTarget || isRepetitiveBoth;
      final isHighlyUniqueTarget = zoneUniq >= 0.58 && tgtUniq >= 0.50;

      // Primary alignment: longer history when target has similar nearby phrases; medium otherwise.
      final primaryMaxEvents = useLongHistory ? 14 : 7;
      final primaryMaxAgeMs = useLongHistory ? 14000 : 8500;
      final primaryDistScale = useLongHistory ? 1.25 : 0.90;
      final (seqEnd, seqScore, seqMc, localSeq, compBest) = _alignRecentWindow(
        visMin: visMin,
        visMax: visMax,
        boundMin: boundMin,
        maxEvents: primaryMaxEvents,
        maxAgeMs: primaryMaxAgeMs,
        distScale: primaryDistScale,
      );
      final seqAgrees = (seqEnd - targetPos).abs() <= 2;
      final seqMargin = _marginOverLocal(seqScore, localSeq);
      final compMargin = compBest > _negInf / 2 ? (seqScore - compBest) : 6.0;

      if (delta > 0) {
        // 1. Primary path (history-length adapted to local phrase uniqueness).
        final reqStreak = useLongHistory
            ? (delta <= 6 ? 3 : 4)
            : (delta <= 6 ? 2 : 3);
        final reqMc = useLongHistory ? 4 : 3;
        final reqMargin = useLongHistory ? 2.85 : 1.90;
        final reqCompMargin = useLongHistory ? 1.35 : 0.45;

        if (seqAgrees &&
            seqMc >= reqMc &&
            seqMargin >= reqMargin &&
            compMargin >= reqCompMargin &&
            ((streak >= reqStreak && beliefLead >= 1.25) ||
                (effectiveStall >= 5 && beliefLead >= 2.00))) {
          return true;
        }

        // 2. High-uniqueness current-input fast-path: when the target phrase is genuinely
        //    distinct from all neighbors and the cursor has stalled, lean on current input!
        if (isHighlyUniqueTarget && effectiveStall >= 4) {
          final (shortEnd, shortScore, shortMc, shortLocal, shortComp) = _alignRecentWindow(
            visMin: visMin,
            visMax: visMax,
            boundMin: boundMin,
            maxEvents: 5,
            maxAgeMs: 6500,
            minEvents: 2,
            distScale: 0.72,
          );
          final shortAgrees = (shortEnd - targetPos).abs() <= 2;
          final shortMargin = _marginOverLocal(shortScore, shortLocal);
          final shortCompMargin = shortComp > _negInf / 2 ? (shortScore - shortComp) : 6.0;
          if (shortAgrees &&
              shortMc >= 2 &&
              shortMargin >= 2.10 &&
              shortCompMargin >= 1.35 &&
              (beliefLead >= 1.75 || effectiveStall >= 6)) {
            return true;
          }
        }

        // 3. Prolonged-stall Viterbi rescue: if the cursor has been stuck or diverging from
        //    Viterbi for 8+ events (e.g. tremolos/pedal wash/missing notes) and a forward path
        //    has built a clear lead over current position and earlier competitors, catch up!
        if (effectiveStall >= 8 &&
            beliefLead >= 2.60 &&
            (streak >= 2 || effectiveStall >= 10)) {
          final (shortEnd, shortScore, shortMc, shortLocal, shortComp) = _alignRecentWindow(
            visMin: visMin,
            visMax: visMax,
            boundMin: boundMin,
            maxEvents: useLongHistory ? 12 : 6,
            maxAgeMs: useLongHistory ? 12000 : 7500,
            minEvents: 2,
            distScale: useLongHistory ? 1.15 : 0.70,
          );
          final agrees = (shortEnd - targetPos).abs() <= 3;
          final margin = _marginOverLocal(shortScore, shortLocal);
          final cMargin = shortComp > _negInf / 2 ? (shortScore - shortComp) : 6.0;
          if (agrees &&
              shortMc >= (useLongHistory ? 3 : 2) &&
              margin >= (useLongHistory ? 2.40 : 1.60) &&
              cMargin >= (useLongHistory ? 1.15 : 0.45)) {
            return true;
          }
          // Suffix rescue after a long stall across masked gaps (e.g. un-detected bass tremolo
          // bars between two distinct chords): if the latest 6 events lock cleanly onto the
          // forward target while current position fails, bridge the gap instead of freezing!
          if (useLongHistory && effectiveStall >= 10) {
            final (sufEnd, sufScore, sufMc, sufLocal, sufComp) = _alignRecentWindow(
              visMin: visMin,
              visMax: visMax,
              boundMin: boundMin,
              maxEvents: 6,
              maxAgeMs: 7500,
              minEvents: 3,
              distScale: 0.90,
            );
            final sufAgrees = (sufEnd - targetPos).abs() <= 3;
            final sufMargin = _marginOverLocal(sufScore, sufLocal);
            final sufCompMargin = sufComp > _negInf / 2 ? (sufScore - sufComp) : 6.0;
            if (sufAgrees && sufMc >= 3 && sufMargin >= 2.60 && sufCompMargin >= 1.25) {
              return true;
            }
          }
        }
        return false;
      } else {
        // Backward moves: require clear confirmation; stricter when target has similar phrases nearby.
        final reqBackMc = useLongHistory ? 5 : 4;
        final reqBackMargin = useLongHistory ? 4.40 : 3.20;
        final reqBackComp = useLongHistory ? 2.00 : 0.90;
        return streak >= 4 &&
            beliefLead >= 3.00 &&
            seqAgrees &&
            seqMc >= reqBackMc &&
            seqMargin >= reqBackMargin &&
            compMargin >= reqBackComp;
      }
    }

    // 2. Smooth local progression & uniqueness-adaptive jump verification.
    if (bestPos != _currentIndex) {
      final delta = bestPos - _currentIndex;
      final beliefLead = _belief[bestPos] - _belief[_currentIndex];
      final streak = _matchStreak[bestPos];

      // Priority 1: Normal +1 beat progression.
      // Guard against double-stepping onto an octave-2 bass harmonic when the current beat is
      // already an exact pitch match (e.g. G#3 staying on G#3 instead of leaping onto G#2).
      final curIsExact = eventSimilarity(played, timeline[_currentIndex], octaveShiftSemis: 0) >= 1.75;
      final nextIsExact = eventSimilarity(played, timeline[bestPos], octaveShiftSemis: 0) >= 1.55;
      if (delta == 1 && winEm >= 0.75 && !(curIsExact && !nextIsExact && _eventsSinceAdvance < 2)) {
        return commitStep(bestPos);
      }

      // Priority 2: Strong forward Viterbi jump (checked BEFORE local anchor so we can catch
      // up immediately when verified — AND if verification declines, we still fall through to
      // normal +1 progression instead of deadlocking at _currentIndex!).
      final targetIsUnique = _localUniqueness[bestPos] >= 0.50;
      final strongForwardViterbi = delta >= 3 &&
          ((beliefLead >= (targetIsUnique ? 2.00 : 3.20) && streak >= (targetIsUnique ? 3 : 4)) ||
              (effectiveStall >= 6 && beliefLead >= 2.20));

      if (strongForwardViterbi &&
          winEm >= 0.90 &&
          verifyMoveWithAdaptiveHistory(
            targetPos: bestPos,
            delta: delta,
            streak: streak,
            beliefLead: beliefLead,
          )) {
        return commitStep(bestPos, reanchorBelief: true);
      }

      // Priority 2b: Smooth +1 progression fallback (never deadlocked even when a repetitive
      // forward jump was declined above!).
      if (next1Em >= 0.95 && _currentIndex + 1 <= activeMax) {
        final next1Exact =
            eventSimilarity(played, timeline[_currentIndex + 1], octaveShiftSemis: 0) >= 1.55;
        if (!(curIsExact && !next1Exact && _eventsSinceAdvance < 2)) {
          final divergedBackward = bestPos < _currentIndex;
          return commitStep(_currentIndex + 1, reanchorBelief: divergedBackward);
        }
      }

      if (curEm >= 0.95 && !strongForwardViterbi) {
        _matchedEventIndices.add(_currentIndex);
        _stalledEventCount = 0;
        _eventsSinceAdvance++;
        // Only reset belief to kill stale *backward* shadow paths — NEVER wipe forward progress!
        if (bestPos < _currentIndex - 2) {
          _resetBeliefAround(_currentIndex);
        }
        return timeline[_currentIndex];
      }

      // Priority 3: Single skipped/masked note (+2).
      if (delta == 2 && winEm >= 0.90) {
        final fluentSkip = dtMs < 750 &&
            winEm >= 1.35 &&
            (beliefLead >= 0.50 || _stalledEventCount >= 1);
        final confirmedSkip = streak >= 2 && beliefLead >= 0.35;
        if (fluentSkip || confirmedSkip) {
          return commitStep(bestPos);
        }
      }

      // Priority 4: Small local +3 catch-up (e.g. 2 masked fast notes).
      // In repetitive passages (low local uniqueness), demand a clean exact match and stronger
      // lead so an ostinato note never skips 2 beats ahead prematurely.
      if (delta == 3) {
        final repTarget = _localUniqueness[bestPos] < 0.40;
        final minEm3 = repTarget ? 1.50 : 0.95;
        final minLead3 = repTarget ? 1.35 : 0.70;
        final okStreak3 = repTarget ? streak >= 2 : (streak >= 2 || _eventsSinceAdvance >= 4);
        if (winEm >= minEm3 && okStreak3 && beliefLead >= minLead3) {
          return commitStep(bestPos);
        }
      }

      // Priority 5: Larger forward or backward move -> uniqueness-adaptive sequence verification.
      if (!strongForwardViterbi &&
          winEm >= 0.90 &&
          verifyMoveWithAdaptiveHistory(
            targetPos: bestPos,
            delta: delta,
            streak: streak,
            beliefLead: beliefLead,
          )) {
        return commitStep(bestPos, reanchorBelief: true);
      }
    } else if (winEm >= 0.95) {
      _matchedEventIndices.add(_currentIndex);
      _stalledEventCount = 0;
      _eventsSinceAdvance++;
      return timeline[_currentIndex];
    }

    // 3. Stalled recovery fallback: if the player genuinely moved to another spot on screen
    //    and played a clear sequence there, lock onto the uniqueness-verified sequence!
    _stalledEventCount++;
    _eventsSinceAdvance++;
    if (_eventsSinceAdvance >= 5 && _playedLog.length >= 3) {
      final curUniq = _localUniqueness[_currentIndex];
      final useLongHistory = curUniq < 0.42;
      final (seqEnd, seqScore, seqMc, localSeq, compBest) = _alignRecentWindow(
        visMin: visMin,
        visMax: visMax,
        boundMin: boundMin,
        maxEvents: useLongHistory ? 12 : 7,
        maxAgeMs: useLongHistory ? 13000 : 8500,
        minEvents: 3,
        distScale: useLongHistory ? 1.25 : 0.85,
      );
      final delta = seqEnd - _currentIndex;
      final endSim = delta != 0
          ? eventSimilarity(played, timeline[seqEnd], octaveShiftSemis: _activeOctaveShift)
          : -1.15;
      if (delta != 0 && endSim >= 0.90) {
        final tgtUniq = _localUniqueness[seqEnd];
        final compMargin = compBest > _negInf / 2 ? (seqScore - compBest) : 6.0;
        if (delta > 0) {
          final isUniqueJump = tgtUniq >= 0.58 && compMargin >= 1.35;
          final reqMc = isUniqueJump
              ? 2
              : (delta <= 5 ? 3 : (useLongHistory ? 4 : 3));
          final reqMargin = isUniqueJump
              ? 2.00
              : (delta <= 5 ? 2.10 : (useLongHistory ? 3.40 : 2.50));
          final reqComp = useLongHistory ? 1.30 : 0.55;
          // In repetitive regions, never take an un-anchored far fallback jump on a noisy
          // low-precision partial hit (< 1.45) unless Viterbi also agrees on that position.
          final cleanEnough =
              delta < 6 || tgtUniq >= 0.45 || endSim >= 1.45 || (seqEnd - bestPos).abs() <= 3;
          if (cleanEnough &&
              seqMc >= reqMc &&
              _marginOverLocal(seqScore, localSeq) >= reqMargin &&
              compMargin >= reqComp) {
            return commitStep(seqEnd, reanchorBelief: true);
          }
        } else {
          // Backward stalled recovery requires strong unambiguous multi-note agreement.
          final backRepetitive = tgtUniq < 0.42;
          final reqMc = backRepetitive ? 5 : 4;
          final reqMargin = backRepetitive ? 4.40 : 3.20;
          final reqComp = backRepetitive ? 2.00 : 0.90;
          if (seqMc >= reqMc &&
              _marginOverLocal(seqScore, localSeq) >= reqMargin &&
              compMargin >= reqComp) {
            return commitStep(seqEnd, reanchorBelief: true);
          }
        }
      }
      // Prolonged-stall suffix rescue (>= 12 stalled events): if a masked tremolo/rest gap
      // prevents a 12-event window from connecting end-to-end, allow a clean 6-event suffix
      // landing on an exact-match beat (>= 1.60) with strong margin over both cur and earlier
      // competitors to unstick the cursor.
      if (useLongHistory && _eventsSinceAdvance >= 12) {
        final (sufEnd, sufScore, sufMc, sufLocal, sufComp) = _alignRecentWindow(
          visMin: visMin,
          visMax: visMax,
          boundMin: boundMin,
          maxEvents: 6,
          maxAgeMs: 7500,
          minEvents: 3,
          distScale: 0.95,
        );
        final sufDelta = sufEnd - _currentIndex;
        if (sufDelta > 0 &&
            eventSimilarity(played, timeline[sufEnd], octaveShiftSemis: _activeOctaveShift) >=
                1.60) {
          final sufCompMargin = sufComp > _negInf / 2 ? (sufScore - sufComp) : 6.0;
          if (sufMc >= 3 &&
              _marginOverLocal(sufScore, sufLocal) >= 3.00 &&
              sufCompMargin >= 1.35) {
            return commitStep(sufEnd, reanchorBelief: true);
          }
        }
      }
    }

    return null;
  }
}
