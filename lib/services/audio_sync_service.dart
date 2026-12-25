import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/practice_section.dart';
import '../rendering/stave_strip_framing.dart';
import 'music_follow_service.dart';

enum AudioSyncState { idle, analyzing, ready, playing, paused, error }

/// One synchronized anchor mapping an audio timestamp [timeMs] to a score [eventIndex].
class AudioSyncKeyframe {
  final int timeMs;
  final int eventIndex;

  const AudioSyncKeyframe({
    required this.timeMs,
    required this.eventIndex,
  });
}

/// Pure-Dart offline audio-to-score aligner for imported audio recordings (safe to run
/// inside a background Isolate).
///
/// Uses a 2-stage coarse-to-fine, jump-aware Viterbi/DTW aligner combining:
/// - Automatic global piano tuning estimation (±40 cents),
/// - Adaptive silence & broadband concert-applause rejection (RMS + spectral tonality),
/// - Full-range (`C1–C8`) log-compressed chroma + positive-flux onset chroma + low-register bass chroma,
/// - Stage 1 global jump-capable coarse Viterbi (automatically detects unrolled repeats,
///   1st/2nd endings, skips, and large tempo shifts),
/// - Stage 2 fine event-resolution banded Viterbi for exact beat timing.
///
/// Completely decoupled from live microphone tracking ([MidiNoteDetector] / [SequenceScoreFollower]).
class AudioScoreAligner {
  static const int hopSamples = 2048; // ~92.9 ms fine frame hop
  static const int fftSize = 4096; // ~185.8 ms Hann window (5.38 Hz/bin)
  static const int sampleRate = MidiNoteDetector.sampleRate; // 22050 Hz

