import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:vosk_flutter_service/vosk_flutter_service.dart';

enum VoiceCommand { next, previous }

enum VoiceServiceState {
  idle,
  downloadingModel,
  loadingModel,
  listening,
  paused,
  error,
  unsupported,
}

/// Offline Vosk voice command listener locked to `["next", "back", "previous", "[unk]"]`.
///
/// - Downloads & caches the lightweight ~40 MB English Vosk model once, then runs 100% offline.
/// - Triggers immediately on partial results for lowest latency (~150–300 ms).
/// - Enforces a cooldown + recognizer reset after each command to prevent double-skips.
class VoiceCommandService extends ChangeNotifier {
  static const String modelUrl =
      'https://alphacephei.com/vosk/models/vosk-model-small-en-us-0.15.zip';
  static const String modelName = 'vosk-model-small-en-us-0.15';
  static const int _sampleRate = 16000;
  static const List<String> _grammar = ['next', 'back', 'previous', '[unk]'];

  final Duration cooldown;
  final ValueChanged<VoiceCommand> onCommand;

  VoiceServiceState _state = VoiceServiceState.idle;
  String _statusMessage = '';
  VoiceCommand? _lastCommand;
  DateTime? _lastTriggerTime;
  int _consumedCommandsInUtterance = 0;

  Model? _model;
  Recognizer? _recognizer;
  SpeechService? _speechService;
  StreamSubscription<String>? _partialSub;
  StreamSubscription<String>? _resultSub;

  VoiceCommandService({
    required this.onCommand,
    this.cooldown = const Duration(milliseconds: 1200),
  });

  VoiceServiceState get state => _state;
  String get statusMessage => _statusMessage;
  VoiceCommand? get lastCommand => _lastCommand;
  bool get isListening => _state == VoiceServiceState.listening;
  bool get isActive =>
      _state == VoiceServiceState.listening ||
      _state == VoiceServiceState.paused ||
      _state == VoiceServiceState.downloadingModel ||
      _state == VoiceServiceState.loadingModel;

  static bool get isSupportedPlatform => Platform.isAndroid || Platform.isIOS;

  /// Returns true if the offline Vosk model is already downloaded & extracted locally.
  static Future<bool> isModelCached() async {
    try {
      return await ModelLoader().isModelAlreadyLoaded(modelName);
    } catch (_) {
      return false;
    }
  }

