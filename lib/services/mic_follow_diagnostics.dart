import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../rendering/stave_strip_framing.dart';

double _safeRound(double value, int decimals) {
  if (!value.isFinite) return 0.0;
  final factor = math.pow(10, decimals);
  return (value * factor).round() / factor;
}

/// Supported quick issue labels for manual cursor drags, notes, and auto-detected Mic Follow errors.
class MicFollowIssueTypes {
  static const String jumpedAhead = 'jumped_ahead';
  static const String stuck = 'stuck';
  static const String jumpedBack = 'jumped_back';
  static const String offScreen = 'off_screen';
  static const String wrongNote = 'wrong_note';
  static const String other = 'other';

  static const List<(String id, String label)> all = [
    (jumpedAhead, 'Too far ahead'),
    (stuck, 'Fell behind / stuck'),
    (offScreen, 'Score off-screen'),
    (jumpedBack, 'Jumped back'),
    (wrongNote, 'Wrong note heard'),
    (other, 'Other'),
  ];

  static String labelFor(String id) {
    for (final item in all) {
      if (item.$1 == id) return item.$2;
    }
    return 'Other';
  }
}

/// Origin of a [MicFollowErrorMarker] in a diagnostic recording session.
class MicFollowMarkerSource {
  static const String cursorDrag = 'cursor_drag';
  static const String manualScroll = 'manual_scroll';
  static const String autoJump = 'auto_jump';
  static const String manualNote = 'manual_note';
}

/// Preset context tags for fast 1-tap annotation of a recorded sight-reading environment.
class MicFollowContextTags {
  static const List<String> presets = [
    'Acoustic Piano',
    'Digital Piano',
    'Sustain Pedal',
    'First Sight-Read',
    'Slow Practice',
    'Fast Tempo',
    'Room Noise',
  ];
}

/// Aggregate microphone signal quality & tuning summary captured across a recording session.
class MicAudioHealthSummary {
  final int totalFrames;
  final int activeFrames;
  final int silentFrames;
  final int broadbandRejectedFrames;
  final int clippingFrames;
  final double avgActiveRms;
  final double peakRms;
  final double estimatedTuningCents;

  const MicAudioHealthSummary({
    required this.totalFrames,
    required this.activeFrames,
    required this.silentFrames,
    required this.broadbandRejectedFrames,
    required this.clippingFrames,
    required this.avgActiveRms,
    required this.peakRms,
    required this.estimatedTuningCents,
  });

  double get silenceRatio => totalFrames > 0 ? silentFrames / totalFrames : 0.0;
  double get broadbandRejectRatio =>
      totalFrames > 0 ? broadbandRejectedFrames / totalFrames : 0.0;

  bool get hasWarning =>
      totalFrames > 0 &&
      (clippingFrames >= 5 || activeFrames == 0 || avgActiveRms < 0.015);

  String get statusLabel {
    if (totalFrames == 0) return 'No audio stats';
    if (activeFrames == 0) return 'No piano signal';
    if (clippingFrames >= 5) return 'Mic clipping';
    if (avgActiveRms < 0.015) return 'Quiet mic';
    if (broadbandRejectRatio > 0.45) return 'Noisy room';
    return 'Audio healthy';
  }

  Map<String, dynamic> toJson() => {
        'totalFrames': totalFrames,
        'activeFrames': activeFrames,
        'silentFrames': silentFrames,
        'broadbandRejectedFrames': broadbandRejectedFrames,
        'clippingFrames': clippingFrames,
        'silenceRatio': _safeRound(silenceRatio, 3),
        'broadbandRejectRatio': _safeRound(broadbandRejectRatio, 3),
        'avgActiveRms': _safeRound(avgActiveRms, 5),
        'peakRms': _safeRound(peakRms, 5),
        'estimatedTuningCents': _safeRound(estimatedTuningCents, 1),
        'status': statusLabel,
      };
}

/// Session-level optimization metrics centered on minimizing manual cursor drags.
class MicFollowSessionMetrics {
  final int durationMs;
  final int manualCursorDragCount;
  final double dragsPerMinute;
  final int offScreenDragCount;
  final int manualScrollCount;
  final int totalManualInterventions;
  final int longestHandsFreeMs;
  final int meanTimeBetweenDragsMs;
  final int detectedEventCount;
  final int matchedStepCount;
  final int maxStalledEvents;
  final int bigJumpCount;
  final int rescuedBigJumpCount;
  final int selfRecoveredBigJumpCount;