  /// Align raw 22050 Hz 16-bit mono little-endian PCM bytes to [timeline].
  static List<AudioSyncKeyframe> alignPcmBytesToScore(
    Uint8List pcmBytes,
    List<ScoreBeatEvent> timeline,
    int durationMs,
  ) {
    if (timeline.isEmpty) return const [];
    final safeDuration = math.max(500, durationMs);
    final nEv = timeline.length;
    if (nEv == 1) {
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: 0),
      ];
    }

    final audio = _OfflineAudioFeatures.extract(pcmBytes, safeDuration);
    if (audio.frameCount < 2 || audio.firstActiveFrame > audio.lastActiveFrame) {
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: nEv - 1),
      ];
    }

    final score = _ScoreAlignFeatures.build(timeline);

    // Stage 1: Coarse global jump-aware Viterbi across the active piano span.
    final activeStart = audio.firstActiveFrame;
    final activeEnd = audio.lastActiveFrame;
    final activeFineCount = activeEnd - activeStart + 1;
    final int coarseAudioPool = activeFineCount >= 180 ? 3 : (activeFineCount >= 60 ? 2 : 1);
    final int tCoarse = (activeFineCount + coarseAudioPool - 1) ~/ coarseAudioPool;
    final int scoreStride = math.max(1, (nEv / 400.0).ceil());
    final int nCoarse = (nEv + scoreStride - 1) ~/ scoreStride;

    final coarseSegments = _runCoarseJumpViterbi(
      audio: audio,
      score: score,
      activeStart: activeStart,
      activeEnd: activeEnd,
      coarseAudioPool: coarseAudioPool,
      tCoarse: tCoarse,
      scoreStride: scoreStride,
      nCoarse: nCoarse,
    );

    if (coarseSegments.isEmpty) {
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: nEv - 1),
      ];
    }

    // Stage 2: Fine event-resolution banded Viterbi along each monotonic segment.
    final keyframes = <AudioSyncKeyframe>[];
    for (var sIdx = 0; sIdx < coarseSegments.length; sIdx++) {
      final seg = coarseSegments[sIdx];
      final isFirstSeg = sIdx == 0;
      final isLastSeg = sIdx == coarseSegments.length - 1;
      final fineKfs = _runFineBandedViterbi(
        audio: audio,
        score: score,
        seg: seg,
        scoreStride: scoreStride,
        nCoarse: nCoarse,
        isFirstSeg: isFirstSeg,
        isLastSeg: isLastSeg,
        safeDuration: safeDuration,
      );
      if (fineKfs.isEmpty) continue;

      if (keyframes.isEmpty) {
        if (fineKfs.first.timeMs > 0) {
          keyframes.add(AudioSyncKeyframe(timeMs: 0, eventIndex: fineKfs.first.eventIndex));
        }
        keyframes.addAll(fineKfs);
      } else {
        // Stitch across a genuine structural repeat / skip jump with a crisp 1 ms snap.
        final prevEndMs = keyframes.last.timeMs;
        final jumpStartMs = math.max(prevEndMs + 1, fineKfs.first.timeMs);
        if (jumpStartMs > prevEndMs + 1) {
          keyframes.add(
            AudioSyncKeyframe(
              timeMs: jumpStartMs - 1,
              eventIndex: keyframes.last.eventIndex,
            ),
          );
        }
        for (final kf in fineKfs) {
          final t = math.max(keyframes.last.timeMs + 1, kf.timeMs).clamp(0, safeDuration);
          if (t > keyframes.last.timeMs) {
            keyframes.add(AudioSyncKeyframe(timeMs: t, eventIndex: kf.eventIndex));
          }
        }
      }
    }

    if (keyframes.isEmpty) {
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: nEv - 1),
      ];
    }

    if (keyframes.last.timeMs < safeDuration) {
      keyframes.add(
        AudioSyncKeyframe(
          timeMs: safeDuration,
          eventIndex: keyframes.last.eventIndex,
        ),
      );
    }
    return keyframes;
  }

  /// Stage 1: Global jump-aware coarse Viterbi that discovers repeats, 1st/2nd endings,
  /// skips, and global tempo curves in O(T_c * N_c).
  static List<_CoarseAlignSegment> _runCoarseJumpViterbi({
    required _OfflineAudioFeatures audio,
    required _ScoreAlignFeatures score,
    required int activeStart,
    required int activeEnd,
    required int coarseAudioPool,
    required int tCoarse,
    required int scoreStride,
    required int nCoarse,
  }) {
    if (tCoarse <= 0 || nCoarse <= 0) return const [];

    // Pool coarse audio features
    final cChroma = Float64List(tCoarse * 12);
    final cOnset = Float64List(tCoarse * 12);
    final cBass = Float64List(tCoarse * 12);
    final cPianoW = Float64List(tCoarse);
    final cOnsetW = Float64List(tCoarse);
    final cBassW = Float64List(tCoarse);
    double activeCoarseSum = 0.0;

    for (var tc = 0; tc < tCoarse; tc++) {
      final f0 = activeStart + tc * coarseAudioPool;
      final f1 = math.min(activeEnd + 1, f0 + coarseAudioPool);
      final cnt = math.max(1, f1 - f0);
      double pwSum = 0.0;
      double owSum = 0.0;
      double bwSum = 0.0;
      final base = tc * 12;
      for (var f = f0; f < f1; f++) {
        final fb = f * 12;
        final pw = audio.pianoWeight[f];
        final ow = audio.onsetWeight[f];
        final bw = audio.bassWeight[f];
        pwSum += pw;
        owSum += ow;
        bwSum += bw;
        for (var k = 0; k < 12; k++) {
          cChroma[base + k] += audio.chroma[fb + k] * (0.25 + 0.75 * pw);
          cOnset[base + k] += audio.onsetChroma[fb + k] * (0.2 + 0.8 * ow);
          cBass[base + k] += audio.bassChroma[fb + k] * (0.2 + 0.8 * bw);
        }
      }
      _l2NormalizeSlice(cChroma, base);
      _l2NormalizeSlice(cOnset, base);
      _l2NormalizeSlice(cBass, base);
      cPianoW[tc] = (pwSum / cnt).clamp(0.0, 1.0);
      cOnsetW[tc] = (owSum / cnt).clamp(0.0, 1.0);
      cBassW[tc] = (bwSum / cnt).clamp(0.0, 1.0);
      activeCoarseSum += cPianoW[tc];
    }

    // Pool coarse score features
    final sChroma = Float64List(nCoarse * 12);
    final sOnset = Float64List(nCoarse * 12);
    final sBass = Float64List(nCoarse * 12);
    final sBassW = Float64List(nCoarse);
    for (var b = 0; b < nCoarse; b++) {
      final e0 = b * scoreStride;
      final e1 = math.min(score.count, e0 + scoreStride);
      final base = b * 12;
      double bwSum = 0.0;
      for (var e = e0; e < e1; e++) {
        final eb = e * 12;
        bwSum += score.bassWeight[e];
        for (var k = 0; k < 12; k++) {
          sChroma[base + k] += score.sustainChroma[eb + k];
          sOnset[base + k] += score.onsetChroma[eb + k];
          sBass[base + k] += score.bassChroma[eb + k];
        }
      }
      _l2NormalizeSlice(sChroma, base);
      _l2NormalizeSlice(sOnset, base);
      _l2NormalizeSlice(sBass, base);
      sBassW[b] = bwSum > 0.0 ? 1.0 : 0.0;
    }

    final avgBinsPerFrame = nCoarse / math.max(1.0, activeCoarseSum);
    final int maxLocalStep = (avgBinsPerFrame * 4.5).ceil().clamp(5, 10);
    final double eStep = avgBinsPerFrame.clamp(0.15, 2.5);

    // Only allow structural repeat/skip jumps on real-length pieces (>= 35s active & >= 60 events)
    final double activeDurationSec = (activeEnd - activeStart + 1) * hopSamples / sampleRate;
    final bool allowJumps = activeDurationSec >= 35.0 && score.count >= 60 && nCoarse >= 30;
    final int minRepeatJumpBins = math.max(6, (nCoarse * 0.04).round());
    final int maxForwardSkipBins = math.max(maxLocalStep + 4, (nCoarse * 0.10).round());
    const double repeatJumpPenalty = 34.0;
    const double skipJumpPenalty = 38.0;

    var prevDp = Float64List(nCoarse);
    var currDp = Float64List(nCoarse);
    final rawSim = Float64List(nCoarse);
    final emit = Float64List(nCoarse);
    final backPtr = Int16List(tCoarse * nCoarse);

    void computeEmission(int tc) {
      final ab = tc * 12;
      final pw = cPianoW[tc];
      if (pw < 0.05) {
        emit.fillRange(0, nCoarse, 0.0);
        return;
      }
      final ow = cOnsetW[tc];
      final bw = cBassW[tc];
      double sum = 0.0;
      double sumSq = 0.0;
      for (var b = 0; b < nCoarse; b++) {
        final sb = b * 12;
        double dFull = 0.0;
        double dOnset = 0.0;
        double dBass = 0.0;
        for (var k = 0; k < 12; k++) {
          dFull += cChroma[ab + k] * sChroma[sb + k];
          dOnset += cOnset[ab + k] * sOnset[sb + k];
          dBass += cBass[ab + k] * sBass[sb + k];
        }
        final wOn = 0.24 * ow;
        final wBa = 0.16 * bw * sBassW[b];
        final wTot = 0.60 + wOn + wBa;
        final s = (0.60 * dFull + wOn * dOnset + wBa * dBass) / wTot;
        rawSim[b] = s;
        sum += s;
        sumSq += s * s;
      }
      final mean = sum / nCoarse;
      final variance = math.max(0.0, (sumSq / nCoarse) - mean * mean);
      final std = math.max(0.075, math.sqrt(variance));
      for (var b = 0; b < nCoarse; b++) {
        final z = ((rawSim[b] - mean) / std).clamp(-2.5, 3.8);
        emit[b] = pw * z;
      }
    }

    // Initialize t = 0 anchored tightly to the opening of the score so identical
    // recapitulation harmonies later in the piece never hijack frame 0.
    computeEmission(0);
    for (var b = 0; b < nCoarse; b++) {
      final startPen = b <= 3 ? 0.8 * b : (40.0 + 0.5 * b);
      prevDp[b] = emit[b] - startPen;
      backPtr[b] = b;
    }

    // Precompute active-music local step costs (free for normal rubato, quadratic for supersonic sprints)
    final activeStepCost = Float64List(maxLocalStep + 1);
    activeStepCost[0] = -0.04;
    activeStepCost[1] = 0.0;
    final double freeFastCutoff = math.max(1.6, eStep * 1.8);
    for (var step = 2; step <= maxLocalStep; step++) {
      final excess = math.max(0.0, step - freeFastCutoff);
      activeStepCost[step] = -0.22 * excess - 0.08 * excess * excess;
    }

    for (var tc = 1; tc < tCoarse; tc++) {
      computeEmission(tc);
      final pw = cPianoW[tc];
      final isSilent = pw < 0.25;

      // Global best previous state for O(1) structural jump evaluation
      double bestPrevVal = -1e18;
      int bestPrevIdx = 0;
      for (var k = 0; k < nCoarse; k++) {
        if (prevDp[k] > bestPrevVal) {
          bestPrevVal = prevDp[k];
          bestPrevIdx = k;
        }
      }

      final rowOff = tc * nCoarse;
      final canJump = allowJumps && !isSilent && pw >= 0.30;

      for (var b = 0; b < nCoarse; b++) {
        double bestScore = -1e18;
        int bestFrom = b;

        final maxStepHere = math.min(maxLocalStep, b);
        for (var step = 0; step <= maxStepHere; step++) {
          final prev = b - step;
          final trans = isSilent
              ? (step == 0 ? 0.0 : -0.45 * step)
              : activeStepCost[step];
          final cand = prevDp[prev] + trans;
          if (cand > bestScore) {
            bestScore = cand;
            bestFrom = prev;
          }
        }

        if (canJump) {
          final delta = b - bestPrevIdx;
          if (delta < -minRepeatJumpBins) {
            // Only allow backward repeat jumps if enough time remains to plausibly finish the score.
            final remFrames = tCoarse - 1 - tc;
            final remBinsToEnd = (nCoarse - 1) - b;
            if (remFrames * maxLocalStep >= remBinsToEnd) {
              final jumpCand = bestPrevVal - repeatJumpPenalty;
              if (jumpCand > bestScore) {
                bestScore = jumpCand;
                bestFrom = bestPrevIdx;
              }
            }
          } else if (delta > maxLocalStep && delta <= maxForwardSkipBins) {
            // Short forward skips only (e.g. jumping over a 1st ending into a 2nd ending).
            final jumpCand = bestPrevVal - skipJumpPenalty;
            if (jumpCand > bestScore) {
              bestScore = jumpCand;
              bestFrom = bestPrevIdx;
            }
          }
        }

        currDp[b] = bestScore + emit[b];
        backPtr[rowOff + b] = bestFrom;
      }

      final tmp = prevDp;
      prevDp = currDp;
      currDp = tmp;
    }

    // Termination anchored to the end of the score so ABA / coda quotations never
    // abandon the closing staves to jump backward into an earlier statement.
    double bestEndScore = -1e18;
    int endBin = nCoarse - 1;
    for (var b = 0; b < nCoarse; b++) {
      final distEnd = (nCoarse - 1) - b;
      final endPen = distEnd <= 3 ? 0.5 * distEnd : math.min(80.0, 2.0 * distEnd);
      final cand = prevDp[b] - endPen;
      if (cand > bestEndScore) {
        bestEndScore = cand;
        endBin = b;
      }
    }

    // Backtrack coarse path
    final coarsePath = Int32List(tCoarse);
    coarsePath[tCoarse - 1] = endBin;
    for (var tc = tCoarse - 1; tc > 0; tc--) {
      coarsePath[tc - 1] = backPtr[tc * nCoarse + coarsePath[tc]];
    }

    // Split into monotonic segments at any structural jump
    final rawSegs = <({int cStart, int cEnd})>[];
    int segStart = 0;
    for (var tc = 1; tc < tCoarse; tc++) {
      final delta = coarsePath[tc] - coarsePath[tc - 1];
      if (delta < 0 || delta > maxLocalStep) {
        rawSegs.add((cStart: segStart, cEnd: tc - 1));
        segStart = tc;
      }
    }
    rawSegs.add((cStart: segStart, cEnd: tCoarse - 1));

    // Discard tiny micro-glitch segments (< 8 coarse frames ~ 2.2s) if adjacent to real segments
    final filteredSegs = <({int cStart, int cEnd})>[];
    for (final s in rawSegs) {
      final len = s.cEnd - s.cStart + 1;
      if (len < 8 && rawSegs.length > 1) {
        continue;
      }
      filteredSegs.add(s);
    }
    final useSegs = filteredSegs.isNotEmpty ? filteredSegs : rawSegs;

    final out = <_CoarseAlignSegment>[];
    for (final s in useSegs) {
      final fStart = activeStart + s.cStart * coarseAudioPool;
      final fEnd = math.min(activeEnd, activeStart + (s.cEnd + 1) * coarseAudioPool - 1);
      if (fEnd < fStart) continue;
      final bins = Int32List(s.cEnd - s.cStart + 1);
      for (var i = 0; i < bins.length; i++) {
        bins[i] = coarsePath[s.cStart + i];
      }
      out.add(
        _CoarseAlignSegment(
          fineStart: fStart,
          fineEnd: fEnd,
          coarseAudioPool: coarseAudioPool,
          coarseBins: bins,
        ),
      );
    }
    return out;
  }

  /// Stage 2: Fine event-resolution banded Viterbi along one monotonic coarse segment.
  static List<AudioSyncKeyframe> _runFineBandedViterbi({
    required _OfflineAudioFeatures audio,
    required _ScoreAlignFeatures score,
    required _CoarseAlignSegment seg,
    required int scoreStride,
    required int nCoarse,
    required bool isFirstSeg,
    required bool isLastSeg,
    required int safeDuration,
  }) {
    final nEv = score.count;
    final tLen = seg.fineEnd - seg.fineStart + 1;
    if (tLen <= 0 || nEv <= 0) return const [];

    final halfBand = math.max(36, scoreStride * 6);
    final firstBin = seg.coarseBins.first;
    final lastBin = seg.coarseBins.last;

    final int segMinEv = (isFirstSeg && firstBin <= 2)
        ? 0
        : math.max(0, firstBin * scoreStride - halfBand);
    final int segMaxEv = (isLastSeg && lastBin >= nCoarse - 3)
        ? nEv - 1
        : math.min(nEv - 1, (lastBin + 1) * scoreStride + halfBand);

    // Precompute global sample event indices for stable whole-score Z-score normalization
    final int nSample = math.min(36, nEv);
    final sampleEvs = Int32List(nSample);
    for (var i = 0; i < nSample; i++) {
      sampleEvs[i] = nSample == 1 ? 0 : ((i * (nEv - 1)) ~/ (nSample - 1));
    }

    // Per-frame corridor bounds `[bandLo[t], bandHi[t]]`
    final bandLo = Int32List(tLen);
    final bandHi = Int32List(tLen);
    final rowOffset = Int32List(tLen);
    int totalStates = 0;

    final double avgEvPerFine =
        math.max(1, segMaxEv - segMinEv) / math.max(1.0, tLen.toDouble());
    final int maxFineStep = (avgEvPerFine * 6.0).ceil().clamp(6, 16);

    for (var t = 0; t < tLen; t++) {
      final cPos = t / math.max(1, seg.coarseAudioPool);
      final c0 = cPos.floor().clamp(0, seg.coarseBins.length - 1);
      final c1 = math.min(seg.coarseBins.length - 1, c0 + 1);
      final frac = (cPos - c0).clamp(0.0, 1.0);
      final binF = seg.coarseBins[c0] * (1.0 - frac) + seg.coarseBins[c1] * frac;
      final centerEv = (binF * scoreStride + scoreStride * 0.5).round();
      var lo = (centerEv - halfBand).clamp(segMinEv, segMaxEv);
      var hi = (centerEv + halfBand).clamp(lo, segMaxEv);
      // Ensure corridor overlaps previous frame's corridor so DP always has valid paths
      if (t > 0) {
        if (lo > bandHi[t - 1]) lo = bandHi[t - 1];
        if (hi < bandLo[t - 1]) hi = bandLo[t - 1];
      }
      bandLo[t] = lo;
      bandHi[t] = hi;
      rowOffset[t] = totalStates;
      totalStates += (hi - lo + 1);
    }

    final backPtr = Int32List(totalStates);
    var prevDp = Float64List(bandHi[0] - bandLo[0] + 1);

    // Precompute active fine step costs
    final activeStepCost = Float64List(maxFineStep + 1);
    activeStepCost[0] = -0.04;
    activeStepCost[1] = 0.0;
    final double freeFastFine = math.max(1.5, avgEvPerFine * 1.5);
    for (var step = 2; step <= maxFineStep; step++) {
      final excess = math.max(0.0, step - freeFastFine);
      activeStepCost[step] = -0.08 * excess;
    }

    double frameEventRawSim(int f, int e) {
      final ab = f * 12;
      final sb = e * 12;
      double dFull = 0.0;
      double dOnset = 0.0;
      double dBass = 0.0;
      for (var k = 0; k < 12; k++) {
        dFull += audio.chroma[ab + k] * score.sustainChroma[sb + k];
        dOnset += audio.onsetChroma[ab + k] * score.onsetChroma[sb + k];
        dBass += audio.bassChroma[ab + k] * score.bassChroma[sb + k];
      }
      final wOn = 0.28 * audio.onsetWeight[f];
      final wBa = 0.16 * audio.bassWeight[f] * score.bassWeight[e];
      final wTot = 0.56 + wOn + wBa;
      return (0.56 * dFull + wOn * dOnset + wBa * dBass) / wTot;
    }

    (double mean, double std) frameNormStats(int f) {
      double sum = 0.0;
      double sumSq = 0.0;
      for (var i = 0; i < nSample; i++) {
        final s = frameEventRawSim(f, sampleEvs[i]);
        sum += s;
        sumSq += s * s;
      }
      final mean = sum / nSample;
      final variance = math.max(0.0, (sumSq / nSample) - mean * mean);
      return (mean, math.max(0.075, math.sqrt(variance)));
    }

    // Initialize t = 0
    {
      final f0 = seg.fineStart;
      final pw = audio.pianoWeight[f0];
      final stats = pw >= 0.05 ? frameNormStats(f0) : (0.0, 1.0);
      final lo0 = bandLo[0];
      final hi0 = bandHi[0];
      final targetStart = isFirstSeg && firstBin <= 2 ? 0 : firstBin * scoreStride;
      for (var e = lo0; e <= hi0; e++) {
        final em = pw < 0.05
            ? 0.0
            : pw * ((frameEventRawSim(f0, e) - stats.$1) / stats.$2).clamp(-2.5, 3.8);
        final startPen = math.min(10.0, 0.35 * (e - targetStart).abs());
        prevDp[e - lo0] = em - startPen;
        backPtr[e - lo0] = e;
      }
    }

    // Forward pass
    for (var t = 1; t < tLen; t++) {
      final f = seg.fineStart + t;
      final pw = audio.pianoWeight[f];
      final isSilent = pw < 0.25;
      final stats = pw >= 0.05 ? frameNormStats(f) : (0.0, 1.0);

      final lo = bandLo[t];
      final hi = bandHi[t];
      final prevLo = bandLo[t - 1];
      final prevHi = bandHi[t - 1];
      final currDp = Float64List(hi - lo + 1);
      final rOff = rowOffset[t];

      for (var e = lo; e <= hi; e++) {
        final em = pw < 0.05
            ? 0.0
            : pw * ((frameEventRawSim(f, e) - stats.$1) / stats.$2).clamp(-2.5, 3.8);

        double bestScore = -1e18;
        int bestFrom = e.clamp(prevLo, prevHi);

        final pStart = math.max(prevLo, e - maxFineStep);
        final pEnd = math.min(prevHi, e);
        if (pStart <= pEnd) {
          for (var prev = pStart; prev <= pEnd; prev++) {
            final step = e - prev;
            final trans = isSilent
                ? (step == 0 ? 0.0 : -0.50 * step)
                : activeStepCost[step];
            final cand = prevDp[prev - prevLo] + trans;
            if (cand > bestScore) {
              bestScore = cand;
              bestFrom = prev;
            }
          }
        } else {
          // Fallback if corridor shifted abruptly: connect from nearest valid previous state
          final nearest = e.clamp(prevLo, prevHi);
          bestScore = prevDp[nearest - prevLo] - 1.0;
          bestFrom = nearest;
        }

        currDp[e - lo] = bestScore + em;
        backPtr[rOff + (e - lo)] = bestFrom;
      }
      prevDp = currDp;
    }

    // Termination
    final lastLo = bandLo[tLen - 1];
    final lastHi = bandHi[tLen - 1];
    final targetEnd = isLastSeg && lastBin >= nCoarse - 3
        ? nEv - 1
        : math.min(nEv - 1, (lastBin + 1) * scoreStride - 1);
    double bestEndScore = -1e18;
    int endEv = targetEnd.clamp(lastLo, lastHi);
    for (var e = lastLo; e <= lastHi; e++) {
      final endPen = isLastSeg && lastBin >= nCoarse - 3
          ? math.min(6.0, 0.15 * (nEv - 1 - e))
          : 0.0;
      final cand = prevDp[e - lastLo] - endPen;
      if (cand > bestEndScore) {
        bestEndScore = cand;
        endEv = e;
      }
    }

    // Backtrack fine event path
    final fineEv = Int32List(tLen);
    fineEv[tLen - 1] = endEv;
    for (var t = tLen - 1; t > 0; t--) {
      final cur = fineEv[t];
      fineEv[t - 1] = backPtr[rowOffset[t] + (cur - bandLo[t])];
    }

    // Convert monotonic event path into onset-aligned keyframes (first frame reaching each new event)
    final rawTimes = <int>[];
    final rawEvs = <int>[];
    for (var t = 0; t < tLen; t++) {
      final ev = fineEv[t];
      final timeMs = audio.frameTimeMs[seg.fineStart + t].clamp(0, safeDuration);
      if (rawEvs.isEmpty || ev > rawEvs.last) {
        if (rawTimes.isEmpty || timeMs > rawTimes.last) {
          rawTimes.add(timeMs);
          rawEvs.add(ev);
        } else {
          // Multiple rapid events within same 93ms frame -> keep latest event at that timestamp
          rawEvs[rawEvs.length - 1] = ev;
        }
      }
    }

    if (rawEvs.isEmpty) return const [];

    // Light 3-point timestamp smoothing (keeps endpoints pinned and strict monotonicity)
    final out = <AudioSyncKeyframe>[];
    for (var i = 0; i < rawEvs.length; i++) {
      int tMs;
      if (i == 0 || i == rawEvs.length - 1) {
        tMs = rawTimes[i];
      } else {
        tMs = ((rawTimes[i - 1] + 2 * rawTimes[i] + rawTimes[i + 1]) / 4.0).round();
      }
      if (out.isNotEmpty && tMs <= out.last.timeMs) {
        tMs = out.last.timeMs + 1;
      }
      if (tMs <= safeDuration) {
        out.add(AudioSyncKeyframe(timeMs: tMs, eventIndex: rawEvs[i]));
      }
    }
    return out;
  }

  static void _l2NormalizeSlice(Float64List buf, int offset) {
    double normSq = 0.0;
    for (var k = 0; k < 12; k++) {
      final v = buf[offset + k];
      normSq += v * v;
    }
    if (normSq > 1e-12) {
      final inv = 1.0 / math.sqrt(normSq);
      for (var k = 0; k < 12; k++) {
        buf[offset + k] *= inv;
      }
    }
  }

  /// Build a clean, monotonic, start-to-end keyframe list from raw live-tracking anchors.
  ///
  /// Uses a 5-point median despike + Pool-Adjacent-Violators (isotonic regression) so a
  /// brief isolated pitch glitch never discards valid subsequent note matches, while
  /// preserving leading and trailing silence cleanly.
  static List<AudioSyncKeyframe> buildSmoothKeyframes({
    required List<AudioSyncKeyframe> rawAnchors,
    required int eventCount,
    required int durationMs,
    bool extrapolateToEnd = true,
  }) {
    if (eventCount <= 0) return const [];
    final lastEv = eventCount - 1;
    final safeDuration = math.max(500, durationMs);

    final valid = rawAnchors
        .where((k) => k.timeMs >= 0 && k.timeMs <= safeDuration)
        .toList();

    // If audio is non-piano or too few beats matched, fall back cleanly.
    if (valid.length < 3) {
      if (!extrapolateToEnd && valid.isNotEmpty) {
        final firstEv = valid.first.eventIndex.clamp(0, lastEv);
        final endEv = valid.last.eventIndex.clamp(firstEv, lastEv);
        return [
          AudioSyncKeyframe(timeMs: 0, eventIndex: firstEv),
          AudioSyncKeyframe(timeMs: safeDuration, eventIndex: endEv),
        ];
      }
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: lastEv),
      ];
    }

    // 1. Symmetric 5-point median filter on eventIndex to reject isolated 1-2 note forward/back spikes
    //    without biasing the opening or closing anchor.
    final despiked = <AudioSyncKeyframe>[];
    for (var i = 0; i < valid.length; i++) {
      final r = math.min(2, math.min(i, valid.length - 1 - i));
      final lo = i - r;
      final hi = i + r;
      final win = <int>[];
      for (var k = lo; k <= hi; k++) {
        win.add(valid[k].eventIndex);
      }
      win.sort();
      despiked.add(
        AudioSyncKeyframe(
          timeMs: valid[i].timeMs,
          eventIndex: win[win.length ~/ 2],
        ),
      );
    }

    // 2. Pool-Adjacent-Violators (isotonic regression) to enforce non-decreasing eventIndex
    //    without letting a single early glitch poison all subsequent matches.
    final blocks = <(double sumVal, int count, List<int> times)>[];
    for (final k in despiked) {
      blocks.add((k.eventIndex.toDouble(), 1, [k.timeMs]));
      while (blocks.length >= 2) {
        final b2 = blocks[blocks.length - 1];
        final b1 = blocks[blocks.length - 2];
        if (b1.$1 / b1.$2 > b2.$1 / b2.$2) {
          blocks.removeLast();
          blocks[blocks.length - 1] = (
            b1.$1 + b2.$1,
            b1.$2 + b2.$2,
            [...b1.$3, ...b2.$3],
          );
        } else {
          break;
        }
      }
    }

    final mono = <AudioSyncKeyframe>[];
    for (final b in blocks) {
      final ev = (b.$1 / b.$2).round().clamp(0, lastEv);
      final midTime = b.$3[b.$3.length ~/ 2];
      if (mono.isEmpty) {
        mono.add(AudioSyncKeyframe(timeMs: midTime, eventIndex: ev));
      } else if (ev > mono.last.eventIndex && midTime > mono.last.timeMs) {
        mono.add(AudioSyncKeyframe(timeMs: midTime, eventIndex: ev));
      }
    }

    if (mono.length < 2) {
      if (!extrapolateToEnd && mono.isNotEmpty) {
        final holdEv = mono.first.eventIndex.clamp(0, lastEv);
        return [
          AudioSyncKeyframe(timeMs: 0, eventIndex: holdEv),
          AudioSyncKeyframe(timeMs: safeDuration, eventIndex: holdEv),
        ];
      }
      return [
        const AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
        AudioSyncKeyframe(timeMs: safeDuration, eventIndex: lastEv),
      ];
    }

    // 3. Preserve leading silence (hold at opening note until first onset) and trailing silence
    //    (for full-piece sync, finish any final unhit note at the local tracked pace, then hold).
    final result = <AudioSyncKeyframe>[];
    if (mono.first.timeMs > 0) {
      result.add(AudioSyncKeyframe(timeMs: 0, eventIndex: mono.first.eventIndex));
    }
    result.addAll(mono);

    if (extrapolateToEnd && result.last.eventIndex < lastEv) {
      final refIdx = math.max(0, result.length - 15);
      final dt = math.max(1, result.last.timeMs - result[refIdx].timeMs);
      final de = math.max(1, result.last.eventIndex - result[refIdx].eventIndex);
      final msPerEvent = dt / de;
      final estEndMs = (result.last.timeMs + (lastEv - result.last.eventIndex) * msPerEvent)
          .round()
          .clamp(result.last.timeMs + 1, safeDuration)
          .toInt();
      result.add(AudioSyncKeyframe(timeMs: estEndMs, eventIndex: lastEv));
    }

    if (result.last.timeMs < safeDuration) {
      result.add(
        AudioSyncKeyframe(
          timeMs: safeDuration,
          eventIndex: extrapolateToEnd ? lastEv : result.last.eventIndex,
        ),
      );
    }
    return result;
  }

  /// Smoothly interpolate fractional event index at [timeMs] for continuous horizontal scrolling.
  static double fractionalEventIndexAt(List<AudioSyncKeyframe> keyframes, int timeMs) {
    if (keyframes.isEmpty) return 0.0;
    if (timeMs <= keyframes.first.timeMs) return keyframes.first.eventIndex.toDouble();
    if (timeMs >= keyframes.last.timeMs) return keyframes.last.eventIndex.toDouble();

    int lo = 0;
    int hi = keyframes.length - 1;
    while (lo + 1 < hi) {
      final mid = (lo + hi) >> 1;
      if (keyframes[mid].timeMs <= timeMs) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    final a = keyframes[lo];
    final b = keyframes[hi];
    // Snap cleanly across backward structural repeat jumps rather than scrubbing backwards.
    if (b.eventIndex < a.eventIndex) {
      return timeMs < b.timeMs ? a.eventIndex.toDouble() : b.eventIndex.toDouble();
    }
    final dt = math.max(1, b.timeMs - a.timeMs);
    final t = ((timeMs - a.timeMs) / dt).clamp(0.0, 1.0);
    return a.eventIndex + (b.eventIndex - a.eventIndex) * t;
  }

  /// Discrete current beat index at [timeMs].
  static int eventIndexAt(List<AudioSyncKeyframe> keyframes, int timeMs, int eventCount) {
    if (eventCount <= 0 || keyframes.isEmpty) return 0;
    return fractionalEventIndexAt(keyframes, timeMs).floor().clamp(0, eventCount - 1);
  }

  /// Estimate the audio timestamp (in ms) when [eventIndex] is first reached, skipping
  /// any leading silence hold and ignoring any trailing silence hold.
  static int timeMsForEventIndex(List<AudioSyncKeyframe> keyframes, int eventIndex) {
    if (keyframes.isEmpty) return 0;

    int startIdx = 0;
    if (keyframes.length >= 2 && keyframes[0].eventIndex == keyframes[1].eventIndex) {
      startIdx = 1;
    }
    if (eventIndex <= keyframes[startIdx].eventIndex) {
      return keyframes[startIdx].timeMs;
    }

    for (var i = startIdx; i < keyframes.length - 1; i++) {
      final a = keyframes[i];
      final b = keyframes[i + 1];
      if (eventIndex >= a.eventIndex && eventIndex <= b.eventIndex) {
        if (b.eventIndex == a.eventIndex) return a.timeMs;
        final frac = (eventIndex - a.eventIndex) / (b.eventIndex - a.eventIndex);
        return (a.timeMs + (b.timeMs - a.timeMs) * frac).round();
      }
    }

    // Return earliest keyframe reaching the final event (before trailing silence hold).
    for (var i = keyframes.length - 1; i > startIdx; i--) {
      if (keyframes[i - 1].eventIndex < keyframes[i].eventIndex) {
        return keyframes[i].timeMs;
      }
    }
    return keyframes.last.timeMs;
  }

  /// Interpolate a smooth [StripPosition] along [timeline] for [fractionalEventIndex].
  static StripPosition? stripPositionForFractionalEvent(
    List<ScoreBeatEvent> timeline,
    double fractionalEventIndex,
  ) {
    if (timeline.isEmpty) return null;
    final clamped = fractionalEventIndex.clamp(0.0, (timeline.length - 1).toDouble());
    final lo = clamped.floor();
    final hi = math.min(timeline.length - 1, lo + 1);
    final t = clamped - lo;
    final a = timeline[lo];
    final b = timeline[hi];
    if (a.segmentIndex == b.segmentIndex) {
      return StripPosition(
        segmentIndex: a.segmentIndex,
        fracX: a.segmentFracX + (b.segmentFracX - a.segmentFracX) * t,
      );
    }
    // Across stave boundary: smoothly finish current segment in first half, enter next in second.
    if (t < 0.5) {
      final u = t * 2.0;
      return StripPosition(
        segmentIndex: a.segmentIndex,
        fracX: a.segmentFracX + (1.0 - a.segmentFracX) * u,
      );
    } else {
      final u = (t - 0.5) * 2.0;
      return StripPosition(
        segmentIndex: b.segmentIndex,
        fracX: b.segmentFracX * u,
      );
    }
  }
}

