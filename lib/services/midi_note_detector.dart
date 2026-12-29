import 'dart:math' as math;
import 'dart:typed_data';

import 'mic_follow_diagnostics.dart';
import 'real_fft.dart';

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

  final RealFft4096 _fft = RealFft4096();
  final Float64List _frameBuf = Float64List(fftSize);
  final Float64List _real = Float64List(fftSize ~/ 2 + 1);
  final Float64List _imag = Float64List(fftSize ~/ 2 + 1);
  final Float64List _mag = Float64List(fftSize ~/ 2);
  final Float64List _prevMag = Float64List(fftSize ~/ 2);
  final Float64List _posFlux = Float64List(fftSize ~/ 2);
  final Float64List _csum = Float64List(fftSize ~/ 2 + 1);
  final Float64List _midiHz = Float64List(128);
  final Float64List _tunedMidiHz = Float64List(128);
  final Int32List _hIdxs = Int32List(6);
  final Float64List _hAmps = Float64List(6);
  final Int32List _bestHIdxs = Int32List(6);
  final Float64List _bestHAmps = Float64List(6);
  final Int32List _noteHarmPeakIdx = Int32List((maxMidi - minMidi + 1) * 6);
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
  double lastFrameTonality = 0.0;
  double lastFramePeakPowerRatio = 0.0;

  // Aggregate signal-quality telemetry for diagnostic session reports.
  int _activeFrameCount = 0;
  int _silentFrameCount = 0;
  int _broadbandRejectedFrameCount = 0;
  int _clippingFrameCount = 0;
  double _sumActiveRms = 0.0;
  double _peakRms = 0.0;

  /// Sorted MIDI numbers currently sounding / recently detected for UI display.
  List<int> get currentActiveMidis => List.unmodifiable(_currentActiveMidis);

  /// Live-adapted piano tuning offset relative to A4 = 440 Hz, in cents (`[-35 .. +35]`).
  double get estimatedTuningCents => _tuningSemi * 100.0;

  /// Snapshot of microphone signal quality & tuning estimates collected since the last [reset].
  MicAudioHealthSummary buildAudioHealthSummary() => MicAudioHealthSummary(
        totalFrames: _frameIndex,
        activeFrames: _activeFrameCount,
        silentFrames: _silentFrameCount,
        broadbandRejectedFrames: _broadbandRejectedFrameCount,
        clippingFrames: _clippingFrameCount,
        avgActiveRms: _activeFrameCount > 0 ? _sumActiveRms / _activeFrameCount : 0.0,
        peakRms: _peakRms,
        estimatedTuningCents: estimatedTuningCents,
      );

  MidiNoteDetector() {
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
    lastFrameTonality = 0.0;
    lastFramePeakPowerRatio = 0.0;
    _activeFrameCount = 0;
    _silentFrameCount = 0;
    _broadbandRejectedFrameCount = 0;
    _clippingFrameCount = 0;
    _sumActiveRms = 0.0;
    _peakRms = 0.0;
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

  void _decayActiveNotesOnNonTonalFrame({int releaseAfterMisses = 3}) {
    for (var m = minMidi; m <= maxMidi; m++) {
      _prevNoteEnergy[m] *= 0.65;
    }
    for (final m in _activeNotes.keys.toList()) {
      final miss = (_activeNotes[m] ?? 0) + 1;
      if (miss >= releaseAfterMisses) {
        _activeNotes.remove(m);
      } else {
        _activeNotes[m] = miss;
      }
    }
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

    // Remove DC offset before RMS & Hann windowing so mic DC bias never
    // inflates RMS or bin k=1..3 low-frequency rumble.
    double sumMean = 0.0;
    bool clipped = false;
    for (var i = 0; i < fftSize; i++) {
      final s = _ring[(_ringWrite + i) & (fftSize - 1)];
      if (!clipped && s.abs() >= 0.985) clipped = true;
      sumMean += s;
    }
    final dcMean = sumMean / fftSize;

    final hann = RealFft4096.hannWindow;
    double sumSq = 0.0;
    for (var i = 0; i < fftSize; i++) {
      final s = _ring[(_ringWrite + i) & (fftSize - 1)] - dcMean;
      sumSq += s * s;
      _frameBuf[i] = s * hann[i];
    }
    final rms = math.sqrt(sumSq / fftSize);
    lastFrameRms = rms;
    if (rms > _peakRms) _peakRms = rms;
    if (clipped) _clippingFrameCount++;

    final half = fftSize ~/ 2;

    // Silence gate: release held notes cleanly after quiet frames.
    if (rms < 0.006) {
      _silentFrameCount++;
      lastFrameMaxMag = 0.0;
      lastFrameTonality = 0.0;
      lastFramePeakPowerRatio = 0.0;
      for (var k = 0; k < half; k++) {
        _prevMag[k] *= 0.55;
      }
      _decayActiveNotesOnNonTonalFrame(releaseAfterMisses: 2);
      _refreshActiveLabel();
      return null;
    }

    _activeFrameCount++;
    _sumActiveRms += rms;

    _fft.transform(_frameBuf, _real, _imag);

    // Start tonal power/maxMag at bin k = 4 (~21.5 Hz) to ignore DC & sub-20 Hz rumble.
    const int minAudioBin = 4;
    double maxMag = 0.0;
    double totalPower = 0.0;
    for (var k = 0; k < minAudioBin; k++) {
      _mag[k] = 0.0;
      _posFlux[k] = 0.0;
      _csum[k] = 0.0;
    }
    _csum[minAudioBin] = 0.0;
    for (var k = minAudioBin; k < half; k++) {
      final m = math.sqrt(_real[k] * _real[k] + _imag[k] * _imag[k]);
      _mag[k] = m;
      totalPower += m * m;
      if (m > maxMag) maxMag = m;
      _csum[k + 1] = _csum[k] + m;
      final fl = m - _prevMag[k] * 1.12;
      _posFlux[k] = fl > 0.0 ? fl : 0.0;
    }
    lastFrameMaxMag = maxMag;

    if (maxMag < 1e-4) {
      _decayActiveNotesOnNonTonalFrame(releaseAfterMisses: 2);
      _refreshActiveLabel();
      return null;
    }

    // Scale-invariant spectral tonality (crest factor) + tonal peak-power concentration:
    // reject broadband thumps, room noise, speech, and applause (tonality ~175..270,
    // peakPowerRatio ~0.22..0.33) while passing real piano attacks (tonality ~450..1400,
    // peakPowerRatio ~0.70..0.99).
    final tonality = maxMag / math.max(1e-6, rms);
    double peakPowerRatio = 0.0;
    if (totalPower > 1e-12) {
      final peakThresh = 12.0 * (totalPower / (half - minAudioBin));
      double peakPower = 0.0;
      for (var k = minAudioBin; k < half; k++) {
        final p = _mag[k] * _mag[k];
        if (p > peakThresh) peakPower += p;
      }
      peakPowerRatio = peakPower / totalPower;
    }
    lastFrameTonality = tonality;
    lastFramePeakPowerRatio = peakPowerRatio;
    if (tonality < 250.0 || peakPowerRatio < 0.42) {
      _broadbandRejectedFrameCount++;
      for (var k = minAudioBin; k < half; k++) {
        _prevMag[k] = 0.5 * _prevMag[k] + 0.5 * _mag[k];
      }
      _decayActiveNotesOnNonTonalFrame(releaseAfterMisses: 3);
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
      for (var k = minAudioBin; k < half; k++) {
        _prevMag[k] = 0.55 * _prevMag[k] + 0.45 * _mag[k];
      }
      _decayActiveNotesOnNonTonalFrame(releaseAfterMisses: 3);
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
    final hIdxs = _hIdxs;
    final hAmps = _hAmps;
    final bestHIdxs = _bestHIdxs;
    final bestHAmps = _bestHAmps;

    if (maxFlux > math.max(1.8, maxMag * 0.055)) {
      // Cache (midi, harmonic) -> peak index once per frame to avoid repeating
      // binary searches across all 4 polyphony passes.
      for (var m = minMidi; m <= maxMidi; m++) {
        final f0 = _tunedMidiHz[m];
        final base = (m - minMidi) * 6;
        for (var h = 0; h < 6; h++) {
          final tol = h < 2 ? 0.025 : 0.029;
          _noteHarmPeakIdx[base + h] = _matchPeak(_resFlux, peakCount, f0 * (h + 1), tol).$1;
        }
      }

      for (var poly = 0; poly < 4; poly++) {
        int bestMidi = -1;
        double bestScore = 0.0;

        for (var m = minMidi; m <= maxMidi; m++) {
          if (newlyStruck.contains(m)) continue;
          final base = (m - minMidi) * 6;
          for (var h = 0; h < 6; h++) {
            final pi = _noteHarmPeakIdx[base + h];
            hIdxs[h] = pi;
            hAmps[h] = pi >= 0 ? _resFlux[pi] : 0.0;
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
        // fundamental finishes rising into the Hann window, using prominence-filtered spectral
        // peak matching instead of raw ±1 FFT bins (which span ~6 semitones at E1).
        if (bestMidi >= 40) {
          final lowMidi = bestMidi - 12;
          if (lowMidi >= minMidi && !newlyStruck.contains(lowMidi)) {
            final fLow = _tunedMidiHz[lowMidi];
            final lowFl = _matchPeak(_resFlux, peakCount, fLow, 0.032).$2;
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
}
