import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cheatmusic_reader/rendering/stave_strip_framing.dart';
import 'package:cheatmusic_reader/services/music_follow_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Deterministic offline replay benchmark for real sight-reading Mic Follow reports.
///
/// Replays every extracted `session.json` + `audio.wav` directory under `REPORTS_DIR`
/// through the exact production [MidiNoteDetector] and [SequenceScoreFollower]:
///   1. Direct Ground-Truth Drag Rescue test (no DTW assumptions): replays real WAV audio
///      leading up to every real manual cursor drag and checks whether the follower now
///      tracks cleanly to the user's target beat without needing a drag.
///   2. Full-Session Closed-Loop Simulated-User Replay across all recordings: builds an
///      anchor-pinned reference path (pinned to initialIndex, every real manual drag, and
///      non-causal offline alignment across stuck regions) and counts how many times a
///      musician would have to drag the cursor to keep the score readable on screen.
///
/// Usage:
///   REPORTS_DIR=/path/to/extracted_reports \
///     flutter test tool/mic_follow_benchmark/replay_real_reports_test.dart
void main() {
  test('Replay real sight-reading Mic Follow reports', () async {
    final reportsDirPath = Platform.environment['REPORTS_DIR'];
    if (reportsDirPath == null || reportsDirPath.isEmpty) {
      // Skip cleanly when run without REPORTS_DIR (e.g. generic `flutter test`).
      return;
    }
    final root = Directory(reportsDirPath);
    if (!root.existsSync()) {
      fail('REPORTS_DIR does not exist: $reportsDirPath');
    }

    final filter = Platform.environment['REPORT_FILTER'] ?? '';
    final dirs = root
        .listSync()
        .whereType<Directory>()
        .where((d) =>
            File('${d.path}/session.json').existsSync() &&
            File('${d.path}/audio.wav').existsSync())
        .where((d) => filter.isEmpty || d.path.contains(filter))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    if (dirs.isEmpty) {
      fail('No extracted report directories found in $reportsDirPath');
    }

    final summaries = <_RealReportSummary>[];
    final allDragChecks = <_DragRescueResult>[];

    for (final dir in dirs) {
      final name = dir.path.split(Platform.pathSeparator).last;
      final sessionMap = jsonDecode(await File('${dir.path}/session.json').readAsString())
          as Map<String, dynamic>;
      final wavBytes = await File('${dir.path}/audio.wav').readAsBytes();
      final pcmBytes = _extractWavPcm(wavBytes);

      final timeline = _parseTimeline(sessionMap['scoreTimeline'] as List<dynamic>);
      final trace = (sessionMap['trace'] as List<dynamic>)
          .map((e) => e as Map<String, dynamic>)
          .toList(growable: false);
      final rawDrags = (sessionMap['manualDrags'] as List<dynamic>? ?? const [])
          .map((e) => e as Map<String, dynamic>)
          .toList(growable: false);
      final initialIndex =
          ((sessionMap['tracking'] as Map<String, dynamic>)['initialEventIndex'] as num).toInt();
      final durationMs =
          ((sessionMap['audio'] as Map<String, dynamic>)['durationMs'] as num).toInt();
      final limitVis =
          ((sessionMap['settings'] as Map<String, dynamic>)['limitRecoveryToScreen'] as bool?) ??
              true;

      final (leftStaveFrac, rightStaveFrac) = _estimateScreenHalfWidths(timeline, trace);

      // Run detector ONCE across the entire WAV so both oracle construction and replay are fast
      // and use the exact production MidiNoteDetector!
      final detectedStream = _runDetectorOnPcm(pcmBytes);

      // Deduplicate minor <=2 beat fine-tuning drags within 8s of an earlier drag.
      final significantDrags = <Map<String, dynamic>>[];
      for (final d in rawDrags) {
        final delta = ((d['delta'] as num?) ?? 0).toInt();
        final tEnd = (d['timeMs'] as num).toInt();
        if (delta.abs() <= 2 &&
            significantDrags.isNotEmpty &&
            (tEnd - (significantDrags.last['timeMs'] as num).toInt()) < 8000) {
          continue;
        }
        significantDrags.add(d);
      }

      // 1. Direct Ground-Truth Drag Rescue tests (replay ~35s window before each real drag).
      for (var i = 0; i < significantDrags.length; i++) {
        final d = significantDrags[i];
        final tStart = ((d['dragStartTimeMs'] ?? d['timeMs']) as num).toInt();
        final stuckIdx = ((d['fromEventIndex'] ?? d['eventIndex']) as num).toInt();
        final targetIdx = (d['eventIndex'] as num).toInt();
        final realDelta = targetIdx - stuckIdx;

        // Pick a clean anchor ~35s earlier (but after any previous manual drag/scroll!).
        int minAnchorMs = math.max(0, tStart - 35000);
        for (final prev in rawDrags) {
          final prevEnd = (prev['timeMs'] as num).toInt();
          if (prevEnd < tStart && prevEnd + 200 > minAnchorMs) {
            minAnchorMs = prevEnd + 200;
          }
        }
        for (final tr in trace) {
          final tp = tr['type'] as String? ?? '';
          final tm = (tr['timeMs'] as num).toInt();
          if ((tp == 'manual_scroll' || tp == 'manual_sync') &&
              tm < tStart - 3000 &&
              tm + 200 > minAnchorMs) {
            minAnchorMs = tm + 200;
          }
        }

        final (anchorMs, anchorBeat) = _findAnchorInTrace(
          trace: trace,
          initialIndex: initialIndex,
          atOrAfterMs: minAnchorMs,
          beforeMs: tStart - 2000,
        );

        final replayRes = _replayWindow(
          timeline: timeline,
          detectedStream: detectedStream,
          startMs: anchorMs,
          endMs: tStart,
          initialIndex: anchorBeat,
          limitVis: limitVis,
          leftStaveFrac: leftStaveFrac,
          rightStaveFrac: rightStaveFrac,
        );

        final finalBeat = replayRes.finalCursor;
        final err = finalBeat - targetIdx;
        final docErr = _docX(timeline, targetIdx) - _docX(timeline, finalBeat);
        // Rescued only when the cursor genuinely reached the target region without needing a drag:
        // within [-5..+3] beats (or <=6 beats behind if within 0.22 staves) AND strictly closer than baseline.
        final improvedOverBaseline = err.abs() < realDelta.abs() - 2;
        final onScreenComfortably = improvedOverBaseline &&
            ((err >= -5 && err <= 3) || (err >= -6 && err <= 3 && docErr >= -0.08 && docErr <= 0.22));

        allDragChecks.add(
          _DragRescueResult(
            reportName: name,
            dragNumber: i + 1,
            timeMs: tStart,
            anchorBeat: anchorBeat,
            baselineStuckBeat: stuckIdx,
            targetBeat: targetIdx,
            realDelta: realDelta,
            newCursorBeat: finalBeat,
            errBeats: err,
            docErrStaves: docErr,
            rescued: onScreenComfortably,
          ),
        );
      }

      // 2. Build anchor-pinned reference trajectory `oracle(t)` and run full-session closed-loop replay!
      final oraclePoints = _buildAnchorPinnedOracle(
        timeline: timeline,
        trace: trace,
        detectedStream: detectedStream,
        initialIndex: initialIndex,
        durationMs: durationMs,
        rawDrags: rawDrags,
      );

      final sim = _runClosedLoopSimulation(
        reportName: name,
        timeline: timeline,
        detectedStream: detectedStream,
        oraclePoints: oraclePoints,
        initialIndex: initialIndex,
        durationMs: durationMs,
        limitVis: limitVis,
        leftStaveFrac: leftStaveFrac,
        rightStaveFrac: rightStaveFrac,
        realDragCount: significantDrags.length,
        realRawDragCount: rawDrags.length,
        trace: trace,
      );
      summaries.add(sim);
    }

    _printRealReport(summaries, allDragChecks);
  }, timeout: const Timeout(Duration(minutes: 10)));
}