class _CoarseAlignSegment {
  final int fineStart;
  final int fineEnd;
  final int coarseAudioPool;
  final Int32List coarseBins;

  const _CoarseAlignSegment({
    required this.fineStart,
    required this.fineEnd,
    required this.coarseAudioPool,
    required this.coarseBins,
  });
}

/// Multi-feature score representation built from [ScoreBeatEvent]s for offline alignment.
class _ScoreAlignFeatures {
  final int count;
  final Float64List sustainChroma;
  final Float64List onsetChroma;
  final Float64List bassChroma;
  final Float64List bassWeight;

  const _ScoreAlignFeatures({
    required this.count,
    required this.sustainChroma,
    required this.onsetChroma,
    required this.bassChroma,
    required this.bassWeight,
  });

  static _ScoreAlignFeatures build(List<ScoreBeatEvent> timeline) {
    final n = timeline.length;
    final baseChroma = Float64List(n * 12);
    final baseBass = Float64List(n * 12);
    final hasBass = Float64List(n);

    for (var i = 0; i < n; i++) {
      final ev = timeline[i];
      final off = i * 12;

      double tmplNorm = 0.0;
      for (var k = 0; k < 12; k++) {
        final v = ev.chromaTemplate[k];
        tmplNorm += v * v;
      }
      if (tmplNorm > 1e-12) {
        final inv = 1.0 / math.sqrt(tmplNorm);
        for (var k = 0; k < 12; k++) {
          baseChroma[off + k] = ev.chromaTemplate[k] * inv;
        }
      } else {
        final pcs = ev.pitchClasses.isNotEmpty
            ? ev.pitchClasses
            : ev.midiNotes.map((m) => ((m % 12) + 12) % 12);
        for (final pc in pcs) {
          if (pc >= 0 && pc < 12) baseChroma[off + pc] += 1.0;
        }
        AudioScoreAligner._l2NormalizeSlice(baseChroma, off);
      }

      var bassCount = 0;
      for (final m in ev.midiNotes) {
        if (m < 60) {
          final pc = ((m % 12) + 12) % 12;
          baseBass[off + pc] += 1.0;
          bassCount++;
        }
      }
      if (bassCount > 0) {
        AudioScoreAligner._l2NormalizeSlice(baseBass, off);
        hasBass[i] = 1.0;
      }
    }

    // Build causal-sustain score chroma (and lighter sustain for tiny short scores)
    final sustainChroma = Float64List(n * 12);
    final bassChroma = Float64List(n * 12);
    final bassWeight = Float64List(n);
    final bool isShortScore = n <= 24;

    for (var i = 0; i < n; i++) {
      final off = i * 12;
      final segI = timeline[i].segmentIndex;
      for (var k = 0; k < 12; k++) {
        sustainChroma[off + k] = baseChroma[off + k];
        bassChroma[off + k] = baseBass[off + k];
      }
      double bw = hasBass[i];

      if (isShortScore) {
        if (i - 1 >= 0) {
          final po = (i - 1) * 12;
          for (var k = 0; k < 12; k++) {
            sustainChroma[off + k] += 0.18 * baseChroma[po + k];
            bassChroma[off + k] += 0.25 * baseBass[po + k];
          }
          bw = math.max(bw, 0.4 * hasBass[i - 1]);
        }
      } else {
        const backWeights = [0.55, 0.30, 0.15];
        for (var d = 1; d <= backWeights.length; d++) {
          final j = i - d;
          if (j < 0) break;
          if ((timeline[j].segmentIndex - segI).abs() > 1) break;
          final w = backWeights[d - 1];
          final jo = j * 12;
          for (var k = 0; k < 12; k++) {
            sustainChroma[off + k] += w * baseChroma[jo + k];
            if (d <= 2) {
              bassChroma[off + k] += w * baseBass[jo + k];
            }
          }
          if (d <= 2) {
            bw = math.max(bw, w * hasBass[j]);
          }
        }
        if (i + 1 < n && (timeline[i + 1].segmentIndex - segI).abs() <= 1) {
          final no = (i + 1) * 12;
          for (var k = 0; k < 12; k++) {
            sustainChroma[off + k] += 0.15 * baseChroma[no + k];
          }
        }
      }

      AudioScoreAligner._l2NormalizeSlice(sustainChroma, off);
      if (bw > 0.0) {
        AudioScoreAligner._l2NormalizeSlice(bassChroma, off);
        bassWeight[i] = 1.0;
      }
    }

    return _ScoreAlignFeatures(
      count: n,
      sustainChroma: sustainChroma,
      onsetChroma: baseChroma,
      bassChroma: bassChroma,
      bassWeight: bassWeight,
    );
  }
}

