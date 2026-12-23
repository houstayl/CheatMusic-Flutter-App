import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cheatmusic_reader/rendering/stave_strip_framing.dart';
import 'package:cheatmusic_reader/services/music_follow_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Offline multi-composer Mic Follow benchmark runner.
///
/// Replays every generated `(audio.wav, truth.json)` scenario under `SCENARIOS_DIR`
/// through the exact production [MidiNoteDetector] and [SequenceScoreFollower],
/// computing ground-truth accuracy, fumble hold stability, false jump rates,
/// ping-pongs, and intentional jump lock-on speed.
///
/// Usage:
///   SCENARIOS_DIR=/path/to/scenarios \
///     flutter test tool/mic_follow_benchmark/run_benchmark_test.dart
void main() {
  test('Run synthetic sight-reading Mic Follow benchmark suite', () async {
    final scenariosDirPath = Platform.environment['SCENARIOS_DIR'];
    if (scenariosDirPath == null || scenariosDirPath.isEmpty) {
      fail('Set SCENARIOS_DIR environment variable before running run_benchmark_test.dart');
    }
    final scenariosRoot = Directory(scenariosDirPath);
    if (!scenariosRoot.existsSync()) {
      fail('SCENARIOS_DIR does not exist: $scenariosDirPath');
    }

    final filter = Platform.environment['SCENARIO_FILTER'] ?? '';
    final dirs = scenariosRoot
        .listSync()
        .whereType<Directory>()
        .where((d) => File('${d.path}/truth.json').existsSync())
        .where((d) => filter.isEmpty || d.path.contains(filter))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    if (dirs.isEmpty) {
      fail('No generated scenario directories found in $scenariosDirPath');
    }

    final timelineCache = <String, List<ScoreBeatEvent>>{};
    final results = <_ScenarioResult>[];

    for (final dir in dirs) {
      final truthMap =
          jsonDecode(await File('${dir.path}/truth.json').readAsString()) as Map<String, dynamic>;
      final pieceId = truthMap['pieceId'] as String;
      final scenario = truthMap['scenario'] as String;
      final timelinePath = truthMap['timelinePath'] as String;
      final audioPath = truthMap['audioPath'] as String;
      final simulatedEvents = (truthMap['simulatedEvents'] as num).toInt();

      final timeline = timelineCache.putIfAbsent(timelinePath, () {
        final tlJson =
            jsonDecode(File(timelinePath).readAsStringSync()) as Map<String, dynamic>;
        final rawEvents = tlJson['events'] as List<dynamic>;
        return rawEvents.map((item) {
          final m = item as Map<String, dynamic>;
          final midis = (m['midiNotes'] as List).map((e) => (e as num).toInt()).toSet();
          final pcs = (m['pitchClasses'] as List).map((e) => (e as num).toInt()).toSet();
          return ScoreBeatEvent(
            index: (m['index'] as num).toInt(),
            segmentIndex: (m['segmentIndex'] as num).toInt(),
            pageIndex: (m['pageIndex'] as num).toInt(),
            segmentFracX: (m['segmentFracX'] as num).toDouble(),
            nativeX: (m['nativeX'] as num).toDouble(),
            midiNotes: midis,
            pitchClasses: pcs,
            chromaTemplate: Float64List(12),
          );
        }).toList(growable: false);
      });

      final truthPoints = (truthMap['truthPoints'] as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList(growable: false);
      final fumbleWindows = (truthMap['fumbleWindows'] as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList(growable: false);
      final jumpTargets = (truthMap['jumpTargets'] as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList(growable: false);

      final res = await _runOneScenario(
        pieceId: pieceId,
        scenario: scenario,
        timeline: timeline,
        simulatedEvents: simulatedEvents,
        wavFile: File(audioPath),
        truthPoints: truthPoints,
        fumbleWindows: fumbleWindows,
        jumpTargets: jumpTargets,
      );
      results.add(res);
    }

    _printReport(results);

    // Persist JSON summary for before/after comparisons
    final summaryFile = File('$scenariosDirPath/benchmark_results.json');
    await summaryFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'scenarioCount': results.length,
        'results': [for (final r in results) r.toJson()],
      }),
    );
  }, timeout: const Timeout(Duration(minutes: 10)));
}

