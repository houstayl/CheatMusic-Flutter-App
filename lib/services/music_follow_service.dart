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
    return sorted.take(4).map(DetectedPlayedEvent.midiToName).join(' ');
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
    final startedAt = _pendingStart;
    _pendingNewNotes.clear();
    _pendingStart = null;
    return DetectedPlayedEvent(
      midiNotes: held,
      newMidiNotes: struck,
      pitchClasses: pcs,
      label: sorted.take(4).map(DetectedPlayedEvent.midiToName).join(' '),
      timeMs: startedAt?.millisecondsSinceEpoch,
    );
  }
}

/// One discrete played note or chord detected from live microphone or MIDI input,
/// recorded with the timestamp when it was played.
class DetectedPlayedEvent {
  /// Notes that were **newly struck** on this beat (never stale sustained notes from earlier beats!).
  final Set<int> newMidiNotes;

  /// All currently sounding MIDI notes (newly struck + still-sustained notes).
  final Set<int> midiNotes;

  /// Pitch classes (`0..11`) corresponding to [newMidiNotes].
  final Set<int> pitchClasses;

  /// Human-readable label (e.g. `C4` or `C3 E4`).
  final String label;

  /// Optional monotonic timestamp (ms) when this note/chord attack occurred.
  final int? timeMs;