class _DetectedFrame {
  final int timeMs;
  final DetectedPlayedEvent event;
  const _DetectedFrame(this.timeMs, this.event);
}

class _DragRescueResult {
  final String reportName;
  final int dragNumber;
  final int timeMs;
  final int anchorBeat;
  final int baselineStuckBeat;
  final int targetBeat;
  final int realDelta;
  final int newCursorBeat;
  final int errBeats;
  final double docErrStaves;
  final bool rescued;

  const _DragRescueResult({
    required this.reportName,
    required this.dragNumber,
    required this.timeMs,
    required this.anchorBeat,
    required this.baselineStuckBeat,
    required this.targetBeat,
    required this.realDelta,
    required this.newCursorBeat,
    required this.errBeats,
    required this.docErrStaves,
    required this.rescued,
  });
}

class _RealReportSummary {
  final String reportName;
  final int durationMs;
  final int realDrags;
  final int realRawDrags;
  final int baseEvalDrags;
  final int simDrags;
  final int simBehindDrags;
  final int simAheadDrags;
  final double onScreenPct;
  final double medianBeatErr;
  final double p90BeatErr;
  final int bigFwdJumps;
  final int bigBwdJumps;
  final int pingPongs;
  final int finalCursor;
  final int oracleEndBeat;
  final List<String> simDragDetails;

