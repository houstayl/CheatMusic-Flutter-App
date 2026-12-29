import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Integrated metronome controller with native sample-accurate Android audio clicks
/// and automatic Dart timer fallback on desktop/test environments.
class MetronomeService extends ChangeNotifier {
  static const MethodChannel _channel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/metronome');
  static const EventChannel _beatsChannel =
      EventChannel('com.cheatmusic.cheatmusic_reader/metronome_beats');

  static const int minBpm = 30;
  static const int maxBpm = 240;

  int _bpm;
  int _beatsPerMeasure;
  bool _accentFirst;
  double _volume;
  bool _soundEnabled;

  bool _isRunning = false;
  bool _disposed = false;
  bool _usingFallback = false;
  int _startEpoch = 0;
  int _currentBeat = -1;
  int _pulseCounter = 0;

  Timer? _fallbackTimer;
  StreamSubscription<dynamic>? _beatSub;
  final List<int> _tapTimestampsMs = [];

  MetronomeService({
    int bpm = 100,
    int beatsPerMeasure = 4,
    this._accentFirst = true,
    double volume = 0.85,
    this._soundEnabled = true,
  })  : _bpm = bpm.clamp(minBpm, maxBpm),
        _beatsPerMeasure = beatsPerMeasure.clamp(1, 12),
        _volume = volume.clamp(0.0, 1.0);

  int get bpm => _bpm;
  int get beatsPerMeasure => _beatsPerMeasure;
  bool get accentFirst => _accentFirst;
  double get volume => _volume;
  bool get soundEnabled => _soundEnabled;
  bool get isRunning => _isRunning;
  int get currentBeat => _currentBeat;
  int get pulseCounter => _pulseCounter;

  bool get _useNativeAndroid => !kIsWeb && Platform.isAndroid;

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> toggle() async {
    if (_isRunning) {
      await stop();
    } else {
      await start();
    }
  }

  Future<void> start() async {
    if (_disposed || _isRunning) return;
    final epoch = ++_startEpoch;
    _isRunning = true;
    _usingFallback = false;
    _currentBeat = -1;
    _safeNotify();

    if (_useNativeAndroid) {
      try {
        await _beatSub?.cancel();
        if (_disposed || !_isRunning || epoch != _startEpoch) return;
        _beatSub = _beatsChannel.receiveBroadcastStream().listen(
          (dynamic raw) {
            if (_disposed || !_isRunning || epoch != _startEpoch) return;
            final beat = (raw as num?)?.toInt();
            if (beat != null) {
              _currentBeat = beat % _beatsPerMeasure;
              _pulseCounter++;
              _safeNotify();
            }
          },
          onError: (_) {},
        );
        final ok = await _channel.invokeMethod<bool>('start', {
          'bpm': _bpm,
          'beatsPerMeasure': _beatsPerMeasure,
          'accentFirst': _accentFirst,
          'volume': _volume,
          'soundEnabled': _soundEnabled,
        });
        if (_disposed || !_isRunning || epoch != _startEpoch) {
          unawaited(_channel.invokeMethod<bool>('stop').catchError((_) => false));
          return;
        }
        if (ok != false) {
          _usingFallback = false;
          return;
        }
        await _beatSub?.cancel();
        _beatSub = null;
      } catch (_) {
        await _beatSub?.cancel();
        _beatSub = null;
        // Fall through to Dart timer fallback (e.g. unit tests / unsupported host)
      }
    }

    if (_disposed || !_isRunning || epoch != _startEpoch) return;
    _usingFallback = true;
    _startFallbackTimer(emitImmediately: true);
  }

  void _startFallbackTimer({bool emitImmediately = true}) {
    _fallbackTimer?.cancel();
    if (emitImmediately) {
      _emitFallbackBeat();
    }
    final intervalMs = (60000 / _bpm).round().clamp(250, 2000);
    _fallbackTimer = Timer.periodic(Duration(milliseconds: intervalMs), (_) {
      if (_disposed || !_isRunning) return;
      _emitFallbackBeat();
    });
  }

  void _emitFallbackBeat() {
    if (_disposed || !_isRunning) return;
    _currentBeat = (_currentBeat + 1) % _beatsPerMeasure;
    _pulseCounter++;
    if (_soundEnabled && _volume > 0.01) {
      unawaited(SystemSound.play(SystemSoundType.click));
    }
    _safeNotify();
  }