  const DetectedPlayedEvent({
    required this.midiNotes,
    Set<int>? newMidiNotes,
    required this.pitchClasses,
    required this.label,
    this.timeMs,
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

/// Converts raw 22050 Hz PCM audio into a timestamped stream of discrete exact-MIDI played
/// note/chord events using sub-bin parabolic spectral peak picking, local spectral contrast,
/// positive spectral-flux onset detection, and residual harmonic cancellation.
///
/// Key improvements for two-hand piano playing:
/// - **Positive spectral-flux onset detection**: newly struck treble melody notes pop cleanly
///   above loud sustained left-hand bass chords instead of being masked by a global peak cutoff.
/// - **Parabolic sub-bin peak picking + local prominence**: eliminates adjacent-semitone FFT
///   main-lobe bleed and rejects broadband hammer/pedal thumps even while other notes ring.
/// - **Separates `newMidiNotes` from held/sustained notes**: sustained chords and pedal wash
///   never falsely re-trigger future beats.
class MidiNoteDetector {
  static const int sampleRate = 22050;
  static const int fftSize = 4096;
  static const int minMidi = 28; // E1 (41.2 Hz)
  static const int maxMidi = 108; // C8 (4186 Hz)

  static const List<double> _harmWeights = [1.0, 0.62, 0.36, 0.22, 0.13, 0.08];
  static const List<double> _harmCap = [1.0, 0.92, 0.62, 0.42, 0.28, 0.20];

  final Float64List _ring = Float64List(fftSize);
  int _ringWrite = 0;
  int _samplesBuffered = 0;
  int _totalSamplesProcessed = 0;

  final Float64List _window = Float64List(fftSize);
  final Float64List _real = Float64List(fftSize);
  final Float64List _imag = Float64List(fftSize);
  final Float64List _mag = Float64List(fftSize ~/ 2);
  final Float64List _prevMag = Float64List(fftSize ~/ 2);
  final Float64List _posFlux = Float64List(fftSize ~/ 2);
  final Float64List _csum = Float64List(fftSize ~/ 2 + 1);
  final Int32List _bitRev = Int32List(fftSize);
  final Float64List _midiHz = Float64List(128);
  final Float64List _tunedMidiHz = Float64List(128);
  double _tuningSemi = 0.0;
  double _appliedTuningSemi = 0.0;
  int _tuningFrames = 0;

  // Reusable peak buffers (max peaks in half-FFT is strictly < fftSize ~/ 4).
  final Float64List _peakFreq = Float64List(fftSize ~/ 4);
  final Float64List _peakMag = Float64List(fftSize ~/ 4);
  final Float64List _peakFlux = Float64List(fftSize ~/ 4);
  final Float64List _peakProm = Float64List(fftSize ~/ 4);
  final Float64List _resFlux = Float64List(fftSize ~/ 4);

  // Per-note onset cooldown, running energy, active hold, and readable cursor display hold.
  final Float64List _prevNoteEnergy = Float64List(128);
  final Map<int, int> _lastOnsetFrame = {};
  final Map<int, int> _activeNotes = {}; // midi -> consecutive missing frames
  List<int> _displayHoldNotes = const [];
  int _displayHoldFramesLeft = 0;
  int _frameIndex = 0;

  /// Latest human-readable label of currently heard note(s), e.g. `C4` or `G3 B4 D5`.
  String currentActiveLabel = '';
  List<int> _currentActiveMidis = const [];
  double lastFrameRms = 0.0;
  double lastFrameMaxMag = 0.0;

  /// Sorted MIDI numbers currently sounding / recently detected for UI display.
  List<int> get currentActiveMidis => List.unmodifiable(_currentActiveMidis);

  /// Live-adapted piano tuning offset relative to A4 = 440 Hz, in cents (`[-35 .. +35]`).
  double get estimatedTuningCents => _tuningSemi * 100.0;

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
    for (var m = 0; m < 128; m++) {
      final hz = midiToHz(m);
      _midiHz[m] = hz;
      _tunedMidiHz[m] = hz;
    }
  }

  void reset() {
    _ring.fillRange(0, fftSize, 0.0);
    _prevMag.fillRange(0, _prevMag.length, 0.0);
    _prevNoteEnergy.fillRange(0, _prevNoteEnergy.length, 0.0);
    _ringWrite = 0;
    _samplesBuffered = 0;
    _totalSamplesProcessed = 0;
    _lastOnsetFrame.clear();
    _activeNotes.clear();
    _displayHoldNotes = const [];
    _displayHoldFramesLeft = 0;
    _frameIndex = 0;
    _tuningSemi = 0.0;
    _appliedTuningSemi = 0.0;
    _tuningFrames = 0;
    for (var m = 0; m < 128; m++) {
      _tunedMidiHz[m] = _midiHz[m];
    }
    currentActiveLabel = '';
    _currentActiveMidis = const [];
    lastFrameRms = 0.0;
    lastFrameMaxMag = 0.0;
  }

  static double midiToHz(int midi) => 440.0 * math.pow(2.0, (midi - 69) / 12.0);

  void _refreshActiveLabel({Set<int>? newlyStruck}) {
    if (newlyStruck != null && newlyStruck.isNotEmpty) {
      final sortedNew = newlyStruck.toList()..sort();
      _displayHoldNotes = sortedNew;
      _displayHoldFramesLeft = 8; // ~370 ms hold so staccato attacks remain legible on cursor
    } else if (_displayHoldFramesLeft > 0) {
      _displayHoldFramesLeft--;
      if (_displayHoldFramesLeft == 0) {
        _displayHoldNotes = const [];
      }
    }

    if (_activeNotes.isNotEmpty) {
      final sorted = _activeNotes.keys.toList()..sort();
      _currentActiveMidis = sorted;
      currentActiveLabel = sorted.take(4).map(DetectedPlayedEvent.midiToName).join(' ');
    } else if (_displayHoldNotes.isNotEmpty) {
      _currentActiveMidis = _displayHoldNotes;
      currentActiveLabel = _displayHoldNotes.take(4).map(DetectedPlayedEvent.midiToName).join(' ');
    } else {
      _currentActiveMidis = const [];
      currentActiveLabel = '';
    }
  }

  /// Binary search sorted peak frequencies `[_peakFreq[0..peakCount-1]]` for the strongest
  /// peak value in [arr] within `targetHz * (1 ± tolFrac)`.
  (int index, double value) _matchPeak(
    Float64List arr,
    int peakCount,
    double targetHz,
    double tolFrac,
  ) {
    if (peakCount == 0 || targetHz >= sampleRate * 0.48) return (-1, 0.0);
    final loF = targetHz * (1.0 - tolFrac);
    final hiF = targetHz * (1.0 + tolFrac);

    var lo = 0;
    var hi = peakCount;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_peakFreq[mid] < loF) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    var bestIdx = -1;
    var bestVal = 0.0;
    for (var i = lo; i < peakCount && _peakFreq[i] <= hiF; i++) {
      final v = arr[i];
      if (v > bestVal) {
        bestVal = v;
        bestIdx = i;
      }
    }
    return (bestIdx, bestVal);
  }

  /// Feed normalized `[-1..1]` samples (typically 1024 samples = ~46 ms hop).
  /// Returns a timestamped [DetectedPlayedEvent] ONLY when genuinely new note(s) are struck.
  DetectedPlayedEvent? pushSamples(List<double> samples) {
    for (var i = 0; i < samples.length; i++) {
      _ring[_ringWrite] = samples[i];
      _ringWrite = (_ringWrite + 1) & (fftSize - 1);
    }
    _totalSamplesProcessed += samples.length;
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

    final half = fftSize ~/ 2;

    // Silence gate: release held notes cleanly after quiet frames.
    if (rms < 0.006) {
      lastFrameMaxMag = 0.0;
      for (var k = 0; k < half; k++) {
        _prevMag[k] *= 0.55;
      }
      for (var m = minMidi; m <= maxMidi; m++) {
        _prevNoteEnergy[m] *= 0.55;
      }
      for (final m in _activeNotes.keys.toList()) {
        final miss = (_activeNotes[m] ?? 0) + 1;
        if (miss >= 2) {
          _activeNotes.remove(m);
        } else {
          _activeNotes[m] = miss;
        }
      }
      _refreshActiveLabel();
      return null;
    }

    _fftInPlace(_real, _imag);

    double maxMag = 0.0;
    double totalPower = 0.0;
    _mag[0] = 0.0;
    _csum[0] = 0.0;
    _csum[1] = 0.0;
    for (var k = 1; k < half; k++) {
      final m = math.sqrt(_real[k] * _real[k] + _imag[k] * _imag[k]);
      _mag[k] = m;
      totalPower += m * m;
      if (m > maxMag) maxMag = m;
      _csum[k + 1] = _csum[k] + m;
      final fl = m - _prevMag[k] * 1.12;
      _posFlux[k] = fl > 0.0 ? fl : 0.0;
    }
    lastFrameMaxMag = maxMag;

    if (maxMag < 1e-4) return null;

    // Scale-invariant spectral tonality (crest factor) + tonal peak-power concentration:
    // reject broadband thumps, room noise, speech, and applause (tonality ~175..270,
    // peakPowerRatio ~0.22..0.33) while passing real piano attacks (tonality ~450..1400,
    // peakPowerRatio ~0.70..0.99).
    final tonality = maxMag / math.max(1e-6, rms);
    double peakPowerRatio = 0.0;
    if (totalPower > 1e-12) {
      final peakThresh = 12.0 * (totalPower / (half - 1));
      double peakPower = 0.0;
      for (var k = 1; k < half; k++) {
        final p = _mag[k] * _mag[k];
        if (p > peakThresh) peakPower += p;
      }
      peakPowerRatio = peakPower / totalPower;
    }
    if (tonality < 250.0 || peakPowerRatio < 0.42) {
      for (var k = 1; k < half; k++) {
        _prevMag[k] = 0.5 * _prevMag[k] + 0.5 * _mag[k];
      }
      _refreshActiveLabel();
      return null;
    }

    // Extract true local tonal spectral peaks with sub-bin parabolic frequency interpolation
    // and frequency-adaptive local prominence (rejects broadband attack thumps even while notes ring!).
    final binHz = sampleRate / fftSize;
    final minPeakMag = math.max(0.35, maxMag * 0.012);
    var peakCount = 0;
    double maxFlux = 0.0;

    for (var k = 4; k < half - 4; k++) {
      final mk = _mag[k];
      if (mk < minPeakMag) continue;
      if (mk > _mag[k - 1] && mk >= _mag[k + 1]) {
        final outer = k < 46 ? 6 : 10;
        final l0 = math.max(1, k - outer);
        final l1 = math.max(1, k - 2);
        final r0 = math.min(half, k + 3);
        final r1 = math.min(half, k + outer + 1);
        final cnt = (l1 - l0) + (r1 - r0);
        final bg = ((_csum[l1] - _csum[l0]) + (_csum[r1] - _csum[r0])) / math.max(1, cnt);
        final prom = mk / math.max(1e-6, bg);
        final minProm = k < 46 ? 1.75 : 2.25;
        if (prom < minProm) continue;

        final a = math.log(_mag[k - 1] + 1e-9);
        final b = math.log(mk + 1e-9);
        final c = math.log(_mag[k + 1] + 1e-9);
        final denom = a - 2.0 * b + c;
        final delta = denom.abs() > 1e-9 ? (0.5 * (a - c) / denom).clamp(-0.5, 0.5) : 0.0;
        final freq = (k + delta) * binHz;
        final fl = math.max(_posFlux[k - 1], math.max(_posFlux[k], _posFlux[k + 1]));

        _peakFreq[peakCount] = freq;
        _peakMag[peakCount] = mk;
        _peakFlux[peakCount] = fl;
        _peakProm[peakCount] = prom;
        _resFlux[peakCount] = fl;
        if (fl > maxFlux) maxFlux = fl;
        peakCount++;
        if (peakCount >= _peakFreq.length) break;
      }
    }

    if (peakCount == 0) {
      for (var k = 1; k < half; k++) {
        _prevMag[k] = 0.55 * _prevMag[k] + 0.45 * _mag[k];
      }
      _refreshActiveLabel();
      return null;
    }

    // Online piano tuning adaptation (±35 cents): gently centers harmonic windows on
    // slightly flat/sharp uprights or A=442–444 Hz concert pianos using strong mid-range peaks.
    double devNum = 0.0;
    double devDen = 0.0;
    final minTuneMag = maxMag * 0.18;
    for (var i = 0; i < peakCount; i++) {
      final freq = _peakFreq[i];
      if (freq < 220.0 || freq > 1800.0) continue;
      if (_peakMag[i] < minTuneMag || _peakProm[i] < 5.0) continue;
      final midiF = 69.0 + 12.0 * (math.log(freq / 440.0) / math.ln2);
      final nearest = (midiF - _tuningSemi).round();
      final dev = midiF - nearest;
      if (dev.abs() <= 0.40) {
        final w = _peakMag[i];
        devNum += dev * w;
        devDen += w;
      }
    }
    if (devDen > 0.0) {
      final frameDev = (devNum / devDen).clamp(-0.35, 0.35);
      _tuningFrames++;
      final alpha = _tuningFrames <= 15 ? 0.20 : 0.03;
      _tuningSemi = (_tuningSemi * (1.0 - alpha) + frameDev * alpha).clamp(-0.35, 0.35);
      if ((_tuningSemi - _appliedTuningSemi).abs() >= 0.01) {
        _appliedTuningSemi = _tuningSemi;
        final ratio = math.pow(2.0, _tuningSemi / 12.0).toDouble();
        for (var m = 0; m < 128; m++) {
          _tunedMidiHz[m] = _midiHz[m] * ratio;
        }
      }
    }

    // 1. Detect NEW ONSETS via iterative harmonic-cancelling on residual positive spectral flux.
    final newlyStruck = <int>{};
    final hIdxs = Int32List(6);
    final hAmps = Float64List(6);
    final bestHIdxs = Int32List(6);
    final bestHAmps = Float64List(6);

    if (maxFlux > math.max(1.8, maxMag * 0.055)) {
      for (var poly = 0; poly < 4; poly++) {
        int bestMidi = -1;
        double bestScore = 0.0;

        for (var m = minMidi; m <= maxMidi; m++) {
          if (newlyStruck.contains(m)) continue;
          final f0 = _tunedMidiHz[m];
          for (var h = 0; h < 6; h++) {
            final tol = h < 2 ? 0.025 : 0.029;
            final match = _matchPeak(_resFlux, peakCount, f0 * (h + 1), tol);
            hIdxs[h] = match.$1;
            hAmps[h] = match.$2;
          }

          final p1 = hAmps[0];
          final p2 = hAmps[1];
          final p3 = hAmps[2];

          if (m < 45) {
            // Deep bass (< A2): phone mic attenuates fundamental; accept f0 or strong h2+h3.
            if (p1 < maxFlux * 0.06 && (p2 < maxFlux * 0.18 || p3 < maxFlux * 0.12)) {
              continue;
            }
          } else if (m < 72) {
            // Mid register (A2..B4): require clear fundamental flux + harmonic or strong prominence.
            if (p1 <= 0.0) continue;
            if (p1 < math.max(1.4, maxFlux * 0.16) &&
                (p1 + 0.6 * p2) < math.max(2.8, maxFlux * 0.28)) {
              continue;
            }
            if (p2 <= 0.0 && p3 <= 0.0 && p1 < math.max(3.5, maxFlux * 0.30)) continue;
            if (hIdxs[0] >= 0 && p2 <= 0.0 && _peakProm[hIdxs[0]] < 3.5) continue;
          } else {
            // High treble (C5..D7): naturally lower bin amplitude; allow strong h1 or h1+h2.
            if (p1 <= 0.0) continue;
            if (p1 < math.max(1.0, maxFlux * 0.08) &&
                (p1 + 0.7 * p2) < math.max(2.2, maxFlux * 0.18)) {
              continue;
            }
            if (hIdxs[0] >= 0 && p2 <= 0.0 && _peakProm[hIdxs[0]] < 3.2) continue;
          }

          // Guard against sub-harmonic octave-below hallucination (tiny f0 + missing odd harmonics).
          if (m + 12 <= maxMidi && p1 < p2 * 0.20 && p3 < p2 * 0.18) continue;

          double rawScore = 0.0;
          for (var h = 0; h < 6; h++) {
            rawScore += _harmWeights[h] * hAmps[h];
          }
          final prevE = _prevNoteEnergy[m];
          if (prevE > 1.5 && rawScore < prevE * 0.40) continue;

          final regBoost = m >= 72 ? 1.25 : 1.0;
          final score = regBoost * rawScore;
          if (score > bestScore) {
            bestScore = score;
            bestMidi = m;
            for (var h = 0; h < 6; h++) {
              bestHIdxs[h] = hIdxs[h];
              bestHAmps[h] = hAmps[h];
            }
          }
        }

        final minAccept = math.max(
          2.6,
          math.max(maxFlux * (poly == 0 ? 0.24 : 0.26), maxMag * 0.065),
        );
        if (bestMidi < 0 || bestScore < minAccept) break;

        // Guard against firing on the 2nd harmonic 1 frame before a newly attacking bass note's
        // fundamental finishes rising into the Hann window.
        if (bestMidi >= 40) {
          final lowMidi = bestMidi - 12;
          if (lowMidi >= minMidi && !newlyStruck.contains(lowMidi)) {
            final fLow = _tunedMidiHz[lowMidi];
            final kLow = (fLow / binHz).round();
            if (kLow >= 2 && kLow < half - 2) {
              final lowFl = math.max(
                _posFlux[kLow - 1],
                math.max(_posFlux[kLow], _posFlux[kLow + 1]),
              );
              final low3 = _matchPeak(_resFlux, peakCount, fLow * 3.0, 0.028).$2;
              if (lowFl > bestHAmps[0] * 0.55 &&
                  (lowFl > maxFlux * 0.25 || low3 > bestHAmps[0] * 0.15)) {
                bestMidi = lowMidi;
                for (var h = 0; h < 6; h++) {
                  final match = _matchPeak(_resFlux, peakCount, fLow * (h + 1), 0.028);
                  bestHIdxs[h] = match.$1;
                  bestHAmps[h] = match.$2;
                }
              }
            }
          }
        }

        final lastF = _lastOnsetFrame[bestMidi] ?? -100;
        if (_frameIndex - lastF >= 3) {
          newlyStruck.add(bestMidi);
          _lastOnsetFrame[bestMidi] = _frameIndex;
        }

        // Subtract only the harmonic envelope explained by bestMidi so simultaneous independent
        // treble notes sitting near an upper harmonic are never erased.
        final refAmp = math.max(bestHAmps[0], bestHAmps[1] * 0.85);
        for (var h = 0; h < 6; h++) {
          final pi = bestHIdxs[h];
          if (pi < 0) continue;
          if (h == 0) {
            _resFlux[pi] = 0.0;
          } else {
            final sub = math.min(_resFlux[pi], refAmp * _harmCap[h]);
            _resFlux[pi] = math.max(0.0, _resFlux[pi] - sub);
          }
        }
      }
    }

    // 2. Update envelope-following background magnitude & per-note energy.
    for (var k = 1; k < half; k++) {
      final decayed = _prevMag[k] * 0.75;
      _prevMag[k] = _mag[k] > decayed ? _mag[k] : decayed;
    }
    for (var m = minMidi; m <= maxMidi; m++) {
      final f0 = _tunedMidiHz[m];
      final a1 = _matchPeak(_peakMag, peakCount, f0, 0.025).$2;
      final a2 = _matchPeak(_peakMag, peakCount, f0 * 2.0, 0.025).$2;
      final eNow = a1 + 0.55 * a2;
      _prevNoteEnergy[m] = _prevNoteEnergy[m] * 0.55 + eNow * 0.45;
    }

    // 3. Update active sounding notes with gentle release hysteresis (~140 ms).
    for (final m in newlyStruck) {
      _activeNotes[m] = 0;
    }
    final activeReleaseFloor = math.max(1.0, maxMag * 0.045);
    for (final m in _activeNotes.keys.toList()) {
      if (newlyStruck.contains(m)) continue;
      final f0 = _tunedMidiHz[m];
      final a1 = _matchPeak(_peakMag, peakCount, f0, 0.025).$2;
      final a2 = _matchPeak(_peakMag, peakCount, f0 * 2.0, 0.025).$2;
      if (a1 + 0.5 * a2 < activeReleaseFloor) {
        final miss = (_activeNotes[m] ?? 0) + 1;
        if (miss >= 3) {
          _activeNotes.remove(m);
        } else {
          _activeNotes[m] = miss;
        }
      } else {
        _activeNotes[m] = 0;
      }
    }

    _refreshActiveLabel(newlyStruck: newlyStruck);

    if (newlyStruck.isEmpty) return null;

    final allMidis = Set<int>.from(_activeNotes.keys)..addAll(newlyStruck);
    final pcs = newlyStruck.map((m) => ((m % 12) + 12) % 12).toSet();
    final sortedLabel = newlyStruck.toList()..sort();
    final timeMs = (_totalSamplesProcessed * 1000) ~/ sampleRate;
    return DetectedPlayedEvent(
      midiNotes: allMidis,
      newMidiNotes: newlyStruck,
      pitchClasses: pcs,
      label: sortedLabel.take(4).map(DetectedPlayedEvent.midiToName).join(' '),
      timeMs: timeMs,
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
  static const int maxHistory = 20;
  static const double _negInf = -1e9;
  static const int _subC2MidiThreshold = 36; // C2 (65.4 Hz)

  final List<ScoreBeatEvent> timeline;
  final List<_TimestampedPlayedEntry> _playedLog = [];
  final List<int> _recentIoisMs = [];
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
  int? _lastTimeMs;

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

  /// Reset back to the start of the active loop section (for auto-looping reps).
  ScoreBeatEvent? resetToLoopStart({bool incrementLoop = true}) {
    if (timeline.isEmpty || !hasLoopBounds) return null;
    if (incrementLoop) _loopCount++;
    _currentIndex = _loopStartIndex!;
    _sessionStartIndex = _currentIndex;
    _playedLog.clear();
    _recentIoisMs.clear();
    _matchedEventIndices.clear();
    _skippedEventIndices.clear();
    _lastTimeMs = null;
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
    _playedLog.clear();
    _recentIoisMs.clear();
    _matchedEventIndices.clear();
    _skippedEventIndices.clear();
    _lastTimeMs = null;
    _stalledEventCount = 0;
    _didWrapOnLastStep = false;
    _didRelocalizeOnLastStep = false;
    _resetBeliefAround(_currentIndex);
  }

  /// Balanced similarity between newly struck MIDI note(s) in [played] and [score]
  /// in `[-1.15 .. +2.20]`, prioritizing exact MIDI pitch while tolerating partial
  /// two-hand chords, occasional simultaneous noise peaks, and ±1 octave harmonics.
  static double eventSimilarity(DetectedPlayedEvent played, ScoreBeatEvent score) {
    final playedNew = played.newMidiNotes.isNotEmpty ? played.newMidiNotes : played.midiNotes;

    if (score.midiNotes.isNotEmpty && playedNew.isNotEmpty) {
      double newExactEquiv = 0.0;
      int newOctaveOffMatches = 0;
      for (final pMidi in playedNew) {
        if (score.midiNotes.contains(pMidi)) {
          newExactEquiv += 1.0;
        } else if (pMidi - 12 < _subC2MidiThreshold &&
            score.midiNotes.contains(pMidi - 12)) {
          // Deep bass notes below C2 radiate strongly at their 2nd harmonic on acoustic
          // pianos and phone microphones; treat +12 as a primary bass match.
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
        return 0.65 + 0.75 * precision + 0.80 * recall;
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

  /// Semi-global sequence alignment of the recent timestamped played-MIDI log against
  /// candidate ending score positions in `[visMin .. visMax]` (the score the user is looking at).
  ///
  /// Returns `(bestEndIndex, bestRawScore, distinctMatchedBeats, bestLocalScore)`.
  (int bestEnd, double bestRaw, int distinctMatches, double localBest) _alignRecentWindow({
    required int visMin,
    required int visMax,
    required int boundMin,
    int maxEvents = 7,
  }) {
    if (_playedLog.isEmpty) {
      return (_currentIndex, _negInf, 0, _negInf);
    }

    final nowMs = _playedLog.last.timeMs;
    final rev = <_TimestampedPlayedEntry>[];
    for (var i = _playedLog.length - 1; i >= 0; i--) {
      final entry = _playedLog[i];
      if (rev.isNotEmpty && (rev.last.timeMs - entry.timeMs) > 3500 && rev.length >= 4) {
        break;
      }
      if ((nowMs - entry.timeMs) > 8000 && rev.length >= 4) {
        break;
      }
      rev.add(entry);
      if (rev.length >= maxEvents) break;
    }
    final seqLen = rev.length;
    if (seqLen < 3) {
      return (_currentIndex, _negInf, 0, _negInf);
    }
    final seq = rev.reversed.toList(growable: false);

    final bandLo = math.max(boundMin, visMin - seqLen);
    final bandHi = visMax;
    final width = bandHi - bandLo + 1;
    if (width <= 0) {
      return (_currentIndex, _negInf, 0, _negInf);
    }

    var prevDp = Float64List(width)..fillRange(0, width, _negInf);
    var prevMc = Int32List(width);

    final firstEv = seq[0].event;
    for (var idx = 0; idx < width; idx++) {
      final em = eventSimilarity(firstEv, timeline[bandLo + idx]);
      prevDp[idx] = em;
      prevMc[idx] = em >= 0.90 ? 1 : 0;
    }

    for (var t = 1; t < seqLen; t++) {
      final curDp = Float64List(width)..fillRange(0, width, _negInf);
      final curMc = Int32List(width);
      final ev = seq[t].event;
      final dt = seq[t].timeMs - seq[t - 1].timeMs;

      for (var idx = 0; idx < width; idx++) {
        final em = eventSimilarity(ev, timeline[bandLo + idx]);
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
      // Smooth locality prior: strongly prefers near positions so identical repeated bars
      // never steal the cursor, while capping far distance so genuine jumps still lock on.
      final double distPen;
      if (d == 0) {
        distPen = 0.0;
      } else if (d > 0) {
        distPen = math.min(3.2, 0.25 * d) + (d >= 4 ? 1.2 : 0.0) + (d >= 8 ? 0.8 : 0.0);
      } else {
        distPen = 2.0 + math.min(3.6, 0.35 * d.abs());
      }
      final adj = raw - distPen;
      if (adj > bestAdj) {
        bestAdj = adj;
        bestRaw = raw;
        bestEnd = j;
        bestMc = mc;
      }
    }

    return (bestEnd, bestRaw, bestMc, localBest);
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

    final nowMs = (nowOverride ?? DateTime.now()).millisecondsSinceEpoch;
    final dtMs = _lastTimeMs == null ? 1000 : math.max(0, nowMs - _lastTimeMs!);
    final boundMin = _loopStartIndex ?? 0;
    final boundMax = _loopEndIndex ?? (n - 1);

    // Smart rolled-chord merge: merge fast complementary attacks (< 130 ms) into the latest
    // played-MIDI log entry when the current multi-note chord explains them and cur+1 does not.
    final nextIdx = math.min(boundMax, _currentIndex + 1);
    final curEmPre = eventSimilarity(played, timeline[_currentIndex]);
    final next1EmPre =
        nextIdx != _currentIndex ? eventSimilarity(played, timeline[nextIdx]) : -1.15;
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
        _stalledEventCount = 0;
        _didWrapOnLastStep = true;
        _resetBeliefAround(boundMin);
        return timeline[_currentIndex];
      }
    }

    // Lock onto the initial beat first if not yet matched.
    if (!_matchedEventIndices.contains(_currentIndex) && curEmPre >= 0.90) {
      _matchedEventIndices.add(_currentIndex);
      _stalledEventCount = 0;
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
      final em = eventSimilarity(played, timeline[j]);
      final isCleanMatch = em >= 0.85;
      final dist = (j - globalBestIdx).abs();

      double bestPrev = _negInf;
      int bestOrigin = -1; // -1 = far jump, 0 = stay, 1/2/3 = fwd step, -2 = back step

      final allowFarJump = !limitRecoveryToVisible ||
          (visibleBounds != null && j >= visMin && j <= visMax);
      if (allowFarJump && dist > 0) {
        bestPrev = globalBest - (8.8 + math.min(10.0, dist * 0.12));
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

    final winEm = eventSimilarity(played, timeline[bestPos]);
    final curEm = curEmPre;
    final next1Em = next1EmPre;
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

    // 2. Smooth local progression & timestamped-sequence jump verification.
    if (bestPos != _currentIndex) {
      final delta = bestPos - _currentIndex;
      final beliefLead = _belief[bestPos] - _belief[_currentIndex];
      final streak = _matchStreak[bestPos];

      // Priority 1: Normal +1 beat progression.
      if (delta == 1 && winEm >= 0.75) {
        return commitStep(bestPos);
      }

      // Priority 2: Local anchor protection (re-anchors diverged shadow paths so a stale
      // competing path can never snap the cursor backward or forward later!).
      if (next1Em >= 0.95 && _currentIndex + 1 <= activeMax) {
        final diverged = (bestPos - (_currentIndex + 1)).abs() >= 2;
        return commitStep(_currentIndex + 1, reanchorBelief: diverged);
      }
      if (curEm >= 0.95) {
        _matchedEventIndices.add(_currentIndex);
        _stalledEventCount = 0;
        if ((bestPos - _currentIndex).abs() >= 3) {
          _resetBeliefAround(_currentIndex);
        }
        return timeline[_currentIndex];
      }

      // Priority 3: Single skipped/masked note (+2).
      if (delta == 2 && winEm >= 0.90) {
        final fluentSkip = dtMs < 750 &&
            winEm >= 1.25 &&
            (beliefLead >= 0.40 || _stalledEventCount >= 1);
        final confirmedSkip = streak >= 2 && beliefLead >= 0.25;
        if (fluentSkip || confirmedSkip) {
          return commitStep(bestPos);
        }
      }

      // Priority 4: Small local +3 catch-up (e.g. 2 masked fast notes).
      if (delta == 3 && winEm >= 0.95 && streak >= 2 && beliefLead >= 0.60) {
        return commitStep(bestPos);
      }

      // Priority 5: Larger forward or backward move -> verify against the recent timestamped
      // played-MIDI list aligned over the visible/local score window!
      if (winEm >= 0.90) {
        final (seqEnd, seqScore, seqMc, localSeq) = _alignRecentWindow(
          visMin: visMin,
          visMax: visMax,
          boundMin: boundMin,
          maxEvents: 7,
        );
        final seqAgrees = (seqEnd - bestPos).abs() <= 1 && seqMc >= (delta > 0 ? 3 : 4);
        final seqMargin = seqScore - localSeq;

        if (delta > 0) {
          final reqStreak = delta <= 6 ? 3 : 4;
          if ((streak >= reqStreak &&
                  beliefLead >= 1.20 &&
                  seqAgrees &&
                  seqMargin >= 2.20) ||
              (_stalledEventCount >= 4 &&
                  seqAgrees &&
                  seqMc >= 4 &&
                  seqMargin >= 3.20)) {
            return commitStep(bestPos, reanchorBelief: true);
          }
        } else {
          // Backward moves require unambiguous 4-note sequential confirmation.
          if (streak >= 4 &&
              beliefLead >= 3.00 &&
              seqAgrees &&
              seqMc >= 4 &&
              seqMargin >= 3.50) {
            return commitStep(bestPos, reanchorBelief: true);
          }
        }
      }
    } else if (winEm >= 0.95) {
      _matchedEventIndices.add(_currentIndex);
      _stalledEventCount = 0;
      return timeline[_currentIndex];
    }

    // 3. Stalled recovery fallback: if the player genuinely jumped to another spot on screen
    //    and played a clear multi-note sequence there, lock onto the aligned timestamped sequence.
    _stalledEventCount++;
    if (_stalledEventCount >= 5 && _playedLog.length >= 4) {
      final (seqEnd, seqScore, seqMc, localSeq) = _alignRecentWindow(
        visMin: visMin,
        visMax: visMax,
        boundMin: boundMin,
        maxEvents: 8,
      );
      final delta = seqEnd - _currentIndex;
      if (delta != 0 && eventSimilarity(played, timeline[seqEnd]) >= 0.95) {
        final reqMc = (delta >= 1 && delta <= 5) ? 3 : 4;
        final reqMargin = (delta >= 1 && delta <= 5) ? 2.00 : 3.50;
        if (seqMc >= reqMc && (seqScore - localSeq) >= reqMargin) {
          return commitStep(seqEnd, reanchorBelief: true);
        }
      }
    }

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