/// Pure-Dart offline spectral feature extractor (centered 4096-pt Hann FFT, ~92.9 ms hop)
/// with automatic global tuning estimation, broadband applause rejection, log-compressed
/// full-range chroma (`C1–C8`), positive-flux onset chroma, and low-register bass chroma.
class _OfflineAudioFeatures {
  final int frameCount;
  final Int32List frameTimeMs;
  final Float64List chroma;
  final Float64List onsetChroma;
  final Float64List bassChroma;
  final Float64List pianoWeight;
  final Float64List onsetWeight;
  final Float64List bassWeight;
  final int firstActiveFrame;
  final int lastActiveFrame;

  const _OfflineAudioFeatures({
    required this.frameCount,
    required this.frameTimeMs,
    required this.chroma,
    required this.onsetChroma,
    required this.bassChroma,
    required this.pianoWeight,
    required this.onsetWeight,
    required this.bassWeight,
    required this.firstActiveFrame,
    required this.lastActiveFrame,
  });

  static _OfflineAudioFeatures extract(Uint8List pcmBytes, int durationMs) {
    const int sr = AudioScoreAligner.sampleRate;
    const int fftSize = AudioScoreAligner.fftSize;
    const int half = fftSize ~/ 2;
    const int hop = AudioScoreAligner.hopSamples;

    final totalSamples = pcmBytes.length ~/ 2;
    if (totalSamples < 512) {
      return _OfflineAudioFeatures(
        frameCount: 0,
        frameTimeMs: Int32List(0),
        chroma: Float64List(0),
        onsetChroma: Float64List(0),
        bassChroma: Float64List(0),
        pianoWeight: Float64List(0),
        onsetWeight: Float64List(0),
        bassWeight: Float64List(0),
        firstActiveFrame: 0,
        lastActiveFrame: -1,
      );
    }

    final bd = ByteData.sublistView(pcmBytes);
    final window = Float64List(fftSize);
    for (var i = 0; i < fftSize; i++) {
      window[i] = 0.5 * (1.0 - math.cos(2.0 * math.pi * i / (fftSize - 1)));
    }
    final bitRev = Int32List(fftSize);
    final bits = (math.log(fftSize) / math.ln2).round();
    for (var i = 0; i < fftSize; i++) {
      int rev = 0;
      int x = i;
      for (var b = 0; b < bits; b++) {
        rev = (rev << 1) | (x & 1);
        x >>= 1;
      }
      bitRev[i] = rev;
    }

    final re = Float64List(fftSize);
    final im = Float64List(fftSize);
    final mag = Float64List(half);
    final prevMag = Float64List(half);

    void runFftAtCenter(int centerSample) {
      final start = centerSample - half;
      for (var i = 0; i < fftSize; i++) {
        final sIdx = start + i;
        final s = (sIdx >= 0 && sIdx < totalSamples)
            ? bd.getInt16(sIdx * 2, Endian.little) / 32768.0
            : 0.0;
        re[i] = s * window[i];
        im[i] = 0.0;
      }
      for (var i = 0; i < fftSize; i++) {
        final j = bitRev[i];
        if (j > i) {
          final tr = re[i];
          re[i] = re[j];
          re[j] = tr;
          final ti = im[i];
          im[i] = im[j];
          im[j] = ti;
        }
      }
      for (var len = 2; len <= fftSize; len <<= 1) {
        final halfLen = len >> 1;
        final angle = -2.0 * math.pi / len;
        final wStepRe = math.cos(angle);
        final wStepIm = math.sin(angle);
        for (var i = 0; i < fftSize; i += len) {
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

    // 1. Estimate global piano tuning offset (±40 cents) on up to 32 sampled frames
    const double binHz = sr / fftSize;
    final double tuningSemi = _estimateTuningOffset(
      totalSamples: totalSamples,
      bd: bd,
      runFftAtCenter: runFftAtCenter,
      re: re,
      im: im,
      binHz: binHz,
    );
    final double a4Hz = 440.0 * math.pow(2.0, tuningSemi / 12.0);

    // 2. Build pitch-class & bass-register LUTs covering C1..C8 (MIDI 24..108)
    final binToPc = Int32List(half)..fillRange(0, half, -1);
    final binWeight = Float64List(half);
    final binIsBass = Uint8List(half);
    for (var k = 1; k < half; k++) {
      final freq = k * binHz;
      if (freq < 31.0 || freq > 4300.0) continue;
      final midiF = 69.0 + 12.0 * (math.log(freq / a4Hz) / math.ln2);
      final midi = midiF.round();
      if (midi < 24 || midi > 108) continue;
      final dev = (midiF - midi).abs();
      if (dev > 0.35) continue;
      binToPc[k] = ((midi % 12) + 12) % 12;
      final pitchW = math.exp(-0.5 * (dev / 0.16) * (dev / 0.16));
      final regW = freq < 90.0 ? 0.70 : (freq > 2200.0 ? 0.65 : 1.0);
      binWeight[k] = pitchW * regW;
      if (midi < 60 && freq <= 258.0) {
        binIsBass[k] = 1;
      }
    }

    // 3. Extract centered frames across entire PCM recording
    final frameCount = math.max(1, (totalSamples + hop - 1) ~/ hop);
    final frameTimeMs = Int32List(frameCount);
    final chroma = Float64List(frameCount * 12);
    final onsetChroma = Float64List(frameCount * 12);
    final bassChroma = Float64List(frameCount * 12);
    final rmsArr = Float64List(frameCount);
    final tonalityArr = Float64List(frameCount);
    final peakRatioArr = Float64List(frameCount);
    final onsetWeight = Float64List(frameCount);
    final bassWeight = Float64List(frameCount);

    final rawC = Float64List(12);
    final rawO = Float64List(12);
    final rawB = Float64List(12);

    for (var f = 0; f < frameCount; f++) {
      final centerSample = math.min(totalSamples - 1, f * hop + hop ~/ 2);
      frameTimeMs[f] = ((centerSample * 1000) / sr).round().clamp(0, durationMs);

      final start = centerSample - half;
      double sumSq = 0.0;
      for (var i = 0; i < fftSize; i++) {
        final sIdx = start + i;
        final s = (sIdx >= 0 && sIdx < totalSamples)
            ? bd.getInt16(sIdx * 2, Endian.little) / 32768.0
            : 0.0;
        sumSq += s * s;
      }
      final rms = math.sqrt(sumSq / fftSize);
      rmsArr[f] = rms;
      if (rms < 0.002) {
        for (var k = 1; k < half; k++) {
          prevMag[k] *= 0.5;
        }
        continue;
      }

      runFftAtCenter(centerSample);

      double maxMag = 0.0;
      double totalAllPower = 0.0;
      double totalBinPower = 0.0;
      double totalFluxPower = 0.0;
      double totalBassPower = 0.0;
      rawC.fillRange(0, 12, 0.0);
      rawO.fillRange(0, 12, 0.0);
      rawB.fillRange(0, 12, 0.0);

      for (var k = 1; k < half; k++) {
        final m = math.sqrt(re[k] * re[k] + im[k] * im[k]);
        mag[k] = m;
        totalAllPower += m * m;
        if (m > maxMag) maxMag = m;
        final fl = m > prevMag[k] ? (m - prevMag[k]) : 0.0;
        final pc = binToPc[k];
        if (pc >= 0) {
          final w = binWeight[k];
          final p = m * m * w;
          rawC[pc] += p;
          totalBinPower += p;
          if (fl > 0.0) {
            final fp = fl * fl * w;
            rawO[pc] += fp;
            totalFluxPower += fp;
          }
          if (binIsBass[k] == 1) {
            rawB[pc] += p;
            totalBassPower += p;
          }
        }
        prevMag[k] = 0.65 * prevMag[k] + 0.35 * m;
      }

      tonalityArr[f] = maxMag / math.max(1e-6, rms);
      if (totalAllPower > 1e-12) {
        final thresh = 12.0 * (totalAllPower / (half - 1));
        double peakPower = 0.0;
        for (var k = 1; k < half; k++) {
          final p = mag[k] * mag[k];
          if (p > thresh) peakPower += p;
        }
        peakRatioArr[f] = peakPower / totalAllPower;
      }

      final off = f * 12;
      if (totalBinPower > 1e-12) {
        final invMean = 12.0 / totalBinPower;
        for (var c = 0; c < 12; c++) {
          chroma[off + c] = math.log(1.0 + 12.0 * rawC[c] * invMean);
        }
        AudioScoreAligner._l2NormalizeSlice(chroma, off);
      }

      if (totalFluxPower > 1e-12) {
        final invMeanO = 12.0 / totalFluxPower;
        for (var c = 0; c < 12; c++) {
          onsetChroma[off + c] = math.log(1.0 + 12.0 * rawO[c] * invMeanO);
        }
        AudioScoreAligner._l2NormalizeSlice(onsetChroma, off);
        final fluxRatio = totalFluxPower / math.max(1e-9, totalBinPower);
        onsetWeight[f] = (fluxRatio * 3.0).clamp(0.0, 1.0);
      }

      if (totalBassPower > 1e-12 && totalBinPower > 1e-12) {
        final bassRatio = totalBassPower / totalBinPower;
        if (bassRatio > 0.015) {
          final invMeanB = 12.0 / totalBassPower;
          for (var c = 0; c < 12; c++) {
            bassChroma[off + c] = math.log(1.0 + 12.0 * rawB[c] * invMeanB);
          }
          AudioScoreAligner._l2NormalizeSlice(bassChroma, off);
          bassWeight[f] = ((bassRatio - 0.015) / 0.12).clamp(0.0, 1.0);
        }
      }
    }

    // 4. Adaptive silence & concert applause rejection
    //    For a 4096-pt Hann FFT, broadband applause sits at tonality ~175..270 and
    //    peakPowerRatio (>12x mean) ~0.22..0.33, whereas piano sits at tonality ~450..1400
    //    and peakPowerRatio ~0.70..0.99.
    final sortedRms = List<double>.from(rmsArr)..sort();
    final peakRms = sortedRms[(sortedRms.length * 0.95).floor().clamp(0, sortedRms.length - 1)];
    final rmsFloor = math.max(0.0025, peakRms * 0.015);

    final pianoWeight = Float64List(frameCount);
    for (var f = 0; f < frameCount; f++) {
      final rmsGate = ((rmsArr[f] - rmsFloor) / (rmsFloor * 2.5)).clamp(0.0, 1.0);
      final tonalGate = ((tonalityArr[f] - 290.0) / 140.0).clamp(0.0, 1.0);
      final peakGate = ((peakRatioArr[f] - 0.38) / 0.22).clamp(0.0, 1.0);
      pianoWeight[f] = rmsGate * tonalGate * peakGate;
    }

    // 5. Find active piano bounds (trim leading silence/crowd noise & trailing applause)
    int firstActive = 0;
    int lastActive = frameCount - 1;
    final winR = frameCount >= 20 ? 2 : 0;

    bool foundFirst = false;
    for (var f = 0; f < frameCount; f++) {
      double acc = 0.0;
      int cnt = 0;
      for (var d = -winR; d <= winR; d++) {
        final j = f + d;
        if (j >= 0 && j < frameCount) {
          acc += pianoWeight[j];
          cnt++;
        }
      }
      if (acc / math.max(1, cnt) >= 0.35) {
        firstActive = f;
        foundFirst = true;
        break;
      }
    }
    if (!foundFirst) {
      // Fallback: pick first non-silent frame
      firstActive = 0;
      for (var f = 0; f < frameCount; f++) {
        if (rmsArr[f] >= rmsFloor) {
          firstActive = f;
          break;
        }
      }
    } else {
      // Walk back up to 2 frames to catch the exact opening attack edge
      var walk = 0;
      while (firstActive > 0 && walk < 2 && pianoWeight[firstActive - 1] >= 0.20) {
        firstActive--;
        walk++;
      }
    }

    bool foundLast = false;
    for (var f = frameCount - 1; f >= firstActive; f--) {
      double acc = 0.0;
      int cnt = 0;
      for (var d = -winR; d <= winR; d++) {
        final j = f + d;
        if (j >= 0 && j < frameCount) {
          acc += pianoWeight[j];
          cnt++;
        }
      }
      if (acc / math.max(1, cnt) >= 0.35) {
        lastActive = f;
        foundLast = true;
        break;
      }
    }
    if (!foundLast) {
      lastActive = frameCount - 1;
    } else {
      var walk = 0;
      while (lastActive + 1 < frameCount && walk < 2 && pianoWeight[lastActive + 1] >= 0.20) {
        lastActive++;
        walk++;
      }
      // Guard against trailing YouTube/broadcast outro jingles separated by a long (>= 6s)
      // dead-silence gap inside the final 8% (<= 28s) of a long recording.
      final activeSpan = lastActive - firstActive + 1;
      if (activeSpan > 600) {
        final tailLimit = math.min((activeSpan * 0.08).round(), 300); // <= 28s
        final scanStart = math.max(firstActive + 200, lastActive - tailLimit);
        int silentRun = 0;
        int gapStart = -1;
        for (var f = lastActive; f >= scanStart; f--) {
          if (pianoWeight[f] < 0.15) {
            silentRun++;
            gapStart = f;
          } else {
            if (silentRun >= 65 && gapStart > firstActive) {
              // Found >= 6s dead silence right before a tiny tail -> trim trailing outro!
              lastActive = f;
              break;
            }
            silentRun = 0;
          }
        }
      }
    }

    return _OfflineAudioFeatures(
      frameCount: frameCount,
      frameTimeMs: frameTimeMs,
      chroma: chroma,
      onsetChroma: onsetChroma,
      bassChroma: bassChroma,
      pianoWeight: pianoWeight,
      onsetWeight: onsetWeight,
      bassWeight: bassWeight,
      firstActiveFrame: firstActive,
      lastActiveFrame: lastActive,
    );
  }

  static double _estimateTuningOffset({
    required int totalSamples,
    required ByteData bd,
    required void Function(int centerSample) runFftAtCenter,
    required Float64List re,
    required Float64List im,
    required double binHz,
  }) {
    const int half = AudioScoreAligner.fftSize ~/ 2;
    const offsets = [-0.40, -0.30, -0.20, -0.10, 0.0, 0.10, 0.20, 0.30, 0.40];
    final scores = Float64List(offsets.length);
    const int nSamples = 24;
    final step = math.max(AudioScoreAligner.fftSize, totalSamples ~/ (nSamples + 2));

    var used = 0;
    for (var c = step; c < totalSamples - half && used < nSamples; c += step) {
      // Quick RMS check before FFT
      double sq = 0.0;
      for (var i = -512; i < 512; i += 4) {
        final idx = c + i;
        if (idx >= 0 && idx < totalSamples) {
          final s = bd.getInt16(idx * 2, Endian.little) / 32768.0;
          sq += s * s;
        }
      }
      if (sq < 0.02) continue;
      used++;
      runFftAtCenter(c);
      for (var k = 20; k < 380 && k < half; k++) {
        // ~108 Hz .. ~2045 Hz
        final p = re[k] * re[k] + im[k] * im[k];
        if (p < 1.0) continue;
        final freq = k * binHz;
        final midiRaw = 69.0 + 12.0 * (math.log(freq / 440.0) / math.ln2);
        for (var oi = 0; oi < offsets.length; oi++) {
          final shifted = midiRaw - offsets[oi];
          final dev = (shifted - shifted.round()).abs();
          if (dev < 0.18) {
            scores[oi] += p * math.exp(-0.5 * (dev / 0.09) * (dev / 0.09));
          }
        }
      }
    }

    if (used < 3) return 0.0;
    int bestIdx = 4; // 0.0
    double bestVal = scores[4] * 1.02; // slight prior toward standard A=440 Hz
    for (var oi = 0; oi < offsets.length; oi++) {
      if (scores[oi] > bestVal) {
        bestVal = scores[oi];
        bestIdx = oi;
      }
    }
    return offsets[bestIdx];
  }
}

/// Export progress update emitted from native Android [ScrollingVideoExporter].
class VideoExportProgress {
  final double progress;
  final String stage;

  const VideoExportProgress({required this.progress, required this.stage});
}

/// Export completion result containing the Gallery URI and user-friendly display path.
class VideoExportResult {
  final String uri;
  final String displayPath;

  const VideoExportResult({required this.uri, required this.displayPath});
}

/// Manages selecting an audio file, decoding & syncing it to a `.cmusic` score using the
/// same live note-tracking pipeline as mic following, playing it with adjustable speed
/// and continuous auto-scroll, and exporting a scrolling-score `.mp4` video.
class AudioSyncService extends ChangeNotifier {
  static const MethodChannel _channel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/audio_sync');
  static const EventChannel _exportProgressChannel =
      EventChannel('com.cheatmusic.cheatmusic_reader/export_progress');

  /// Supported playback speed multipliers for audio-synced scrolling.
  static const List<double> supportedPlaybackSpeeds = [
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    1.75,
    2.0,
    2.5,
    3.0,
  ];

  final void Function(double fractionalEventIndex, int discreteEventIndex) onScrollFrame;
  final VoidCallback? onLoopWrapped;

  AudioSyncState _state = AudioSyncState.idle;
  String? _audioPath;
  bool _ownsAudioFile = false;
  String _audioName = '';
  String _statusMessage = '';
  int _durationMs = 0;
  int _positionMs = 0;
  double _playbackSpeed = 1.0;
  List<AudioSyncKeyframe> _keyframes = const [];
  List<ScoreBeatEvent> _timeline = const [];
  StripPosition? _currentPlayheadPosition;
  int _eventCount = 0;
  int _currentEventIndex = 0;
  Set<int> _playedEventIndices = const {};

  // Optional audio loop window derived from active PracticeSection
  int? _loopStartMs;
  int? _loopEndMs;

  Timer? _frameTimer;
  Timer? _pollTimer;
  final Stopwatch _playStopwatch = Stopwatch();
  int _anchorPosMs = 0;

  AudioSyncService({
    required this.onScrollFrame,
    this.onLoopWrapped,
  });

  AudioSyncState get state => _state;
  String? get audioPath => _audioPath;
  String get audioName => _audioName;
  String get statusMessage => _statusMessage;
  int get durationMs => _durationMs;
  int get positionMs => _positionMs;
  double get playbackSpeed => _playbackSpeed;
  bool get hasAudio => _audioPath != null && _state != AudioSyncState.idle;
  bool get isAnalyzing => _state == AudioSyncState.analyzing;
  bool get isPlaying => _state == AudioSyncState.playing;
  List<AudioSyncKeyframe> get keyframes => List.unmodifiable(_keyframes);
  StripPosition? get currentPlayheadPosition => _currentPlayheadPosition;
  int get currentEventIndex => _currentEventIndex;
  Set<int> get playedEventIndices => _playedEventIndices;

  static bool get isSupportedPlatform => Platform.isAndroid;

  static Future<String?> pickAudioFile() async {
    final picked = await FilePicker.pickFile(
      dialogTitle: 'Select Audio File for Score Sync',
      type: FileType.audio,
    );
    return picked?.path;
  }

  /// Format a playback speed multiplier cleanly (e.g. `1×`, `1.25×`, `1.5×`, `2×`).
  static String formatSpeedLabel(double speed) {
    if ((speed - speed.roundToDouble()).abs() < 1e-6) {
      return '${speed.round()}×';
    }
    final s = speed.toStringAsFixed(2);
    if (s.endsWith('0')) {
      return '${s.substring(0, s.length - 1)}×';
    }
    return '$s×';
  }

  void setPracticeSectionLoop(
    PracticeSection? section,
    List<ScoreBeatEvent> timeline,
  ) {
    if (section == null || _keyframes.isEmpty || timeline.isEmpty) {
      _loopStartMs = null;
      _loopEndMs = null;
      return;
    }
    final bounds = section.resolveTimelineBounds(timeline);
    if (bounds == null) {
      _loopStartMs = null;
      _loopEndMs = null;
      return;
    }
    final startMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, bounds.$1);
    final endMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, bounds.$2);
    if (endMs > startMs + 300) {
      _loopStartMs = startMs;
      _loopEndMs = endMs;
    } else {
      _loopStartMs = null;
      _loopEndMs = null;
    }
  }

  /// Load an audio file, decode to PCM natively, and align it to [timeline] in a background
  /// Isolate using the same live note-tracking algorithm as microphone mode.
  Future<bool> loadAndAlignAudio({
    required String audioPath,
    required List<ScoreBeatEvent> timeline,
    PracticeSection? activeSection,
  }) async {
    if (!isSupportedPlatform) {
      _state = AudioSyncState.error;
      _statusMessage = 'Audio sync & video export is available on Android.';
      notifyListeners();
      return false;
    }

    await unload();
    _audioPath = audioPath;
    _audioName = p.basename(audioPath);
    _timeline = List<ScoreBeatEvent>.unmodifiable(timeline);
    _eventCount = timeline.length;
    _state = AudioSyncState.analyzing;
    _statusMessage = 'Decoding audio...';
    notifyListeners();

    File? tempPcm;
    try {
      final tempDir = await getTemporaryDirectory();
      tempPcm = File(
        p.join(tempDir.path, 'cmusic_sync_${DateTime.now().millisecondsSinceEpoch}.pcm'),
      );

      final decodeRes = await _channel.invokeMapMethod<String, dynamic>(
        'decodeAudioToPcm',
        {
          'audioPath': audioPath,
          'outputPcmPath': tempPcm.path,
        },
      );
      final decodedDurationMs = (decodeRes?['durationMs'] as num?)?.toInt() ?? 0;

      _statusMessage = 'Listening & mapping notes to score...';
      notifyListeners();

      final pcmBytes = await tempPcm.readAsBytes();
      final timelineSnapshot = timeline
          .map(
            (e) => ScoreBeatEvent(
              index: e.index,
              segmentIndex: e.segmentIndex,
              pageIndex: e.pageIndex,
              segmentFracX: e.segmentFracX,
              nativeX: e.nativeX,
              midiNotes: Set<int>.from(e.midiNotes),
              pitchClasses: Set<int>.from(e.pitchClasses),
              chromaTemplate: Float64List.fromList(e.chromaTemplate),
            ),
          )
          .toList();

      final keyframes = await Isolate.run(
        () => AudioScoreAligner.alignPcmBytesToScore(
          pcmBytes,
          timelineSnapshot,
          decodedDurationMs,
        ),
      );

      final loadRes = await _channel.invokeMapMethod<String, dynamic>(
        'loadAudio',
        {'audioPath': audioPath},
      );
      final playerDur = (loadRes?['durationMs'] as num?)?.toInt() ?? decodedDurationMs;
      _durationMs = playerDur > 0 ? playerDur : decodedDurationMs;
      _keyframes = keyframes;
      _positionMs = 0;
      _anchorPosMs = 0;
      _playbackSpeed = 1.0;
      _state = AudioSyncState.ready;
      _statusMessage = 'Synced ${keyframes.length} note anchors';
      setPracticeSectionLoop(activeSection, timeline);
      _updatePositionState(0, notifyScroll: true);
      notifyListeners();
      return true;
    } catch (e) {
      _state = AudioSyncState.error;
      _statusMessage = 'Audio sync failed: $e';
      notifyListeners();
      return false;
    } finally {
      if (tempPcm != null) {
        try {
          if (await tempPcm.exists()) await tempPcm.delete();
        } catch (_) {}
      }
    }
  }

  /// Load a freshly recorded live sight-reading session (WAV audio + live-tracked hits)
  /// directly into the synced player and video exporter without re-decoding.
  Future<bool> loadRecordedSession({
    required SightReadingRecording recording,
    required String displayName,
    required List<ScoreBeatEvent> timeline,
    PracticeSection? activeSection,
    bool deleteOnUnload = true,
  }) async {
    await unload();
    _audioPath = recording.audioPath;
    _ownsAudioFile = deleteOnUnload;
    _audioName = displayName;
    _timeline = List<ScoreBeatEvent>.unmodifiable(timeline);
    _eventCount = timeline.length;

    final rawAnchors = recording.rawHits
        .map((h) => AudioSyncKeyframe(timeMs: h.$1, eventIndex: h.$2))
        .toList();
    final keyframes = AudioScoreAligner.buildSmoothKeyframes(
      rawAnchors: rawAnchors,
      eventCount: timeline.length,
      durationMs: recording.durationMs,
      extrapolateToEnd: false,
    );

    try {
      int playerDur = recording.durationMs;
      if (isSupportedPlatform) {
        final loadRes = await _channel.invokeMapMethod<String, dynamic>(
          'loadAudio',
          {'audioPath': recording.audioPath},
        );
        final nativeDur = (loadRes?['durationMs'] as num?)?.toInt() ?? 0;
        if (nativeDur > 0) playerDur = nativeDur;
      }
      _durationMs = math.max(500, playerDur);
      _keyframes = keyframes;
      _positionMs = 0;
      _anchorPosMs = 0;
      _playbackSpeed = 1.0;
      _state = AudioSyncState.ready;
      _statusMessage = 'Sight-reading recorded';
      setPracticeSectionLoop(activeSection, timeline);
      _updatePositionState(0, notifyScroll: true);
      notifyListeners();
      return true;
    } catch (e) {
      _state = AudioSyncState.error;
      _statusMessage = 'Could not load recording: $e';
      notifyListeners();
      return false;
    }
  }

  /// Change audio playback speed (e.g. `1.0`..`3.0` or slower `0.5`..`0.75`).
  /// Re-anchors the local scroll timer seamlessly so cursor velocity matches the new speed.
  Future<void> setPlaybackSpeed(double speed) async {
    final clamped = speed.clamp(0.5, 3.0).toDouble();
    if ((clamped - _playbackSpeed).abs() < 1e-6) return;

    if (isPlaying) {
      final currentEst = (_anchorPosMs +
              (_playStopwatch.elapsedMilliseconds * _playbackSpeed).round())
          .clamp(0, math.max(0, _durationMs))
          .toInt();
      _anchorPosMs = currentEst;
      _playStopwatch
        ..reset()
        ..start();
    }

    _playbackSpeed = clamped;
    if (isSupportedPlatform && hasAudio && !isAnalyzing) {
      try {
        await _channel.invokeMethod<bool>('setPlaybackSpeed', {'speed': clamped});
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> play() async {
    if (!hasAudio || isAnalyzing) return;
    if (_loopStartMs != null &&
        _loopEndMs != null &&
        (_positionMs < _loopStartMs! || _positionMs >= _loopEndMs!)) {
      await seekTo(_loopStartMs!);
    } else if (_durationMs > 0 && _positionMs >= _durationMs - 100) {
      await seekTo(0);
    }
    if (_playbackSpeed != 1.0) {
      try {
        await _channel.invokeMethod<bool>('setPlaybackSpeed', {'speed': _playbackSpeed});
      } catch (_) {}
    }
    await _channel.invokeMethod<bool>('playAudio');
    _anchorPosMs = _positionMs;
    _playStopwatch
      ..reset()
      ..start();
    _state = AudioSyncState.playing;
    _startTimers();
    notifyListeners();
  }

  Future<void> pause() async {
    if (_state != AudioSyncState.playing) return;
    final currentEst = (_anchorPosMs +
            (_playStopwatch.elapsedMilliseconds * _playbackSpeed).round())
        .clamp(0, math.max(0, _durationMs))
        .toInt();
    _stopTimers();
    _playStopwatch.stop();
    _anchorPosMs = currentEst;
    _positionMs = currentEst;
    await _channel.invokeMethod<bool>('pauseAudio');
    _state = AudioSyncState.paused;
    notifyListeners();
  }

  Future<void> togglePlayPause() async {
    if (isPlaying) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> seekTo(int targetMs) async {
    if (!hasAudio || isAnalyzing) return;
    final clamped = targetMs.clamp(0, math.max(0, _durationMs)).toInt();
    await _channel.invokeMethod<bool>('seekAudio', {'positionMs': clamped});
    _anchorPosMs = clamped;
    _playStopwatch.reset();
    if (isPlaying) _playStopwatch.start();
    _updatePositionState(clamped, notifyScroll: true);
    notifyListeners();
  }

  void _startTimers() {
    _stopTimers();
    // 60 Hz smooth interpolation tick using local stopwatch scaled by playbackSpeed
    _frameTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (_state != AudioSyncState.playing) return;
      final estMs = (_anchorPosMs +
              (_playStopwatch.elapsedMilliseconds * _playbackSpeed).round())
          .clamp(0, math.max(0, _durationMs))
          .toInt();

      if (_loopStartMs != null && _loopEndMs != null && estMs >= _loopEndMs!) {
        unawaited(_wrapAudioLoop());
        return;
      }
      _updatePositionState(estMs, notifyScroll: true);
    });

    // Periodic native MediaPlayer clock re-sync to eliminate any drift
    _pollTimer = Timer.periodic(const Duration(milliseconds: 220), (_) async {
      if (_state != AudioSyncState.playing) return;
      try {
        final info = await _channel.invokeMapMethod<String, dynamic>('getAudioPosition');
        if (info == null || _state != AudioSyncState.playing) return;
        final pos = (info['positionMs'] as num?)?.toInt() ?? _positionMs;
        final playing = info['isPlaying'] == true;
        final completed = info['completed'] == true;
        if (completed || (!playing && pos >= _durationMs - 150)) {
          if (_loopStartMs != null && _loopEndMs != null) {
            await _wrapAudioLoop();
          } else {
            _stopTimers();
            _playStopwatch.stop();
            _state = AudioSyncState.paused;
            _updatePositionState(_durationMs, notifyScroll: true);
            notifyListeners();
          }
          return;
        }
        _anchorPosMs = pos;
        _playStopwatch
          ..reset()
          ..start();
        notifyListeners();
      } catch (_) {}
    });
  }

  Future<void> _wrapAudioLoop() async {
    final start = _loopStartMs;
    if (start == null) return;
    await seekTo(start);
    onLoopWrapped?.call();
  }

  void _updatePositionState(int posMs, {required bool notifyScroll}) {
    _positionMs = posMs;
    if (_keyframes.isEmpty || _eventCount == 0) return;
    final fracIdx = AudioScoreAligner.fractionalEventIndexAt(_keyframes, posMs);
    final evIdx = fracIdx.floor().clamp(0, _eventCount - 1);
    _currentPlayheadPosition = AudioScoreAligner.stripPositionForFractionalEvent(
      _timeline,
      fracIdx,
    );
    if (evIdx != _currentEventIndex || _playedEventIndices.isEmpty) {
      _currentEventIndex = evIdx;
      final startEv = _keyframes.first.eventIndex.clamp(0, evIdx);
      _playedEventIndices = {for (var i = startEv; i <= evIdx; i++) i};
    }
    if (notifyScroll) {
      onScrollFrame(fracIdx, evIdx);
    }
  }

  void _stopTimers() {
    _frameTimer?.cancel();
    _frameTimer = null;
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> unload() async {
    _stopTimers();
    _playStopwatch.stop();
    if (isSupportedPlatform) {
      try {
        await _channel.invokeMethod<bool>('stopAudio');
      } catch (_) {}
    }
    final oldPath = _audioPath;
    final shouldDelete = _ownsAudioFile;
    _audioPath = null;
    _ownsAudioFile = false;
    if (shouldDelete && oldPath != null && oldPath.isNotEmpty) {
      try {
        final f = File(oldPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    _audioName = '';
    _statusMessage = '';
    _durationMs = 0;
    _positionMs = 0;
    _playbackSpeed = 1.0;
    _keyframes = const [];
    _timeline = const [];
    _currentPlayheadPosition = null;
    _eventCount = 0;
    _currentEventIndex = 0;
    _playedEventIndices = const {};
    _loopStartMs = null;
    _loopEndMs = null;
    _state = AudioSyncState.idle;
    notifyListeners();
  }

  /// Export a 30 FPS H.264 + AAC scrolling-score MP4 video using native Android MediaCodec/MediaMuxer.
  Future<VideoExportResult> exportScrollingVideo({
    required String scoreName,
    required List<StaveStripSegment> segments,
    required List<ScoreBeatEvent> timeline,
    required Map<int, String> pageImagePaths,
    required int width,
    required int height,
    required bool showPlayhead,
    required bool showPlayedNoteBoxes,
    PracticeSection? sectionOnly,
    required void Function(VideoExportProgress) onProgress,
  }) async {
    if (_audioPath == null) {
      throw StateError('No audio file loaded.');
    }
    if (isPlaying) {
      await pause();
    }

    // Compute exact horizontal strip geometry for target video resolution (matches viewport layout!)
    const double staveGap = 4.0;
    const double playheadFrac = 0.28;
    final vh = height.toDouble();
    final cropHeights = segments.map((s) => s.cropHeight).toList()..sort();
    final medianCropH = math.max(1.0, cropHeights[cropHeights.length ~/ 2]);
    final refScale = vh / medianCropH;

    final segLefts = List<double>.filled(segments.length, 0.0);
    final segWidths = List<double>.filled(segments.length, 0.0);
    final segTops = List<double>.filled(segments.length, 0.0);
    final segHeights = List<double>.filled(segments.length, 0.0);

    final segmentMaps = <Map<String, dynamic>>[];
    double x = 0.0;
    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      final scale = math.min(vh / seg.cropHeight, refScale * 1.15);
      final h = seg.cropHeight * scale;
      final w = seg.cropWidth * scale;
      final top = (vh - h) / 2.0;
      segLefts[i] = x;
      segWidths[i] = w;
      segTops[i] = top;
      segHeights[i] = h;

      final norm = seg.normalizedSourceRect;
      segmentMaps.add({
        'pageIndex': seg.pageIndex,
        'srcLeft': norm.left,
        'srcTop': norm.top,
        'srcRight': norm.right,
        'srcBottom': norm.bottom,
        'left': x,
        'width': w,
        'top': top,
        'height': h,
      });
      x += w + staveGap;
    }
    final baseTotalWidth = math.max(width.toDouble(), x - staveGap);

    double docXForEventIdx(int idx) {
      if (timeline.isEmpty) return 0.0;
      final ev = timeline[idx.clamp(0, timeline.length - 1)];
      final s = ev.segmentIndex.clamp(0, segments.length - 1);
      return segLefts[s] + ev.segmentFracX * segWidths[s];
    }

    int startAudioMs = 0;
    int exportDurationMs = math.max(500, _durationMs);
    if (sectionOnly != null && timeline.isNotEmpty) {
      final bounds = sectionOnly.resolveTimelineBounds(timeline);
      if (bounds != null) {
        final sMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, bounds.$1);
        final eMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, bounds.$2);
        if (eMs > sMs + 400) {
          startAudioMs = sMs;
          exportDurationMs = eMs - sMs;
        }
      }
    }

    // Build video keyframes relative to startAudioMs
    final videoKeyframes = <Map<String, dynamic>>[];
    for (final kf in _keyframes) {
      final relMs = kf.timeMs - startAudioMs;
      if (relMs < -500 || relMs > exportDurationMs + 500) continue;
      videoKeyframes.add({
        'timeMs': relMs.clamp(0, exportDurationMs),
        'docX': docXForEventIdx(kf.eventIndex),
      });
    }
    if (videoKeyframes.isEmpty) {
      final startDocX = docXForEventIdx(
        AudioScoreAligner.eventIndexAt(_keyframes, startAudioMs, timeline.length),
      );
      final endDocX = docXForEventIdx(
        AudioScoreAligner.eventIndexAt(
          _keyframes,
          startAudioMs + exportDurationMs,
          timeline.length,
        ),
      );
      videoKeyframes.add({'timeMs': 0, 'docX': startDocX});
      videoKeyframes.add({'timeMs': exportDurationMs, 'docX': endDocX});
    }

    // Optional unfilled note outline boxes for the video
    final noteBoxes = <Map<String, dynamic>>[];
    if (showPlayedNoteBoxes && timeline.isNotEmpty) {
      for (var i = 0; i < timeline.length; i++) {
        final ev = timeline[i];
        final evTimeMs = AudioScoreAligner.timeMsForEventIndex(_keyframes, i) - startAudioMs;
        if (evTimeMs < 0 || evTimeMs > exportDurationMs) continue;
        final nextTimeMs = (i + 1 < timeline.length)
            ? (AudioScoreAligner.timeMsForEventIndex(_keyframes, i + 1) - startAudioMs)
            : exportDurationMs;
        final sIdx = ev.segmentIndex.clamp(0, segments.length - 1);
        final seg = segments[sIdx];
        final sx = segWidths[sIdx] / seg.cropWidth;
        final sy = segHeights[sIdx] / seg.cropHeight;
        for (final note in ev.notes) {
          final r = note.rect;
          noteBoxes.add({
            'timeMs': evTimeMs,
            'endTimeMs': math.max(evTimeMs + 120, nextTimeMs),
            'left': segLefts[sIdx] + (r.left - seg.leftX) * sx - 2.5,
            'top': segTops[sIdx] + (r.top - seg.cropTopY) * sy - 2.5,
            'right': segLefts[sIdx] + (r.right - seg.leftX) * sx + 2.5,
            'bottom': segTops[sIdx] + (r.bottom - seg.cropTopY) * sy + 2.5,
          });
        }
      }
      noteBoxes.sort((a, b) => (a['timeMs'] as int).compareTo(b['timeMs'] as int));
    }

    final safeBase = scoreName.replaceAll(RegExp(r'[^a-zA-Z0-9._ -]'), '_').trim();
    final fileName = '${safeBase.isEmpty ? 'CheatMusic' : safeBase}_scrolling.mp4';

    StreamSubscription<dynamic>? progressSub;
    try {
      progressSub = _exportProgressChannel.receiveBroadcastStream().listen((event) {
        if (event is Map) {
          final prog = (event['progress'] as num?)?.toDouble() ?? 0.0;
          final stage = (event['stage'] as String?) ?? 'Rendering video...';
          onProgress(VideoExportProgress(progress: prog, stage: stage));
        }
      });

      final res = await _channel.invokeMapMethod<String, dynamic>('exportVideo', {
        'audioPath': _audioPath,
        'outputFileName': fileName,
        'width': width,
        'height': height,
        'fps': 30,
        'startAudioMs': startAudioMs,
        'durationMs': exportDurationMs,
        'showPlayhead': showPlayhead,
        'playheadFrac': playheadFrac,
        'baseTotalWidth': baseTotalWidth,
        'pageImagePaths': pageImagePaths.map((k, v) => MapEntry(k.toString(), v)),
        'segments': segmentMaps,
        'keyframes': videoKeyframes,
        'noteBoxes': noteBoxes,
      });
      if (res == null) {
        throw StateError('Video export returned no result.');
      }
      return VideoExportResult(
        uri: (res['uri'] as String?) ?? '',
        displayPath: (res['displayPath'] as String?) ?? 'Movies/CheatMusic/$fileName',
      );
    } finally {
      await progressSub?.cancel();
    }
  }

  Future<void> cancelVideoExport() async {
    if (!isSupportedPlatform) return;
    try {
      await _channel.invokeMethod<bool>('cancelExport');
    } catch (_) {}
  }

  Future<bool> openVideo(String uri) async {
    if (!isSupportedPlatform || uri.isEmpty) return false;
    try {
      return (await _channel.invokeMethod<bool>('openVideo', {'uri': uri})) == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> shareVideo(String uri, String title) async {
    if (!isSupportedPlatform || uri.isEmpty) return false;
    try {
      return (await _channel.invokeMethod<bool>('shareVideo', {
            'uri': uri,
            'title': title,
          })) ==
          true;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    _stopTimers();
    _playStopwatch.stop();
    unawaited(unload());
    super.dispose();
  }
}