  const MicFollowSessionMetrics({
    required this.durationMs,
    required this.manualCursorDragCount,
    required this.dragsPerMinute,
    required this.offScreenDragCount,
    required this.manualScrollCount,
    required this.totalManualInterventions,
    required this.longestHandsFreeMs,
    required this.meanTimeBetweenDragsMs,
    required this.detectedEventCount,
    required this.matchedStepCount,
    required this.maxStalledEvents,
    required this.bigJumpCount,
    required this.rescuedBigJumpCount,
    required this.selfRecoveredBigJumpCount,
  });

  String get ratingLabel {
    if (manualCursorDragCount == 0 && manualScrollCount == 0) return 'Hands-Free';
    if (manualCursorDragCount == 0) return 'No Cursor Drags';
    if (dragsPerMinute <= 0.5) return 'Strong';
    if (dragsPerMinute <= 1.5) return 'Fair';
    return 'Needs Tuning';
  }

  static MicFollowSessionMetrics compute({
    required int durationMs,
    required List<MicDiagnosticTraceEntry> trace,
    required List<MicFollowErrorMarker> markers,
  }) {
    final safeDur = math.max(0, durationMs);
    final dragTraceEntries = trace.where((e) => e.isManualDrag).toList();
    final dragMarkers = markers.where((m) => m.isManualDrag).toList();
    final scrollEntries = trace.where((e) => e.isManualScroll).toList();
    final detectedEntries = trace.where((e) => e.type == 'detected').toList();
    final bigJumps = trace.where((e) => e.isBigJump).toList();

    final dragTimes = (dragTraceEntries.isNotEmpty
            ? dragTraceEntries.map((e) => e.dragStartTimeMs ?? e.timeMs)
            : dragMarkers.map((m) => m.dragStartTimeMs ?? m.timeMs))
        .toList()
      ..sort();

    final dragCount = dragTimes.length;
    final scrollCount = scrollEntries.length;
    final dragsPerMin = safeDur > 0 ? dragCount / (safeDur / 60000.0) : 0.0;

    final offScreenCount = dragTraceEntries.isNotEmpty
        ? dragTraceEntries.where((e) => e.wasTargetOffScreen == true).length
        : dragMarkers.where((m) => m.wasTargetOffScreen == true).length;

    int longestGap = safeDur;
    if (dragTimes.isNotEmpty) {
      longestGap = 0;
      var prev = 0;
      for (final t in dragTimes) {
        final clamped = t.clamp(prev, math.max(prev, safeDur)).toInt();
        longestGap = math.max(longestGap, clamped - prev);
        prev = clamped;
      }
      longestGap = math.max(longestGap, math.max(0, safeDur - prev));
    }

    final meanGap = dragCount > 0 ? safeDur ~/ (dragCount + 1) : safeDur;

    var matchedSteps = 0;
    var maxStalled = 0;
    for (final e in detectedEntries) {
      if (e.nextEventIndex != null) matchedSteps++;
      if (e.stalledCount > maxStalled) maxStalled = e.stalledCount;
    }

    var rescuedJumps = 0;
    for (final jump in bigJumps) {
      final wasRescued = dragTimes.any((t) => t >= jump.timeMs - 500 && t <= jump.timeMs + 4500);
      if (wasRescued) rescuedJumps++;
    }

    return MicFollowSessionMetrics(
      durationMs: safeDur,
      manualCursorDragCount: dragCount,
      dragsPerMinute: dragsPerMin,
      offScreenDragCount: offScreenCount,
      manualScrollCount: scrollCount,
      totalManualInterventions: dragCount + scrollCount,
      longestHandsFreeMs: longestGap,
      meanTimeBetweenDragsMs: meanGap,
      detectedEventCount: detectedEntries.length,
      matchedStepCount: matchedSteps,
      maxStalledEvents: maxStalled,
      bigJumpCount: bigJumps.length,
      rescuedBigJumpCount: rescuedJumps,
      selfRecoveredBigJumpCount: math.max(0, bigJumps.length - rescuedJumps),
    );
  }

  Map<String, dynamic> toJson() => {
        'objective': 'minimize_manual_cursor_drags',
        'rating': ratingLabel,
        'manualCursorDrags': manualCursorDragCount,
        'dragsPerMinute': _safeRound(dragsPerMinute, 2),
        'offScreenDrags': offScreenDragCount,
        'manualScrollRescues': manualScrollCount,
        'totalManualInterventions': totalManualInterventions,
        'longestHandsFreeMs': longestHandsFreeMs,
        'meanTimeBetweenDragsMs': meanTimeBetweenDragsMs,
        'detectedEventCount': detectedEventCount,
        'matchedStepCount': matchedStepCount,
        'maxStalledEvents': maxStalledEvents,
        'bigJumpCount': bigJumpCount,
        'rescuedBigJumpCount': rescuedBigJumpCount,
        'selfRecoveredBigJumpCount': selfRecoveredBigJumpCount,
      };
}