  /// Extract all recognized [VoiceCommand] tokens in order from a raw Vosk partial/final JSON payload.
  static List<VoiceCommand> extractCommandsFromVoskJson(String rawJson) {
    if (rawJson.isEmpty) return const [];
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map<String, dynamic>) return const [];
      final text = ((decoded['partial'] ?? decoded['text'] ?? '') as String)
          .trim()
          .toLowerCase();
      if (text.isEmpty) return const [];
      final commands = <VoiceCommand>[];
      for (final w in text.split(RegExp(r'\s+'))) {
        if (w == 'next') {
          commands.add(VoiceCommand.next);
        } else if (w == 'back' || w == 'previous') {
          commands.add(VoiceCommand.previous);
        }
      }
      return commands;
    } catch (_) {
      return const [];
    }
  }

  /// Parse a raw Vosk partial/final JSON payload into the latest [VoiceCommand], if matched.
  static VoiceCommand? parseCommandFromVoskJson(String rawJson) {
    final commands = extractCommandsFromVoskJson(rawJson);
    return commands.isEmpty ? null : commands.last;
  }

  void _setState(VoiceServiceState next, [String message = '']) {
    _state = next;
    _statusMessage = message;
    notifyListeners();
  }

  /// Start offline voice recognition (downloads the ~40 MB model once if not yet cached).
  Future<void> start() async {
    if (!isSupportedPlatform) {
      _setState(
        VoiceServiceState.unsupported,
        'Offline voice commands are available on Android & iOS.',
      );
      return;
    }

    if (_state == VoiceServiceState.paused && _speechService != null) {
      _consumedCommandsInUtterance = 0;
      await _speechService!.setPause(paused: false);
      _setState(VoiceServiceState.listening, 'Listening for "next" / "back"');
      return;
    }

    if (_state == VoiceServiceState.listening ||
        _state == VoiceServiceState.downloadingModel ||
        _state == VoiceServiceState.loadingModel) {
      return;
    }

    try {
      final loader = ModelLoader();
      final alreadyLoaded = await loader.isModelAlreadyLoaded(modelName);
      if (!alreadyLoaded) {
        _setState(
          VoiceServiceState.downloadingModel,
          'Downloading offline voice model (~40 MB)...',
        );
      } else {
        _setState(VoiceServiceState.loadingModel, 'Loading offline voice model...');
      }

      final modelPath = await loader.loadFromNetwork(modelUrl);
      _setState(VoiceServiceState.loadingModel, 'Initializing recognizer...');

      final vosk = VoskFlutterPlugin.instance();
      _model ??= await vosk.createModel(modelPath);
      _recognizer ??= await vosk.createRecognizer(
        model: _model!,
        sampleRate: _sampleRate,
        grammar: _grammar,
      );
      _speechService ??= await vosk.initSpeechService(_recognizer!);

      await _partialSub?.cancel();
      await _resultSub?.cancel();
      _consumedCommandsInUtterance = 0;
      _partialSub = _speechService!.onPartial().listen(
        (payload) => handleVoskPayload(payload, isFinal: false),
      );
      _resultSub = _speechService!.onResult().listen(
        (payload) => handleVoskPayload(payload, isFinal: true),
      );

      await _speechService!.start(
        onRecognitionError: (Object err) {
          _setState(VoiceServiceState.error, 'Voice error: $err');
        },
      );
      _setState(VoiceServiceState.listening, 'Listening for "next" / "back"');
    } on MicrophoneAccessDeniedException {
      _setState(VoiceServiceState.error, 'Microphone permission denied.');
    } catch (e) {
      _setState(VoiceServiceState.error, 'Could not start voice control: $e');
    }
  }

  /// Process a Vosk partial or final JSON payload with utterance-level deduplication
  /// so a single spoken word cannot trigger twice across partial updates and final result.
  @visibleForTesting
  void handleVoskPayload(
    String payload, {
    required bool isFinal,
    DateTime? nowOverride,
    bool bypassListeningCheck = false,
  }) {
    if (!bypassListeningCheck && _state != VoiceServiceState.listening) return;
    final commands = extractCommandsFromVoskJson(payload);

    if (!isFinal) {
      if (commands.isEmpty) {
        _consumedCommandsInUtterance = 0;
        return;
      }
      if (commands.length <= _consumedCommandsInUtterance) {
        return;
      }
      _consumedCommandsInUtterance = commands.length;
    } else {
      final alreadyConsumed = _consumedCommandsInUtterance;
      _consumedCommandsInUtterance = 0;
      if (commands.length <= alreadyConsumed) {
        return;
      }
    }

    final cmd = commands.last;
    final now = nowOverride ?? DateTime.now();
    if (_lastTriggerTime != null && now.difference(_lastTriggerTime!) < cooldown) {
      return;
    }
    _lastTriggerTime = now;
    _lastCommand = cmd;
    notifyListeners();

    if (!isFinal) {
      // Reset recognizer buffer so the next spoken command starts cleanly.
      unawaited(_speechService?.reset());
    }
    onCommand(cmd);
  }

  /// Pause listening without unloading the Vosk model.
  Future<void> pause() async {
    if (_state != VoiceServiceState.listening || _speechService == null) return;
    _consumedCommandsInUtterance = 0;
    try {
      await _speechService!.setPause(paused: true);
      _setState(VoiceServiceState.paused, 'Voice paused');
    } catch (_) {}
  }

  /// Toggle between listening and paused.
  Future<void> togglePause() async {
    if (_state == VoiceServiceState.listening) {
      await pause();
    } else if (_state == VoiceServiceState.paused) {
      await start();
    }
  }

  /// Stop listening completely.
  Future<void> stop() async {
    await _partialSub?.cancel();
    await _resultSub?.cancel();
    _partialSub = null;
    _resultSub = null;
    _consumedCommandsInUtterance = 0;
    try {
      await _speechService?.stop();
    } catch (_) {}
    _setState(VoiceServiceState.idle, '');
  }

  @override
  void dispose() {
    unawaited(_partialSub?.cancel());
    unawaited(_resultSub?.cancel());
    unawaited(_speechService?.stop());
    unawaited(_speechService?.dispose());
    unawaited(_recognizer?.dispose());
    _model?.dispose();
    super.dispose();
  }
}