  Future<void> stop() async {
    _startEpoch++;
    if (!_isRunning) return;
    _isRunning = false;
    _usingFallback = false;
    _currentBeat = -1;
    _fallbackTimer?.cancel();
    _fallbackTimer = null;
    final sub = _beatSub;
    _beatSub = null;
    _safeNotify();
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (_useNativeAndroid) {
      try {
        await _channel.invokeMethod<bool>('stop');
      } catch (_) {}
    }
  }

  Future<void> setBpm(int value) async {
    final clamped = value.clamp(minBpm, maxBpm);
    if (_bpm == clamped) return;
    _bpm = clamped;
    _safeNotify();
    if (_isRunning) {
      if (_useNativeAndroid && !_usingFallback) {
        try {
          await _channel.invokeMethod<bool>('update', {'bpm': _bpm});
        } catch (_) {}
      } else {
        _startFallbackTimer(emitImmediately: false);
      }
    }
  }

  Future<void> setBeatsPerMeasure(int value) async {
    final clamped = value.clamp(1, 12);
    if (_beatsPerMeasure == clamped) return;
    _beatsPerMeasure = clamped;
    if (_currentBeat >= _beatsPerMeasure) {
      _currentBeat = 0;
    }
    _safeNotify();
    if (_isRunning && _useNativeAndroid && !_usingFallback) {
      try {
        await _channel.invokeMethod<bool>('update', {'beatsPerMeasure': _beatsPerMeasure});
      } catch (_) {}
    }
  }

  Future<void> setAccentFirst(bool accent) async {
    if (_accentFirst == accent) return;
    _accentFirst = accent;
    _safeNotify();
    if (_isRunning && _useNativeAndroid && !_usingFallback) {
      try {
        await _channel.invokeMethod<bool>('update', {'accentFirst': _accentFirst});
      } catch (_) {}
    }
  }

  Future<void> setVolume(double value) async {
    final clamped = value.clamp(0.0, 1.0);
    if ((_volume - clamped).abs() < 0.005) return;
    _volume = clamped;
    _safeNotify();
    if (_isRunning && _useNativeAndroid && !_usingFallback) {
      try {
        await _channel.invokeMethod<bool>('update', {'volume': _volume});
      } catch (_) {}
    }
  }

  Future<void> setSoundEnabled(bool enabled) async {
    if (_soundEnabled == enabled) return;
    _soundEnabled = enabled;
    _safeNotify();
    if (_isRunning && _useNativeAndroid && !_usingFallback) {
      try {
        await _channel.invokeMethod<bool>('update', {'soundEnabled': _soundEnabled});
      } catch (_) {}
    }
  }

  /// Record a Tap Tempo press and return the newly computed BPM (or `null` on the first tap).
  Future<int?> recordTapTempo({int? nowMsOverride}) async {
    final now = nowMsOverride ?? DateTime.now().millisecondsSinceEpoch;
    if (_tapTimestampsMs.isNotEmpty && (now - _tapTimestampsMs.last) > 2500) {
      _tapTimestampsMs.clear();
    }
    _tapTimestampsMs.add(now);
    if (_tapTimestampsMs.length > 5) {
      _tapTimestampsMs.removeAt(0);
    }
    if (_tapTimestampsMs.length < 2) return null;

    var totalDelta = 0;
    for (var i = 1; i < _tapTimestampsMs.length; i++) {
      totalDelta += _tapTimestampsMs[i] - _tapTimestampsMs[i - 1];
    }
    final avgMs = totalDelta / (_tapTimestampsMs.length - 1);
    if (avgMs <= 0) return null;
    final computed = (60000.0 / avgMs).round().clamp(minBpm, maxBpm);
    await setBpm(computed);
    return computed;
  }

  @override
  void dispose() {
    _disposed = true;
    _startEpoch++;
    final wasRunning = _isRunning;
    _isRunning = false;
    _usingFallback = false;
    _fallbackTimer?.cancel();
    _fallbackTimer = null;
    unawaited(_beatSub?.cancel());
    _beatSub = null;
    if (wasRunning && _useNativeAndroid) {
      unawaited(_channel.invokeMethod<bool>('stop').catchError((_) => false));
    }
    super.dispose();
  }
}