/// One deterministic event logged during a live Mic Follow session.
class MicDiagnosticTraceEntry {
  final int timeMs;

  /// `'detected'` | `'cursor_drag'` | `'manual_scroll'` | `'manual_sync'` | `'loop_wrap'` | `'error_flag'`
  final String type;
  final List<int> newMidiNotes;
  final List<int> allMidiNotes;
  final String label;
  final double? rms;
  final double? maxMag;
  final double? tonality;
  final double? peakPowerRatio;
  final int prevEventIndex;
  final int? nextEventIndex;
  final int delta;
  final int? bestCandidateIndex;
  final double? bestCandidateSim;
  final double? currentIndexSim;
  final double? nextIndexSim;
  final int stalledCount;
  final bool didRelocalize;
  final bool didWrap;
  final List<int>? visibleBounds;
  final List<int> expectedPrevMidis;
  final List<int> expectedNextMidis;
  final int? pageIndex;
  final int? segmentIndex;
  final int? dragStartTimeMs;
  final int? dragDurationMs;
  final bool? wasTargetOffScreen;

  const MicDiagnosticTraceEntry({
    required this.timeMs,
    required this.type,
    this.newMidiNotes = const [],
    this.allMidiNotes = const [],
    this.label = '',
    this.rms,
    this.maxMag,
    this.tonality,
    this.peakPowerRatio,
    required this.prevEventIndex,
    this.nextEventIndex,
    this.delta = 0,
    this.bestCandidateIndex,
    this.bestCandidateSim,
    this.currentIndexSim,
    this.nextIndexSim,
    this.stalledCount = 0,
    this.didRelocalize = false,
    this.didWrap = false,
    this.visibleBounds,
    this.expectedPrevMidis = const [],
    this.expectedNextMidis = const [],
    this.pageIndex,
    this.segmentIndex,
    this.dragStartTimeMs,
    this.dragDurationMs,
    this.wasTargetOffScreen,
  });

  bool get isBigJump =>
      type == 'detected' &&
      nextEventIndex != null &&
      !didWrap &&
      (didRelocalize || delta.abs() >= 5 || delta <= -2);

  bool get isManualDrag => type == 'cursor_drag';

  bool get isManualScroll => type == 'manual_scroll' || type == 'manual_sync';

  Map<String, dynamic> toJson() => {
        'timeMs': timeMs,
        'type': type,
        if (newMidiNotes.isNotEmpty) 'newMidiNotes': newMidiNotes,
        if (allMidiNotes.isNotEmpty) 'allMidiNotes': allMidiNotes,
        if (label.isNotEmpty) 'label': label,
        if (rms != null) 'rms': double.parse(rms!.toStringAsFixed(5)),
        if (maxMag != null) 'maxMag': double.parse(maxMag!.toStringAsFixed(3)),
        if (tonality != null) 'tonality': double.parse(tonality!.toStringAsFixed(1)),
        if (peakPowerRatio != null)
          'peakPowerRatio': double.parse(peakPowerRatio!.toStringAsFixed(3)),
        'prevEventIndex': prevEventIndex,
        'nextEventIndex': nextEventIndex,
        'delta': delta,
        if (bestCandidateIndex != null) 'bestCandidateIndex': bestCandidateIndex,
        if (bestCandidateSim != null)
          'bestCandidateSim': double.parse(bestCandidateSim!.toStringAsFixed(3)),
        if (currentIndexSim != null)
          'currentIndexSim': double.parse(currentIndexSim!.toStringAsFixed(3)),
        if (nextIndexSim != null)
          'nextIndexSim': double.parse(nextIndexSim!.toStringAsFixed(3)),
        'stalledCount': stalledCount,
        if (didRelocalize) 'didRelocalize': true,
        if (didWrap) 'didWrap': true,
        if (visibleBounds != null) 'visibleBounds': visibleBounds,
        if (expectedPrevMidis.isNotEmpty) 'expectedPrevMidis': expectedPrevMidis,
        if (expectedNextMidis.isNotEmpty) 'expectedNextMidis': expectedNextMidis,
        if (pageIndex != null) 'pageIndex': pageIndex,
        if (segmentIndex != null) 'segmentIndex': segmentIndex,
        if (dragStartTimeMs != null) 'dragStartTimeMs': dragStartTimeMs,
        if (dragDurationMs != null) 'dragDurationMs': dragDurationMs,
        if (wasTargetOffScreen != null) 'wasTargetOffScreen': wasTargetOffScreen,
      };
}