  const _RealReportSummary({
    required this.reportName,
    required this.durationMs,
    required this.realDrags,
    required this.realRawDrags,
    required this.baseEvalDrags,
    required this.simDrags,
    required this.simBehindDrags,
    required this.simAheadDrags,
    required this.onScreenPct,
    required this.medianBeatErr,
    required this.p90BeatErr,
    required this.bigFwdJumps,
    required this.bigBwdJumps,
    required this.pingPongs,
    required this.finalCursor,
    required this.oracleEndBeat,
    required this.simDragDetails,
  });
}

List<ScoreBeatEvent> _parseTimeline(List<dynamic> raw) {
  return raw.map((item) {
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
}

double _docX(List<ScoreBeatEvent> tl, int idx) {
  final safe = idx.clamp(0, tl.length - 1);
  return tl[safe].segmentIndex + tl[safe].segmentFracX;
}

(double, double) _estimateScreenHalfWidths(
  List<ScoreBeatEvent> tl,
  List<Map<String, dynamic>> trace,
) {
  final lefts = <double>[];
  final rights = <double>[];
  for (final e in trace) {
    final vb = e['visibleBounds'] as List?;
    final cur = (e['prevEventIndex'] as num?)?.toInt();
    if (vb != null && vb.length == 2 && cur != null && cur >= 0 && cur < tl.length) {
      final cx = _docX(tl, cur);
      final lx = _docX(tl, (vb[0] as num).toInt());
      final rx = _docX(tl, (vb[1] as num).toInt());
      if (cx >= lx && rx >= cx) {
        lefts.add(cx - lx);
        rights.add(rx - cx);
      }
    }
  }
  if (lefts.isEmpty || rights.isEmpty) return (0.22, 0.56);
  lefts.sort();
  rights.sort();
  return (lefts[lefts.length ~/ 2], rights[rights.length ~/ 2]);
}

(int, int) _visibleBoundsForCursor(
  List<ScoreBeatEvent> tl,
  int cursor,
  double leftStaveFrac,
  double rightStaveFrac,
) {
  final cx = _docX(tl, cursor);
  var lo = cursor;
  var hi = cursor;
  while (lo > 0 && _docX(tl, lo - 1) >= cx - leftStaveFrac) {
    lo--;
  }
  while (hi + 1 < tl.length && _docX(tl, hi + 1) <= cx + rightStaveFrac) {
    hi++;
  }
  return (lo, hi);
}

List<_DetectedFrame> _runDetectorOnPcm(Uint8List pcmBytes) {
  const hopBytes = 1024 * 2;
  final detector = MidiNoteDetector();
  final out = <_DetectedFrame>[];
  for (var off = 0; off + hopBytes <= pcmBytes.length; off += hopBytes) {
    final timeMs = (((off + hopBytes) ~/ 2) * 1000) ~/ MidiNoteDetector.sampleRate;
    final chunk = Uint8List.sublistView(pcmBytes, off, off + hopBytes);
    final ev = detector.pushPcm16Bytes(chunk);
    if (ev != null) {
      out.add(_DetectedFrame(timeMs, ev));
    }
  }
  return out;
}

(int, int) _findAnchorInTrace({
  required List<Map<String, dynamic>> trace,
  required int initialIndex,
  required int atOrAfterMs,
  required int beforeMs,
}) {
  // Prefer the first matched step at or after atOrAfterMs (and before beforeMs).
  int fallbackBeat = initialIndex;
  for (final e in trace) {
    final tm = (e['timeMs'] as num).toInt();
    final nxt = (e['nextEventIndex'] as num?)?.toInt();
    if (tm <= atOrAfterMs && nxt != null) {
      fallbackBeat = nxt;
    }
    if (tm >= atOrAfterMs && tm <= beforeMs && nxt != null) {
      final tp = e['type'] as String? ?? '';
      if (tp == 'cursor_drag' || tp == 'manual_scroll' || tp == 'manual_sync' || tp == 'detected') {
        return (tm, nxt);
      }
    }
  }
  return (atOrAfterMs, fallbackBeat);
}

({int finalCursor}) _replayWindow({
  required List<ScoreBeatEvent> timeline,
  required List<_DetectedFrame> detectedStream,
  required int startMs,
  required int endMs,
  required int initialIndex,
  required bool limitVis,
  required double leftStaveFrac,
  required double rightStaveFrac,
}) {
  final follower = SequenceScoreFollower(timeline, initialIndex: initialIndex);
  final baseTime = DateTime.utc(2026, 1, 1);

  for (final df in detectedStream) {
    if (df.timeMs < startMs) continue;
    if (df.timeMs > endMs) break;
    final vis = _visibleBoundsForCursor(
      timeline,
      follower.currentIndex,
      leftStaveFrac,
      rightStaveFrac,
    );
    follower.processPlayedEvent(
      df.event,
      nowOverride: baseTime.add(Duration(milliseconds: df.timeMs)),
      limitRecoveryToVisible: limitVis,
      visibleBounds: vis,
    );
  }
  return (finalCursor: follower.currentIndex);
}

/// Build a baseline-lag-free, anchor-pinned offline reference trajectory
/// `List<(int timeMs, int beatIndex)>` by running a banded non-causal global DP
/// directly on the detected audio between consecutive human anchors
/// (`initialIndex`, every collapsed manual drag/scroll chain, and `finalBeat`).
///
/// Unlike copying the baseline trace (which falsely penalizes any new follower that
/// fixes a baseline lag!), non-causal DP looks at both past and future played notes
/// to find the exact beat the musician was playing at every timestamp.
List<(int timeMs, int beatIndex)> _buildAnchorPinnedOracle({
  required List<ScoreBeatEvent> timeline,
  required List<Map<String, dynamic>> trace,
  required List<_DetectedFrame> detectedStream,
  required int initialIndex,
  required int durationMs,
  required List<Map<String, dynamic>> rawDrags,
}) {
  // Raw recorded trajectory ONLY used to center the wide ±45-beat search band.
  final recordedPts = <(int timeMs, int beatIndex)>[(0, initialIndex)];
  for (final e in trace) {
    final nxt = (e['nextEventIndex'] as num?)?.toInt();
    if (nxt != null) {
      recordedPts.add(((e['timeMs'] as num).toInt(), nxt));
    }
  }
  final finalBeat = recordedPts.last.$2;
  if (recordedPts.last.$1 < durationMs) {
    recordedPts.add((durationMs, finalBeat));
  }

  int recordedAt(int timeMs) {
    var lo = 0;
    var hi = recordedPts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (recordedPts[mid].$1 <= timeMs) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return recordedPts[lo].$2;
  }

  // Collect manual interventions and collapse rapid chains (<= 4.5s apart) into a single
  // ground-truth pin at the beat where the musician actually resumed playing.
  // Ignore trailing manual_scroll after the last detected note (e.g., scrolling when stopping).
  final lastDetectedMs = detectedStream.isNotEmpty ? detectedStream.last.timeMs : 0;
  final rawPins = <(int startMs, int endMs, int beat)>[];
  for (final e in trace) {
    final tp = e['type'] as String? ?? '';
    final tm = (e['timeMs'] as num).toInt();
    final nxt = (e['nextEventIndex'] as num?)?.toInt();
    if (nxt == null) continue;
    if (tp == 'cursor_drag' || tp == 'manual_scroll' || tp == 'manual_sync') {
      if (tp == 'manual_scroll' && tm > lastDetectedMs) continue;
      final tStart = ((e['dragStartTimeMs'] ?? tm) as num).toInt();
      if (rawPins.isNotEmpty && tStart - rawPins.last.$2 <= 4500) {
        rawPins[rawPins.length - 1] = (rawPins.last.$1, tm, nxt);
      } else {
        rawPins.add((tStart, tm, nxt));
      }
    }
  }
  // Also ensure finalBeat reflects the last active playing beat (not a post-finish scroll).
  var effectiveFinalBeat = finalBeat;
  for (var i = trace.length - 1; i >= 0; i--) {
    final e = trace[i];
    final tp = e['type'] as String? ?? '';
    final nxt = (e['nextEventIndex'] as num?)?.toInt();
    final tm = (e['timeMs'] as num).toInt();
    if (nxt != null && (tp != 'manual_scroll' || tm <= lastDetectedMs)) {
      effectiveFinalBeat = nxt;
      break;
    }
  }

  // Segment endpoints: (segStartMs, segEndMs, startBeat, endBeat).
  final segments = <(int startMs, int endMs, int startBeat, int endBeat)>[];
  var prevMs = 0;
  var prevBeat = initialIndex;
  for (final pin in rawPins) {
    if (pin.$1 > prevMs + 200) {
      segments.add((prevMs, pin.$1, prevBeat, pin.$3));
    }
    prevMs = pin.$2;
    prevBeat = pin.$3;
  }
  if (durationMs > prevMs + 200) {
    segments.add((prevMs, durationMs, prevBeat, effectiveFinalBeat));
  }

  final out = <(int, int)>[(0, initialIndex)];
  for (final seg in segments) {
    final (segStartMs, segEndMs, startBeat, endBeat) = seg;
    final segEvents = detectedStream
        .where((df) => df.timeMs >= segStartMs && df.timeMs <= segEndMs)
        .toList(growable: false);
    final aligned = _alignBandedGlobalSegment(
      timeline: timeline,
      events: segEvents,
      startBeat: startBeat,
      endBeat: endBeat,
      startMs: segStartMs,
      endMs: segEndMs,
      centerBeatAt: recordedAt,
    );
    out.addAll(aligned);
    out.add((segEndMs, endBeat));
  }

  out.sort((a, b) => a.$1.compareTo(b.$1));
  return out;
}

/// Banded non-causal Viterbi DP aligning [events] between [startBeat] and [endBeat]
/// across a wide ±45-beat band around the recorded trajectory so baseline lags up to
/// 45 beats never corrupt the reference oracle.
List<(int, int)> _alignBandedGlobalSegment({
  required List<ScoreBeatEvent> timeline,
  required List<_DetectedFrame> events,
  required int startBeat,
  required int endBeat,
  required int startMs,
  required int endMs,
  required int Function(int timeMs) centerBeatAt,
}) {
  final nEv = events.length;
  if (nEv == 0) {
    return [(startMs, startBeat), (endMs, endBeat)];
  }
  final maxIdx = timeline.length - 1;
  const bandHalf = 45;
  const negInf = -1e9;

  final bandLo = Int32List(nEv);
  final bandLen = Int32List(nEv);
  final dp = List<Float64List>.filled(nEv, Float64List(0));
  final back = List<Int32List>.filled(nEv, Int32List(0));

  for (var t = 0; t < nEv; t++) {
    final c = centerBeatAt(events[t].timeMs).clamp(0, maxIdx);
    var lo = math.max(0, c - bandHalf);
    var hi = math.min(maxIdx, c + bandHalf);
    if (t == 0) {
      lo = math.min(lo, startBeat);
      hi = math.max(hi, startBeat);
    }
    if (t == nEv - 1) {
      lo = math.min(lo, endBeat);
      hi = math.max(hi, endBeat);
    }
    bandLo[t] = lo;
    final len = hi - lo + 1;
    bandLen[t] = len;
    dp[t] = Float64List(len)..fillRange(0, len, negInf);
    back[t] = Int32List(len);
  }

  for (var s = 0; s < bandLen[0]; s++) {
    final beat = bandLo[0] + s;
    final em = _oracleSim(events[0].event, timeline[beat]);
    dp[0][s] = em - 0.85 * (beat - startBeat).abs();
    back[0][s] = beat;
  }

  for (var t = 1; t < nEv; t++) {
    final lo = bandLo[t];
    final len = bandLen[t];
    final prevLo = bandLo[t - 1];
    final prevHi = prevLo + bandLen[t - 1] - 1;
    final prevDp = dp[t - 1];
    final curDp = dp[t];
    final curBack = back[t];
    final ev = events[t].event;
    final dt = events[t].timeMs - events[t - 1].timeMs;

    for (var s = 0; s < len; s++) {
      final beat = lo + s;
      final em = _oracleSim(ev, timeline[beat]);
      var best = negInf;
      var bestPrevBeat = beat;

      // Check transitions from prevBeat in [beat - 12 .. beat + 10]
      final pFrom = math.max(prevLo, beat - 12);
      final pTo = math.min(prevHi, beat + 10);
      for (var prevBeat = pFrom; prevBeat <= pTo; prevBeat++) {
        final prevVal = prevDp[prevBeat - prevLo];
        if (prevVal <= negInf / 2) continue;
        final step = beat - prevBeat;
        final double pen;
        if (step == 0) {
          pen = dt < 150 ? 0.05 : 0.32;
        } else if (step == 1) {
          pen = em > 0.0 ? 0.0 : 1.10;
        } else if (step == 2) {
          pen = em > 0.0 ? 0.65 : 2.10;
        } else if (step == 3) {
          pen = em > 0.0 ? 1.40 : 3.00;
        } else if (step == 4) {
          pen = em > 0.0 ? 2.15 : 3.90;
        } else if (step > 4) {
          pen = 2.60 + 0.40 * (step - 4) + (em > 0.0 ? 0.0 : 2.0);
        } else {
          // Backward retry: allow genuine musician restarts without jittering.
          pen = 3.80 + 0.50 * step.abs() + (em > 0.0 ? 0.0 : 2.0);
        }
        final cand = prevVal - pen + em;
        if (cand > best) {
          best = cand;
          bestPrevBeat = prevBeat;
        }
      }
      curDp[s] = best;
      curBack[s] = bestPrevBeat;
    }
  }

  // Pick best final state softly anchored to endBeat.
  var curBeat = endBeat;
  var bestFinal = negInf;
  final lastLo = bandLo[nEv - 1];
  for (var s = 0; s < bandLen[nEv - 1]; s++) {
    final beat = lastLo + s;
    final score = dp[nEv - 1][s] - 1.50 * (beat - endBeat).abs();
    if (score > bestFinal) {
      bestFinal = score;
      curBeat = beat;
    }
  }

  final path = List<int>.filled(nEv, endBeat);
  for (var t = nEv - 1; t >= 0; t--) {
    path[t] = curBeat;
    final idx = curBeat - bandLo[t];
    if (idx >= 0 && idx < bandLen[t]) {
      curBeat = back[t][idx];
    }
  }

  return [
    for (var t = 0; t < nEv; t++) (events[t].timeMs, path[t]),
  ];
}

double _oracleSim(DetectedPlayedEvent played, ScoreBeatEvent score) {
  final base = SequenceScoreFollower.eventSimilarity(played, score);
  if (base >= 0.70) return base;
  // Also tolerate unmarked 8va (+12) in the high register for offline ground-truth alignment.
  final octUp = SequenceScoreFollower.eventSimilarity(played, score, octaveShiftSemis: 12);
  if (octUp > base && octUp >= 0.85) return octUp * 0.90;
  return base;
}

_RealReportSummary _runClosedLoopSimulation({
  required String reportName,
  required List<ScoreBeatEvent> timeline,
  required List<_DetectedFrame> detectedStream,
  required List<(int timeMs, int beatIndex)> oraclePoints,
  required int initialIndex,
  required int durationMs,
  required bool limitVis,
  required double leftStaveFrac,
  required double rightStaveFrac,
  required int realDragCount,
  required int realRawDragCount,
  required List<Map<String, dynamic>> trace,
}) {
  int oracleAt(int timeMs) {
    var lo = 0;
    var hi = oraclePoints.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (oraclePoints[mid].$1 <= timeMs) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return oraclePoints[lo].$2;
  }

  // Evaluate the recorded baseline trace against the EXACT SAME oracle for an apples-to-apples
  // BaseD comparison (counting sustained off-screen / lag episodes in the original app).
  final basePts = <(int, int)>[(0, initialIndex)];
  for (final e in trace) {
    final nxt = (e['nextEventIndex'] as num?)?.toInt();
    if (nxt != null) basePts.add(((e['timeMs'] as num).toInt(), nxt));
  }
  int baseAt(int timeMs) {
    var lo = 0;
    var hi = basePts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (basePts[mid].$1 <= timeMs) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return basePts[lo].$2;
  }

  int baseEvalDrags = 0;
  {
    int lastBDrag = -10000;
    int? bBeh;
    int? bAh;
    for (var t = 0; t <= durationMs; t += 100) {
      final truth = oracleAt(t);
      final cur = baseAt(t);
      final beatDiff = truth - cur;
      final staveDiff = _docX(timeline, truth) - _docX(timeline, cur);
      final beh = beatDiff >= 4 &&
          (staveDiff >= rightStaveFrac * 0.85 ||
              (beatDiff >= 11 && staveDiff >= rightStaveFrac * 0.45));
      final ah = beatDiff <= -4 &&
          (staveDiff <= -leftStaveFrac * 0.80 ||
              (beatDiff <= -8 && staveDiff <= -leftStaveFrac * 0.40));
      bBeh = beh ? (bBeh ?? t) : null;
      bAh = ah ? (bAh ?? t) : null;
      if (t - lastBDrag >= 3500) {
        if ((bBeh != null && t - bBeh >= 2200) || (bAh != null && t - bAh >= 1800)) {
          baseEvalDrags++;
          lastBDrag = t;
          bBeh = null;
          bAh = null;
        }
      }
    }
  }

  final traceReport = Platform.environment['TRACE_REPORT'] ?? '';
  final traceFromMs = int.tryParse(Platform.environment['TRACE_FROM_MS'] ?? '') ?? -1;
  final traceToMs = int.tryParse(Platform.environment['TRACE_TO_MS'] ?? '') ?? -1;
  final doTrace = traceReport.isNotEmpty && reportName.contains(traceReport);

  final follower = SequenceScoreFollower(timeline, initialIndex: initialIndex);
  final baseTime = DateTime.utc(2026, 1, 1);

  int simDrags = 0;
  int simBehindDrags = 0;
  int simAheadDrags = 0;
  int lastDragMs = -10000;
  int? behindSinceMs;
  int? aheadSinceMs;

  int bigFwdJumps = 0;
  int bigBwdJumps = 0;
  int pingPongs = 0;
  final recentMoves = <(int timeMs, int delta)>[];
  final simDragDetails = <String>[];

  final beatErrors = <double>[];
  int totalSamples = 0;
  int onScreenSamples = 0;

  var evCursor = 0;
  for (var t = 0; t <= durationMs; t += 100) {
    while (evCursor < detectedStream.length && detectedStream[evCursor].timeMs <= t) {
      final df = detectedStream[evCursor++];
      final prev = follower.currentIndex;
      final vis = _visibleBoundsForCursor(timeline, prev, leftStaveFrac, rightStaveFrac);
      final matched = follower.processPlayedEvent(
        df.event,
        nowOverride: baseTime.add(Duration(milliseconds: df.timeMs)),
        limitRecoveryToVisible: limitVis,
        visibleBounds: vis,
      );
      if (doTrace && df.timeMs >= traceFromMs && df.timeMs <= traceToMs) {
        final oBeat = oracleAt(df.timeMs);
        // ignore: avoid_print
        print(
          '  [TRACE ${(df.timeMs / 1000).toStringAsFixed(2)}s] '
          '$prev->${matched?.index} (oracle=$oBeat, uniq=${follower.localUniquenessAt(follower.currentIndex).toStringAsFixed(2)}) '
          'det=${df.event.newMidiNotes.toList()..sort()} '
          'best=${follower.lastBestCandidateIndex}(${follower.lastBestCandidateSim.toStringAsFixed(2)}) '
          'curSim=${follower.lastCurrentIndexSim.toStringAsFixed(2)}',
        );
      }
      if (matched != null) {
        final d = matched.index - prev;
        if (d >= 5) bigFwdJumps++;
        if (d <= -2) bigBwdJumps++;
        if (d != 0) {
          if (recentMoves.isNotEmpty) {
            final (pt, pd) = recentMoves.last;
            if (df.timeMs - pt <= 2000 && ((pd >= 3 && d <= -2) || (pd <= -2 && d >= 3))) {
              pingPongs++;
            }
          }
          recentMoves.add((df.timeMs, d));
        }
      }
    }

    final truth = oracleAt(t);
    final cur = follower.currentIndex;
    final beatDiff = truth - cur; // >0 means cursor is BEHIND truth; <0 means cursor is AHEAD
    final staveDiff = _docX(timeline, truth) - _docX(timeline, cur);

    totalSamples++;
    beatErrors.add(beatDiff.abs().toDouble());

    final isOnScreen =
        staveDiff >= -leftStaveFrac * 0.85 && staveDiff <= rightStaveFrac * 0.90;
    if (isOnScreen) onScreenSamples++;

    // Detect sustained behind / off-right-edge condition (user forced to drag forward).
    // Being off by <=3 beats is harmless as long as the user can still read ahead.
    final tooFarBehind = beatDiff >= 4 &&
        (staveDiff >= rightStaveFrac * 0.85 ||
            (beatDiff >= 11 && staveDiff >= rightStaveFrac * 0.45));
    // Detect sustained ahead / off-left-edge condition (user forced to drag backward).
    // Being off by <=3 beats is harmless; only trigger when current music actually nears/leaves left edge.
    final tooFarAhead = beatDiff <= -4 &&
        (staveDiff <= -leftStaveFrac * 0.80 ||
            (beatDiff <= -8 && staveDiff <= -leftStaveFrac * 0.40));

    if (tooFarBehind) {
      behindSinceMs ??= t;
    } else {
      behindSinceMs = null;
    }
    if (tooFarAhead) {
      aheadSinceMs ??= t;
    } else {
      aheadSinceMs = null;
    }

    if (t - lastDragMs >= 3500) {
      if (behindSinceMs != null && t - behindSinceMs >= 2200) {
        simDrags++;
        simBehindDrags++;
        lastDragMs = t;
        behindSinceMs = null;
        aheadSinceMs = null;
        simDragDetails.add('${_fmtMs(t)} BEHIND $cur->$truth (+${truth - cur})');
        follower.syncToIndex(truth);
      } else if (aheadSinceMs != null && t - aheadSinceMs >= 1800) {
        simDrags++;
        simAheadDrags++;
        lastDragMs = t;
        behindSinceMs = null;
        aheadSinceMs = null;
        simDragDetails.add('${_fmtMs(t)} AHEAD $cur->$truth (${truth - cur})');
        follower.syncToIndex(truth);
      }
    }
  }

  beatErrors.sort();
  final medErr = beatErrors.isEmpty ? 0.0 : beatErrors[beatErrors.length ~/ 2];
  final p90Err = beatErrors.isEmpty
      ? 0.0
      : beatErrors[(beatErrors.length * 0.90).floor().clamp(0, beatErrors.length - 1)];

  return _RealReportSummary(
    reportName: reportName,
    durationMs: durationMs,
    realDrags: realDragCount,
    realRawDrags: realRawDragCount,
    baseEvalDrags: baseEvalDrags,
    simDrags: simDrags,
    simBehindDrags: simBehindDrags,
    simAheadDrags: simAheadDrags,
    onScreenPct: totalSamples > 0 ? 100.0 * onScreenSamples / totalSamples : 100.0,
    medianBeatErr: medErr,
    p90BeatErr: p90Err,
    bigFwdJumps: bigFwdJumps,
    bigBwdJumps: bigBwdJumps,
    pingPongs: pingPongs,
    finalCursor: follower.currentIndex,
    oracleEndBeat: oraclePoints.last.$2,
    simDragDetails: simDragDetails,
  );
}

String _fmtMs(int ms) {
  final totalSec = ms ~/ 1000;
  final m = totalSec ~/ 60;
  final s = totalSec % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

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

void _printRealReport(
  List<_RealReportSummary> summaries,
  List<_DragRescueResult> dragChecks,
) {
  // ignore: avoid_print
  print('\n==================== REAL RECORDINGS CLOSED-LOOP REPLAY ====================');
  // ignore: avoid_print
  print(
    '${'Report'.padRight(25)} | Dur   | RealD | BaseD | SimD(B/A) | OnScr% | MedE | P90E | FwdJ | BwdJ | PP | End/True',
  );
  // ignore: avoid_print
  print(
    '--------------------------+-------+-------+-------+-----------+--------+------+------+------+------+----+----------',
  );

  int totReal = 0;
  int totBase = 0;
  int totSim = 0;
  int totBehind = 0;
  int totAhead = 0;
  int totBwd = 0;
  int totPP = 0;

  for (final s in summaries) {
    totReal += s.realDrags;
    totBase += s.baseEvalDrags;
    totSim += s.simDrags;
    totBehind += s.simBehindDrags;
    totAhead += s.simAheadDrags;
    totBwd += s.bigBwdJumps;
    totPP += s.pingPongs;
    final durStr = _fmtMs(s.durationMs).padLeft(5);
    final simStr = '${s.simDrags}(${s.simBehindDrags}/${s.simAheadDrags})'.padLeft(9);
    // ignore: avoid_print
    print(
      '${s.reportName.padRight(25)} | '
      '$durStr | '
      '${s.realDrags.toString().padLeft(5)} | '
      '${s.baseEvalDrags.toString().padLeft(5)} | '
      '$simStr | '
      '${s.onScreenPct.toStringAsFixed(1).padLeft(5)}% | '
      '${s.medianBeatErr.toStringAsFixed(1).padLeft(4)} | '
      '${s.p90BeatErr.toStringAsFixed(1).padLeft(4)} | '
      '${s.bigFwdJumps.toString().padLeft(4)} | '
      '${s.bigBwdJumps.toString().padLeft(4)} | '
      '${s.pingPongs.toString().padLeft(2)} | '
      '${s.finalCursor}/${s.oracleEndBeat}',
    );
    if (s.simDragDetails.isNotEmpty) {
      // ignore: avoid_print
      print('    Sim drags: ${s.simDragDetails.join(' | ')}');
    }
  }
  // ignore: avoid_print
  print(
    '--------------------------+-------+-------+-------+-----------+--------+------+------+------+------+----+----------',
  );
  // ignore: avoid_print
  print(
    'TOTALS: realSigDrags=$totReal | baseEvalDrags=$totBase | simDrags=$totSim (behind=$totBehind, ahead=$totAhead) | '
    'bwdJumps=$totBwd | pingPongs=$totPP',
  );

  final rescued = dragChecks.where((d) => d.rescued).length;
  // ignore: avoid_print
  print(
    '\n============= DIRECT GROUND-TRUTH DRAG RESCUE ($rescued / ${dragChecks.length} RESCUED) =============',
  );
  for (final d in dragChecks) {
    final tag = d.rescued ? 'RESCUED' : 'MISSED ';
    // ignore: avoid_print
    print(
      '  [$tag] ${d.reportName.padRight(23)} #${d.dragNumber} @${_fmtMs(d.timeMs)} '
      'base=${d.baselineStuckBeat}->true=${d.targetBeat}(${d.realDelta >= 0 ? '+' : ''}${d.realDelta}) | '
      'new=${d.newCursorBeat} (err=${d.errBeats >= 0 ? '+' : ''}${d.errBeats} beats, ${d.docErrStaves.toStringAsFixed(2)} stv)',
    );
  }
}