class _ScenarioResult {
  final String pieceId;
  final String scenario;
  final int simulatedEvents;
  final int detectedEvents;
  final int falseBigFwd;
  final int falseBigBwd;
  final int totalBigFwd;
  final int totalBigBwd;
  final int pingPongs;
  final double medianBeatErr;
  final double p90BeatErr;
  final int fumblesTotal;
  final int fumblesHeld;
  final int jumpsTotal;
  final int jumpsLocked;
  final double? avgJumpRecoveryMs;
  final int finalCursor;
  final bool completed;

  const _ScenarioResult({
    required this.pieceId,
    required this.scenario,
    required this.simulatedEvents,
    required this.detectedEvents,
    required this.falseBigFwd,
    required this.falseBigBwd,
    required this.totalBigFwd,
    required this.totalBigBwd,
    required this.pingPongs,
    required this.medianBeatErr,
    required this.p90BeatErr,
    required this.fumblesTotal,
    required this.fumblesHeld,
    required this.jumpsTotal,
    required this.jumpsLocked,
    required this.avgJumpRecoveryMs,
    required this.finalCursor,
    required this.completed,
  });

  double get issueScore =>
      falseBigFwd * 3.0 +
      falseBigBwd * 3.0 +
      pingPongs * 6.0 +
      (fumblesTotal - fumblesHeld) * 5.0 +
      (jumpsTotal - jumpsLocked) * 4.0 +
      p90BeatErr * 1.2 +
      (completed ? 0.0 : 8.0);

  Map<String, dynamic> toJson() => {
        'pieceId': pieceId,
        'scenario': scenario,
        'simulatedEvents': simulatedEvents,
        'detectedEvents': detectedEvents,
        'falseBigFwd': falseBigFwd,
        'falseBigBwd': falseBigBwd,
        'totalBigFwd': totalBigFwd,
        'totalBigBwd': totalBigBwd,
        'pingPongs': pingPongs,
        'medianBeatErr': double.parse(medianBeatErr.toStringAsFixed(2)),
        'p90BeatErr': double.parse(p90BeatErr.toStringAsFixed(2)),
        'fumblesTotal': fumblesTotal,
        'fumblesHeld': fumblesHeld,
        'jumpsTotal': jumpsTotal,
        'jumpsLocked': jumpsLocked,
        'avgJumpRecoveryMs': avgJumpRecoveryMs?.round(),
        'finalCursor': finalCursor,
        'completed': completed,
      };
}