/// A timestamped error or ground-truth intervention marker (manual cursor drag, manual note,
/// or auto-detected big jump).
class MicFollowErrorMarker {
  final String id;
  final int timeMs;
  final int eventIndex;
  final int pageIndex;
  final int segmentIndex;
  final int? fromEventIndex;
  final int? fromPageIndex;
  final int? fromSegmentIndex;
  final int? delta;
  final String heardLabel;
  final bool autoDetected;
  final String source;
  final String issueType;
  final String note;
  final int? dragStartTimeMs;
  final int? dragDurationMs;
  final bool? wasTargetOffScreen;
  final List<int>? visibleBoundsBefore;
  final List<String> recentHeardNotes;
  final bool rescuedBigJump;

  const MicFollowErrorMarker({
    required this.id,
    required this.timeMs,
    required this.eventIndex,
    required this.pageIndex,
    required this.segmentIndex,
    this.fromEventIndex,
    this.fromPageIndex,
    this.fromSegmentIndex,
    this.delta,
    this.heardLabel = '',
    this.autoDetected = false,
    String? source,
    this.issueType = MicFollowIssueTypes.jumpedAhead,
    this.note = '',
    this.dragStartTimeMs,
    this.dragDurationMs,
    this.wasTargetOffScreen,
    this.visibleBoundsBefore,
    this.recentHeardNotes = const [],
    this.rescuedBigJump = false,
  }) : source = source ??
            (autoDetected
                ? MicFollowMarkerSource.autoJump
                : MicFollowMarkerSource.cursorDrag);

  bool get isManualDrag => source == MicFollowMarkerSource.cursorDrag;

  MicFollowErrorMarker copyWith({
    int? timeMs,
    int? eventIndex,
    int? pageIndex,
    int? segmentIndex,
    int? fromEventIndex,
    int? fromPageIndex,
    int? fromSegmentIndex,
    int? delta,
    String? heardLabel,
    bool? autoDetected,
    String? source,
    String? issueType,
    String? note,
    int? dragStartTimeMs,
    int? dragDurationMs,
    bool? wasTargetOffScreen,
    List<int>? visibleBoundsBefore,
    List<String>? recentHeardNotes,
    bool? rescuedBigJump,
  }) {
    return MicFollowErrorMarker(
      id: id,
      timeMs: timeMs ?? this.timeMs,
      eventIndex: eventIndex ?? this.eventIndex,
      pageIndex: pageIndex ?? this.pageIndex,
      segmentIndex: segmentIndex ?? this.segmentIndex,
      fromEventIndex: fromEventIndex ?? this.fromEventIndex,
      fromPageIndex: fromPageIndex ?? this.fromPageIndex,
      fromSegmentIndex: fromSegmentIndex ?? this.fromSegmentIndex,
      delta: delta ?? this.delta,
      heardLabel: heardLabel ?? this.heardLabel,
      autoDetected: autoDetected ?? this.autoDetected,
      source: source ?? this.source,
      issueType: issueType ?? this.issueType,
      note: note ?? this.note,
      dragStartTimeMs: dragStartTimeMs ?? this.dragStartTimeMs,
      dragDurationMs: dragDurationMs ?? this.dragDurationMs,
      wasTargetOffScreen: wasTargetOffScreen ?? this.wasTargetOffScreen,
      visibleBoundsBefore: visibleBoundsBefore ?? this.visibleBoundsBefore,
      recentHeardNotes: recentHeardNotes ?? this.recentHeardNotes,
      rescuedBigJump: rescuedBigJump ?? this.rescuedBigJump,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'timeMs': timeMs,
        'source': source,
        'eventIndex': eventIndex,
        'pageIndex': pageIndex,
        'segmentIndex': segmentIndex,
        if (fromEventIndex != null) 'fromEventIndex': fromEventIndex,
        if (fromPageIndex != null) 'fromPageIndex': fromPageIndex,
        if (fromSegmentIndex != null) 'fromSegmentIndex': fromSegmentIndex,
        if (delta != null) 'delta': delta,
        if (heardLabel.isNotEmpty) 'heardLabel': heardLabel,
        'autoDetected': autoDetected,
        'issueType': issueType,
        'note': note,
        if (dragStartTimeMs != null) 'dragStartTimeMs': dragStartTimeMs,
        if (dragDurationMs != null) 'dragDurationMs': dragDurationMs,
        if (wasTargetOffScreen != null) 'wasTargetOffScreen': wasTargetOffScreen,
        if (visibleBoundsBefore != null) 'visibleBoundsBefore': visibleBoundsBefore,
        if (recentHeardNotes.isNotEmpty) 'recentHeardNotes': recentHeardNotes,
        if (rescuedBigJump) 'rescuedBigJump': true,
      };
}

/// Complete self-contained Mic Follow diagnostic recording session ready to export as `.zip`.
class MicFollowDiagnosticSession {
  final String audioPath;
  final int durationMs;
  final String scoreFileName;
  final String readerMode;
  final String orientation;
  final bool limitRecoveryToScreen;
  final int sampleRate;
  final int hopSamples;
  final int initialEventIndex;
  final int? loopStartIndex;
  final int? loopEndIndex;
  final List<ScoreBeatEvent> timeline;
  final List<MicDiagnosticTraceEntry> trace;
  final List<MicFollowErrorMarker> markers;
  final String sessionNotes;
  final List<String> contextTags;
  final MicAudioHealthSummary? audioHealth;
  final Map<String, dynamic> readerSettings;
  final int? pageCount;
  final int? staveCount;
  final DateTime recordedAtUtc;