Future<_ScenarioResult> _runOneScenario({
  required String pieceId,
  required String scenario,
  required List<ScoreBeatEvent> timeline,
  required int simulatedEvents,
  required File wavFile,
  required List<Map<String, dynamic>> truthPoints,
  required List<Map<String, dynamic>> fumbleWindows,
  required List<Map<String, dynamic>> jumpTargets,
}) async {
  final wavBytes = await wavFile.readAsBytes();
  final pcmBytes = _extractWavPcm(wavBytes);
  const hopBytes = 1024 * 2;

  final detector = MidiNoteDetector();
  final follower = SequenceScoreFollower(timeline, initialIndex: 0);
  final baseTime = DateTime.utc(2026, 1, 1);

  int truthAt(int timeMs) {
    if (truthPoints.isEmpty) return 0;
    var lo = 0;
    var hi = truthPoints.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if ((truthPoints[mid]['timeMs'] as num).toInt() <= timeMs) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return (truthPoints[lo]['eventIndex'] as num).toInt();
  }

  // Track cursor history (timeMs, cursorIndex) for fumble & jump analytics
  final cursorHistory = <(int timeMs, int cursor)>[];
  final moves = <(int timeMs, int delta)>[];

  int detCount = 0;
  int totalBigFwd = 0;
  int totalBigBwd = 0;
  int falseBigFwd = 0;
  int falseBigBwd = 0;
  int pingPongs = 0;

  for (var off = 0; off + hopBytes <= pcmBytes.length; off += hopBytes) {
    final timeMs = ((off ~/ 2) * 1000) ~/ MidiNoteDetector.sampleRate;
    final now = baseTime.add(Duration(milliseconds: timeMs));
    final chunk = Uint8List.sublistView(pcmBytes, off, off + hopBytes);
    final ev = detector.pushPcm16Bytes(chunk);
    cursorHistory.add((timeMs, follower.currentIndex));
    if (ev == null) continue;
    detCount++;

    final prev = follower.currentIndex;
    // Match real HorizontalStaveStripViewport screen window (~0.45 staves behind, ~1.15 staves ahead)
    final curDocX = timeline[prev].segmentIndex + timeline[prev].segmentFracX;
    var visLo = math.max(0, prev - 14);
    var visHi = math.min(timeline.length - 1, prev + 22);
    while (visLo > 0 &&
        (timeline[visLo - 1].segmentIndex + timeline[visLo - 1].segmentFracX) >= curDocX - 0.45) {
      visLo--;
    }
    while (visHi + 1 < timeline.length &&
        (timeline[visHi + 1].segmentIndex + timeline[visHi + 1].segmentFracX) <= curDocX + 1.15) {
      visHi++;
    }
    final matched = follower.processPlayedEvent(
      ev,
      nowOverride: now,
      limitRecoveryToVisible: true,
      visibleBounds: (visLo, visHi),
    );
    if (matched == null) continue;

    final next = matched.index;
    final d = next - prev;
    if (d != 0) {
      final truthNow = truthAt(timeMs);
      final truthDelayed = truthAt(math.max(0, timeMs - 140));

      if (d >= 4) {
        totalBigFwd++;
        final hasFwdJump = jumpTargets.any((jt) {
          final jtMs = (jt['timeMs'] as num).toInt();
          return jt['direction'] == 'fwd' && timeMs >= jtMs - 500 && timeMs <= jtMs + 6000;
        });
        final movedMuchCloser = (next - truthNow).abs() + 2 <= (prev - truthNow).abs();
        final overshot = next > math.max(truthNow, truthDelayed) + 2;
        if (overshot || (!hasFwdJump && !movedMuchCloser)) {
          falseBigFwd++;
        }
      } else if (d <= -2) {
        totalBigBwd++;
        final hasBwdJump = jumpTargets.any((jt) {
          final jtMs = (jt['timeMs'] as num).toInt();
          return jt['direction'] == 'bwd' && timeMs >= jtMs - 500 && timeMs <= jtMs + 6000;
        });
        final movedMuchCloser = (next - truthNow).abs() + 2 <= (prev - truthNow).abs();
        final undershot = next < math.min(truthNow, truthDelayed) - 2;
        if (undershot || (!hasBwdJump && !movedMuchCloser)) {
          falseBigBwd++;
        }
      }

      if (moves.isNotEmpty) {
        final (prevT, prevD) = moves.last;
        if (timeMs - prevT <= 2000 &&
            ((prevD >= 3 && d <= -2) || (prevD <= -2 && d >= 3))) {
          pingPongs++;
        }
      }
      moves.add((timeMs, d));
    }
  }

  int cursorAt(int timeMs) {
    if (cursorHistory.isEmpty) return 0;
    var lo = 0;
    var hi = cursorHistory.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (cursorHistory[mid].$1 <= timeMs) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return cursorHistory[lo].$2;
  }

  // Beat error across all normal truth checkpoints (allowing 140ms audio-frame latency grace)
  final beatErrors = <double>[];
  for (final tp in truthPoints) {
    final phase = tp['phase'] as String;
    if (phase == 'jump_fwd' || phase == 'jump_bwd') continue;
    final tMs = (tp['timeMs'] as num).toInt();
    final truthIdx = (tp['eventIndex'] as num).toInt();
    // Sample cursor slightly after onset (+140ms) to allow detection latency
    final c0 = cursorAt(tMs);
    final c1 = cursorAt(tMs + 140);
    final err = math.min((c0 - truthIdx).abs(), (c1 - truthIdx).abs()).toDouble();
    beatErrors.add(err);
  }
  beatErrors.sort();
  final medErr = beatErrors.isEmpty ? 0.0 : beatErrors[beatErrors.length ~/ 2];
  final p90Err = beatErrors.isEmpty
      ? 0.0
      : beatErrors[(beatErrors.length * 0.90).floor().clamp(0, beatErrors.length - 1)];

  // Fumble hold stability: did cursor stay within ±1 beat of its start position during the fumble?
  int fumblesHeld = 0;
  for (final fw in fumbleWindows) {
    final startMs = (fw['startMs'] as num).toInt();
    final endMs = (fw['endMs'] as num).toInt();
    final startCursor = cursorAt(startMs);
    var maxDrift = 0;
    for (final (tMs, c) in cursorHistory) {
      if (tMs < startMs) continue;
      if (tMs > endMs) break;
      final drift = (c - startCursor).abs();
      if (drift > maxDrift) maxDrift = drift;
    }
    if (maxDrift <= 1) {
      fumblesHeld++;
    }
  }

  // Intentional jump lock-on & recovery latency
  int jumpsLocked = 0;
  final recoveryMsList = <double>[];
  for (final jt in jumpTargets) {
    final jtMs = (jt['timeMs'] as num).toInt();
    for (final (tMs, c) in cursorHistory) {
      if (tMs < jtMs) continue;
      if (tMs > jtMs + 6500) break;
      final truthNow = truthAt(tMs);
      if ((c - truthNow).abs() <= 2) {
        jumpsLocked++;
        recoveryMsList.add((tMs - jtMs).toDouble());
        break;
      }
    }
  }
  final avgJumpRec = recoveryMsList.isEmpty
      ? null
      : recoveryMsList.reduce((a, b) => a + b) / recoveryMsList.length;

  final finalCursor = follower.currentIndex;
  final completed = (finalCursor - (simulatedEvents - 1)).abs() <= 5;

  return _ScenarioResult(
    pieceId: pieceId,
    scenario: scenario,
    simulatedEvents: simulatedEvents,
    detectedEvents: detCount,
    falseBigFwd: falseBigFwd,
    falseBigBwd: falseBigBwd,
    totalBigFwd: totalBigFwd,
    totalBigBwd: totalBigBwd,
    pingPongs: pingPongs,
    medianBeatErr: medErr,
    p90BeatErr: p90Err,
    fumblesTotal: fumbleWindows.length,
    fumblesHeld: fumblesHeld,
    jumpsTotal: jumpTargets.length,
    jumpsLocked: jumpsLocked,
    avgJumpRecoveryMs: avgJumpRec,
    finalCursor: finalCursor,
    completed: completed,
  );
}

/// Robustly locate the `data` chunk inside a standard RIFF WAV file.
Uint8List _extractWavPcm(Uint8List wavBytes) {
  if (wavBytes.length < 44) return Uint8List(0);
  var offset = 12;
  while (offset + 8 <= wavBytes.length) {
    final id = String.fromCharCodes(wavBytes.sublist(offset, offset + 4));
    final size = ByteData.sublistView(wavBytes, offset + 4, offset + 8)
        .getUint32(0, Endian.little);
    if (id == 'data') {
      final end = math.min(wavBytes.length, offset + 8 + size);
      return Uint8List.sublistView(wavBytes, offset + 8, end);
    }
    offset += 8 + size + (size.isOdd ? 1 : 0);
  }
  return Uint8List.sublistView(wavBytes, 44);
}

void _printReport(List<_ScenarioResult> results) {
  final byScenario = <String, List<_ScenarioResult>>{};
  final byPiece = <String, List<_ScenarioResult>>{};
  for (final r in results) {
    byScenario.putIfAbsent(r.scenario, () => []).add(r);
    byPiece.putIfAbsent(r.pieceId, () => []).add(r);
  }

  double medianOf(List<double> xs) {
    if (xs.isEmpty) return 0.0;
    final s = [...xs]..sort();
    return s[s.length ~/ 2];
  }

  // ignore: avoid_print
  print('\n====================== SCENARIO SUMMARY (${results.length} runs) ======================');
  // ignore: avoid_print
  print(
    '${'Scenario'.padRight(22)} | Runs | MedErr | P90Err | FlsFwd | FlsBwd | PngPng |  Hold%  | JmpLck% |  Done%',
  );
  // ignore: avoid_print
  print(
    '-----------------------+------+--------+--------+--------+--------+--------+---------+---------+-------',
  );

  for (final scen in byScenario.keys.toList()..sort()) {
    final list = byScenario[scen]!;
    final medE = medianOf(list.map((r) => r.medianBeatErr).toList());
    final p90E = medianOf(list.map((r) => r.p90BeatErr).toList());
    final fFwd = list.fold<int>(0, (s, r) => s + r.falseBigFwd);
    final fBwd = list.fold<int>(0, (s, r) => s + r.falseBigBwd);
    final pp = list.fold<int>(0, (s, r) => s + r.pingPongs);
    final fTot = list.fold<int>(0, (s, r) => s + r.fumblesTotal);
    final fHeld = list.fold<int>(0, (s, r) => s + r.fumblesHeld);
    final jTot = list.fold<int>(0, (s, r) => s + r.jumpsTotal);
    final jLock = list.fold<int>(0, (s, r) => s + r.jumpsLocked);
    final done = list.where((r) => r.completed).length;

    final holdStr = fTot == 0 ? '   -   ' : '${(100.0 * fHeld / fTot).toStringAsFixed(0).padLeft(3)}%($fHeld/$fTot)'.padLeft(7);
    final jumpStr = jTot == 0 ? '   -   ' : '${(100.0 * jLock / jTot).toStringAsFixed(0).padLeft(3)}%'.padLeft(7);
    final doneStr = '${(100.0 * done / list.length).toStringAsFixed(0).padLeft(4)}%';

    // ignore: avoid_print
    print(
      '${scen.padRight(22)} | '
      '${list.length.toString().padLeft(4)} | '
      '${medE.toStringAsFixed(2).padLeft(6)} | '
      '${p90E.toStringAsFixed(2).padLeft(6)} | '
      '${fFwd.toString().padLeft(6)} | '
      '${fBwd.toString().padLeft(6)} | '
      '${pp.toString().padLeft(6)} | '
      '$holdStr | '
      '$jumpStr | '
      '$doneStr',
    );
  }

  // Overall totals
  final allMed = medianOf(results.map((r) => r.medianBeatErr).toList());
  final allP90 = medianOf(results.map((r) => r.p90BeatErr).toList());
  final allFFwd = results.fold<int>(0, (s, r) => s + r.falseBigFwd);
  final allFBwd = results.fold<int>(0, (s, r) => s + r.falseBigBwd);
  final allPP = results.fold<int>(0, (s, r) => s + r.pingPongs);
  final allFTot = results.fold<int>(0, (s, r) => s + r.fumblesTotal);
  final allFHeld = results.fold<int>(0, (s, r) => s + r.fumblesHeld);
  final allJTot = results.fold<int>(0, (s, r) => s + r.jumpsTotal);
  final allJLock = results.fold<int>(0, (s, r) => s + r.jumpsLocked);
  final allDone = results.where((r) => r.completed).length;

  // ignore: avoid_print
  print(
    '-----------------------+------+--------+--------+--------+--------+--------+---------+---------+-------',
  );
  // ignore: avoid_print
  print(
    '${'ALL SCENARIOS'.padRight(22)} | '
    '${results.length.toString().padLeft(4)} | '
    '${allMed.toStringAsFixed(2).padLeft(6)} | '
    '${allP90.toStringAsFixed(2).padLeft(6)} | '
    '${allFFwd.toString().padLeft(6)} | '
    '${allFBwd.toString().padLeft(6)} | '
    '${allPP.toString().padLeft(6)} | '
    '${allFTot == 0 ? '   -   ' : '${(100.0 * allFHeld / allFTot).toStringAsFixed(0)}%'.padLeft(7)} | '
    '${allJTot == 0 ? '   -   ' : '${(100.0 * allJLock / allJTot).toStringAsFixed(0)}%'.padLeft(7)} | '
    '${(100.0 * allDone / results.length).toStringAsFixed(0).padLeft(4)}%',
  );

  // Per-composer table
  // ignore: avoid_print
  print('\n====================== COMPOSER SUMMARY ======================');
  // ignore: avoid_print
  print(
    '${'Piece'.padRight(28)} | MedErr | P90Err | FlsFwd | FlsBwd | PngPng | Hold | Jump | Done',
  );
  // ignore: avoid_print
  print(
    '-----------------------------+--------+--------+--------+--------+--------+------+------+-----',
  );
  for (final piece in byPiece.keys.toList()..sort()) {
    final list = byPiece[piece]!;
    final medE = medianOf(list.map((r) => r.medianBeatErr).toList());
    final p90E = medianOf(list.map((r) => r.p90BeatErr).toList());
    final fFwd = list.fold<int>(0, (s, r) => s + r.falseBigFwd);
    final fBwd = list.fold<int>(0, (s, r) => s + r.falseBigBwd);
    final pp = list.fold<int>(0, (s, r) => s + r.pingPongs);
    final fTot = list.fold<int>(0, (s, r) => s + r.fumblesTotal);
    final fHeld = list.fold<int>(0, (s, r) => s + r.fumblesHeld);
    final jTot = list.fold<int>(0, (s, r) => s + r.jumpsTotal);
    final jLock = list.fold<int>(0, (s, r) => s + r.jumpsLocked);
    final done = list.where((r) => r.completed).length;
    // ignore: avoid_print
    print(
      '${piece.padRight(28).substring(0, 28)} | '
      '${medE.toStringAsFixed(2).padLeft(6)} | '
      '${p90E.toStringAsFixed(2).padLeft(6)} | '
      '${fFwd.toString().padLeft(6)} | '
      '${fBwd.toString().padLeft(6)} | '
      '${pp.toString().padLeft(6)} | '
      '${'$fHeld/$fTot'.padLeft(4)} | '
      '${'$jLock/$jTot'.padLeft(4)} | '
      '${'$done/${list.length}'.padLeft(4)}',
    );
  }

  // Top 12 hardest runs for diagnostics
  final worst = [...results]..sort((a, b) => b.issueScore.compareTo(a.issueScore));
  // ignore: avoid_print
  print('\n====================== TOP 12 HARDEST RUNS ======================');
  for (final r in worst.take(12)) {
    // ignore: avoid_print
    print(
      '  ${r.pieceId} / ${r.scenario}: '
      'med=${r.medianBeatErr.toStringAsFixed(1)} p90=${r.p90BeatErr.toStringAsFixed(1)} '
      'flsFwd=${r.falseBigFwd} flsBwd=${r.falseBigBwd} pp=${r.pingPongs} '
      'hold=${r.fumblesHeld}/${r.fumblesTotal} jump=${r.jumpsLocked}/${r.jumpsTotal} '
      'end=${r.finalCursor}/${r.simulatedEvents - 1} (done=${r.completed})',
    );
  }
}