  MicFollowDiagnosticSession({
    required this.audioPath,
    required this.durationMs,
    required this.scoreFileName,
    required this.readerMode,
    required this.orientation,
    required this.limitRecoveryToScreen,
    this.sampleRate = 22050,
    this.hopSamples = 1024,
    required this.initialEventIndex,
    this.loopStartIndex,
    this.loopEndIndex,
    required this.timeline,
    required this.trace,
    required this.markers,
    this.sessionNotes = '',
    this.contextTags = const [],
    this.audioHealth,
    this.readerSettings = const {},
    this.pageCount,
    this.staveCount,
    DateTime? recordedAtUtc,
  }) : recordedAtUtc = recordedAtUtc ?? DateTime.now().toUtc();

  MicFollowSessionMetrics get metrics => MicFollowSessionMetrics.compute(
        durationMs: durationMs,
        trace: trace,
        markers: markers,
      );

  Map<String, dynamic> toJson() {
    final m = metrics;
    final manualDrags = markers.where((e) => e.isManualDrag).map((e) => e.toJson()).toList();
    return {
      'schemaVersion': 2,
      'optimizationTarget': 'minimize_manual_cursor_drags',
      'recordedAtUtc': recordedAtUtc.toIso8601String(),
      'scoreFileName': scoreFileName,
      if (pageCount != null) 'pageCount': pageCount,
      if (staveCount != null) 'staveCount': staveCount,
      'readerMode': readerMode,
      'orientation': orientation,
      'settings': {
        'limitRecoveryToScreen': limitRecoveryToScreen,
        ...readerSettings,
      },
      'audio': {
        'file': 'audio.wav',
        'sampleRate': sampleRate,
        'hopSamples': hopSamples,
        'channels': 1,
        'bitsPerSample': 16,
        'durationMs': durationMs,
      },
      if (audioHealth != null) 'audioHealth': audioHealth!.toJson(),
      'metrics': m.toJson(),
      'tracking': {
        'initialEventIndex': initialEventIndex,
        'loopStartIndex': loopStartIndex,
        'loopEndIndex': loopEndIndex,
        'totalTimelineEvents': timeline.length,
        'traceEventCount': trace.length,
        'bigJumpCount': m.bigJumpCount,
        'manualCursorDragCount': m.manualCursorDragCount,
        'manualRescueCount': m.totalManualInterventions,
      },
      if (contextTags.isNotEmpty) 'contextTags': contextTags,
      'sessionNotes': sessionNotes,
      'manualDrags': manualDrags,
      'errorMarkers': markers.map((e) => e.toJson()).toList(growable: false),
      'scoreTimeline': timeline
          .map(
            (ev) => {
              'index': ev.index,
              'pageIndex': ev.pageIndex,
              'segmentIndex': ev.segmentIndex,
              'segmentFracX': double.parse(ev.segmentFracX.toStringAsFixed(4)),
              'nativeX': double.parse(ev.nativeX.toStringAsFixed(1)),
              'midiNotes': (ev.midiNotes.toList()..sort()),
              'pitchClasses': (ev.pitchClasses.toList()..sort()),
            },
          )
          .toList(growable: false),
      'trace': trace.map((e) => e.toJson()).toList(growable: false),
    };
  }
}

class SavedDiagnosticFile {
  final String uri;
  final String displayPath;

  const SavedDiagnosticFile({required this.uri, required this.displayPath});
}

/// Builds, saves, and shares self-contained `.zip` diagnostic bundles (`audio.wav` +
/// `session.json` + `summary.txt`) for offline Mic Follow tuning and replay.
class MicFollowDiagnosticExporter {
  static const MethodChannel _channel =
      MethodChannel('com.cheatmusic.cheatmusic_reader/audio_sync');

  static String formatTimestamp(int ms) {
    final safe = math.max(0, ms);
    final totalSec = safe ~/ 1000;
    final tenths = (safe % 1000) ~/ 100;
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}.$tenths';
  }

  static String formatDurationCompact(int ms) {
    final safe = math.max(0, ms);
    final totalSec = safe ~/ 1000;
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  /// Merge manual cursor drags / user markers with auto-detected big cursor jumps from [trace].
  ///
  /// - If the user manually dragged the cursor within `-0.5s .. +4.5s` of an auto-detected big
  ///   jump, the drag marker is tagged `rescuedBigJump: true` (preserving the drag's exact
  ///   ground-truth `fromEventIndex -> eventIndex`) instead of creating a duplicate marker.
  /// - If a user marker has no `delta` (e.g. a timestamped manual note), it is enriched with the
  ///   nearby jump's `fromEventIndex` / `delta`.
  static List<MicFollowErrorMarker> mergeWithAutoDetectedJumps({
    required List<MicFollowErrorMarker> userMarkers,
    required List<MicDiagnosticTraceEntry> trace,
    required List<ScoreBeatEvent> timeline,
  }) {
    final merged = List<MicFollowErrorMarker>.from(userMarkers);
    var autoCounter = 0;

    for (final entry in trace) {
      if (!entry.isBigJump || entry.nextEventIndex == null) continue;
      final toIdx = entry.nextEventIndex!;
      final fromIdx = entry.prevEventIndex;
      final toEv = (toIdx >= 0 && toIdx < timeline.length) ? timeline[toIdx] : null;
      final fromEv = (fromIdx >= 0 && fromIdx < timeline.length) ? timeline[fromIdx] : null;
      final inferredType = entry.delta < 0
          ? MicFollowIssueTypes.jumpedBack
          : MicFollowIssueTypes.jumpedAhead;

      // Check if user manually dragged or placed a marker near this jump.
      int nearbyUserIdx = -1;
      for (var i = 0; i < merged.length; i++) {
        final m = merged[i];
        if (m.autoDetected) continue;
        final compareMs = m.isManualDrag ? (m.dragStartTimeMs ?? m.timeMs) : m.timeMs;
        final dt = compareMs - entry.timeMs;
        final matchesWindow = m.isManualDrag
            ? (dt >= -500 && dt <= 4500)
            : (dt.abs() <= 2500);
        if (matchesWindow) {
          nearbyUserIdx = i;
          break;
        }
      }

      if (nearbyUserIdx >= 0) {
        final existing = merged[nearbyUserIdx];
        if (existing.isManualDrag) {
          merged[nearbyUserIdx] = existing.copyWith(
            rescuedBigJump: true,
            heardLabel: existing.heardLabel.isNotEmpty ? existing.heardLabel : entry.label,
          );
        } else if (existing.delta == null) {
          merged[nearbyUserIdx] = existing.copyWith(
            fromEventIndex: fromIdx,
            fromPageIndex: fromEv?.pageIndex,
            fromSegmentIndex: fromEv?.segmentIndex,
            delta: entry.delta,
            heardLabel: existing.heardLabel.isNotEmpty ? existing.heardLabel : entry.label,
            issueType: existing.issueType == MicFollowIssueTypes.other
                ? inferredType
                : existing.issueType,
            rescuedBigJump: true,
          );
        }
        continue;
      }

      autoCounter++;
      merged.add(
        MicFollowErrorMarker(
          id: 'auto_${entry.timeMs}_$autoCounter',
          timeMs: entry.timeMs,
          eventIndex: toIdx,
          pageIndex: toEv?.pageIndex ?? entry.pageIndex ?? 0,
          segmentIndex: toEv?.segmentIndex ?? entry.segmentIndex ?? 0,
          fromEventIndex: fromIdx,
          fromPageIndex: fromEv?.pageIndex,
          fromSegmentIndex: fromEv?.segmentIndex,
          delta: entry.delta,
          heardLabel: entry.label,
          autoDetected: true,
          source: MicFollowMarkerSource.autoJump,
          issueType: inferredType,
        ),
      );
    }

    merged.sort((a, b) => a.timeMs.compareTo(b.timeMs));
    return merged;
  }

  /// Build a clean human-readable report (`summary.txt`) embedded inside the `.zip`.
  static String buildHumanSummary(MicFollowDiagnosticSession session) {
    final buf = StringBuffer();
    final m = session.metrics;
    final manualDrags = session.markers.where((e) => e.isManualDrag).toList();
    final otherMarkers = session.markers.where((e) => !e.isManualDrag).toList();
    final scrolls = session.trace.where((e) => e.isManualScroll).toList();

    buf.writeln('CheatMusic Mic Follow Sight-Reading Report');
    buf.writeln('==========================================');
    buf.writeln('Score: ${session.scoreFileName}');
    buf.writeln('Recorded (UTC): ${session.recordedAtUtc.toIso8601String()}');
    buf.writeln('Duration: ${formatTimestamp(session.durationMs)} (${session.durationMs} ms)');
    buf.writeln('Reader Mode: ${session.readerMode} (${session.orientation})');
    buf.writeln('Limit Stuck Recovery to Screen: ${session.limitRecoveryToScreen}');
    buf.writeln(
      'Timeline Beats: ${session.timeline.length} (started at beat ${session.initialEventIndex})',
    );
    buf.writeln('');
    buf.writeln('Optimization Scorecard (Primary Metric: Minimize Manual Cursor Drags)');
    buf.writeln('---------------------------------------------------------------------');
    buf.writeln('Rating: ${m.ratingLabel}');
    buf.writeln(
      'Manual Cursor Drags: ${m.manualCursorDragCount} '
      '(${m.dragsPerMinute.toStringAsFixed(2)}/min, ${m.offScreenDragCount} off-screen)',
    );
    buf.writeln(
      'Longest Hands-Free Stretch: ${formatTimestamp(m.longestHandsFreeMs)} '
      '(mean between drags: ${formatTimestamp(m.meanTimeBetweenDragsMs)})',
    );
    buf.writeln(
      'Manual Viewport Scrolls: ${m.manualScrollCount} | '
      'Detected Events: ${m.detectedEventCount} (${m.matchedStepCount} matched, max stall ${m.maxStalledEvents})',
    );
    buf.writeln(
      'Auto-Detected Big Jumps: ${m.bigJumpCount} '
      '(${m.rescuedBigJumpCount} forced drag, ${m.selfRecoveredBigJumpCount} self-recovered)',
    );
    if (session.audioHealth != null) {
      final ah = session.audioHealth!;
      final tuneSign = ah.estimatedTuningCents >= 0 ? '+' : '';
      buf.writeln(
        'Audio Health: ${ah.statusLabel} | avgRMS ${ah.avgActiveRms.toStringAsFixed(4)} | '
        'peakRMS ${ah.peakRms.toStringAsFixed(3)} | clipping ${ah.clippingFrames} frames | '
        'tuning $tuneSign${ah.estimatedTuningCents.toStringAsFixed(1)}c',
      );
    }

    if (session.contextTags.isNotEmpty) {
      buf.writeln('Environment Tags: ${session.contextTags.join(', ')}');
    }
    if (session.sessionNotes.trim().isNotEmpty) {
      buf.writeln('');
      buf.writeln('Session Notes:');
      buf.writeln(session.sessionNotes.trim());
    }

    buf.writeln('');
    buf.writeln('Manual Cursor Drags (Ground Truth Interventions: ${manualDrags.length}):');
    buf.writeln('---------------------------------------------------------');
    if (manualDrags.isEmpty) {
      buf.writeln('(None — completely hands-free cursor tracking!)');
    } else {
      for (final d in manualDrags) {
        final jumpStr = d.fromEventIndex != null && d.delta != null
            ? 'beat ${d.fromEventIndex} -> ${d.eventIndex} (${d.delta! >= 0 ? '+' : ''}${d.delta})'
            : 'beat ${d.eventIndex}';
        final locStr = d.fromPageIndex != null && d.fromSegmentIndex != null
            ? 'P${d.fromPageIndex! + 1} S${d.fromSegmentIndex! + 1} -> P${d.pageIndex + 1} S${d.segmentIndex + 1}'
            : 'P${d.pageIndex + 1} S${d.segmentIndex + 1}';
        final flags = <String>[
          if (d.wasTargetOffScreen == true) 'OFF-SCREEN',
          if (d.rescuedBigJump) 'AFTER-BIG-JUMP',
          if (d.dragDurationMs != null) 'drag ${d.dragDurationMs}ms',
        ];
        final flagStr = flags.isNotEmpty ? ' [${flags.join(', ')}]' : '';
        buf.writeln(
          '[${formatTimestamp(d.timeMs)}] [DRAG] ${MicFollowIssueTypes.labelFor(d.issueType)} | '
          '$jumpStr | $locStr$flagStr',
        );
        if (d.recentHeardNotes.isNotEmpty) {
          buf.writeln('    Recent heard: ${d.recentHeardNotes.join(' -> ')}');
        } else if (d.heardLabel.isNotEmpty) {
          buf.writeln('    Heard: ${d.heardLabel}');
        }
        if (d.note.trim().isNotEmpty) {
          buf.writeln('    Note: ${d.note.trim()}');
        }
      }
    }

    buf.writeln('');
    buf.writeln('Other Notes & Unrescued Auto-Detected Big Jumps (${otherMarkers.length}):');
    buf.writeln('-------------------------------------------------------------');
    if (otherMarkers.isEmpty) {
      buf.writeln('(None)');
    } else {
      for (final mk in otherMarkers) {
        final src = mk.autoDetected ? 'AUTO' : 'NOTE';
        final jumpStr = mk.fromEventIndex != null && mk.delta != null
            ? ' | beat ${mk.fromEventIndex} -> ${mk.eventIndex} (${mk.delta! >= 0 ? '+' : ''}${mk.delta})'
            : ' | beat ${mk.eventIndex}';
        final locStr = mk.fromPageIndex != null && mk.fromSegmentIndex != null
            ? ' | P${mk.fromPageIndex! + 1} S${mk.fromSegmentIndex! + 1} -> P${mk.pageIndex + 1} S${mk.segmentIndex + 1}'
            : ' | P${mk.pageIndex + 1} S${mk.segmentIndex + 1}';
        final heardStr = mk.heardLabel.isNotEmpty ? ' | heard: ${mk.heardLabel}' : '';
        buf.writeln(
          '[${formatTimestamp(mk.timeMs)}] [$src] ${MicFollowIssueTypes.labelFor(mk.issueType)}'
          '$jumpStr$locStr$heardStr',
        );
        if (mk.note.trim().isNotEmpty) {
          buf.writeln('    Note: ${mk.note.trim()}');
        }
      }
    }

    if (scrolls.isNotEmpty) {
      buf.writeln('');
      buf.writeln('Manual Viewport Scrolls (User Scrolled Score):');
      buf.writeln('----------------------------------------------');
      for (final r in scrolls) {
        buf.writeln(
          '[${formatTimestamp(r.timeMs)}] beat ${r.prevEventIndex} -> ${r.nextEventIndex} '
          '(${r.delta >= 0 ? '+' : ''}${r.delta})',
        );
      }
    }

    return buf.toString();
  }

  /// Create a self-contained `.zip` containing `summary.txt`, `session.json`, and `audio.wav`
  /// on a background isolate using streaming ZIP I/O so large WAV files never spike RAM or freeze UI.
  static Future<File> buildDiagnosticZip(
    MicFollowDiagnosticSession session, {
    required String outputZipPath,
  }) async {
    final summaryBytes = Uint8List.fromList(utf8.encode(buildHumanSummary(session)));
    final jsonBytes = Uint8List.fromList(
      utf8.encode(const JsonEncoder.withIndent('  ').convert(session.toJson())),
    );
    final audioPath = session.audioPath;

    await Isolate.run(() {
      final outFile = File(outputZipPath);
      outFile.parent.createSync(recursive: true);
      final encoder = ZipFileEncoder();
      encoder.create(outputZipPath);
      try {
        encoder.addArchiveFile(ArchiveFile.bytes('summary.txt', summaryBytes));
        encoder.addArchiveFile(ArchiveFile.bytes('session.json', jsonBytes));
        final wavFile = File(audioPath);
        if (wavFile.existsSync()) {
          encoder.addFileSync(wavFile, 'audio.wav', ZipFileEncoder.store);
        }
      } finally {
        encoder.closeSync();
      }
    });
    return File(outputZipPath);
  }

  /// Save [localZipPath] into `Downloads/CheatMusic Diagnostics/<fileName>` on Android.
  static Future<SavedDiagnosticFile?> saveToDownloads(
    String localZipPath,
    String fileName,
  ) async {
    if (kIsWeb || !Platform.isAndroid) {
      return SavedDiagnosticFile(uri: localZipPath, displayPath: localZipPath);
    }
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'saveDiagnosticFile',
        {'sourcePath': localZipPath, 'fileName': fileName},
      );
      if (res == null) return null;
      final uri = res['uri']?.toString() ?? '';
      final displayPath = res['displayPath']?.toString() ?? fileName;
      if (uri.isEmpty) return null;
      return SavedDiagnosticFile(uri: uri, displayPath: displayPath);
    } catch (_) {
      return null;
    }
  }

  /// Open Android's native Share Sheet for the saved diagnostic `.zip` (e.g. upload to Drive).
  static Future<bool> shareDiagnosticZip(String uri, String title) async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'shareDiagnosticFile',
        {'uri': uri, 'title': title},
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }
}
