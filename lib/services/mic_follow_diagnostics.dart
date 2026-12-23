import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';

import '../rendering/stave_strip_framing.dart';

/// Supported quick issue labels for user-flagged and auto-detected Mic Follow errors.
class MicFollowIssueTypes {
  static const String jumpedAhead = 'jumped_ahead';
  static const String jumpedBack = 'jumped_back';
  static const String stuck = 'stuck';
  static const String wrongNote = 'wrong_note';
  static const String other = 'other';

  static const List<(String id, String label)> all = [
    (jumpedAhead, 'Jumped ahead'),
    (jumpedBack, 'Jumped back'),
    (stuck, 'Stuck / no move'),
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

/// One deterministic event logged during a live Mic Follow session.
class MicDiagnosticTraceEntry {
  final int timeMs;

  /// `'detected'` | `'manual_sync'` | `'loop_wrap'` | `'error_flag'`
  final String type;
  final List<int> newMidiNotes;
  final List<int> allMidiNotes;
  final String label;
  final double? rms;
  final double? maxMag;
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

  const MicDiagnosticTraceEntry({
    required this.timeMs,
    required this.type,
    this.newMidiNotes = const [],
    this.allMidiNotes = const [],
    this.label = '',
    this.rms,
    this.maxMag,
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
  });

  bool get isBigJump =>
      type == 'detected' &&
      nextEventIndex != null &&
      !didWrap &&
      (didRelocalize || delta.abs() >= 5 || delta <= -2);

  Map<String, dynamic> toJson() => {
        'timeMs': timeMs,
        'type': type,
        if (newMidiNotes.isNotEmpty) 'newMidiNotes': newMidiNotes,
        if (allMidiNotes.isNotEmpty) 'allMidiNotes': allMidiNotes,
        if (label.isNotEmpty) 'label': label,
        if (rms != null) 'rms': double.parse(rms!.toStringAsFixed(5)),
        if (maxMag != null) 'maxMag': double.parse(maxMag!.toStringAsFixed(3)),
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
      };
}

/// A timestamped error report marker (flagged live by the user or auto-detected on a big jump).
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
  final String issueType;
  final String note;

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
    this.issueType = MicFollowIssueTypes.jumpedAhead,
    this.note = '',
  });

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
    String? issueType,
    String? note,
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
      issueType: issueType ?? this.issueType,
      note: note ?? this.note,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'timeMs': timeMs,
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
    DateTime? recordedAtUtc,
  }) : recordedAtUtc = recordedAtUtc ?? DateTime.now().toUtc();

  Map<String, dynamic> toJson() => {
        'schemaVersion': 1,
        'recordedAtUtc': recordedAtUtc.toIso8601String(),
        'scoreFileName': scoreFileName,
        'readerMode': readerMode,
        'orientation': orientation,
        'settings': {
          'limitRecoveryToScreen': limitRecoveryToScreen,
        },
        'audio': {
          'file': 'audio.wav',
          'sampleRate': sampleRate,
          'hopSamples': hopSamples,
          'channels': 1,
          'bitsPerSample': 16,
          'durationMs': durationMs,
        },
        'tracking': {
          'initialEventIndex': initialEventIndex,
          'loopStartIndex': loopStartIndex,
          'loopEndIndex': loopEndIndex,
          'totalTimelineEvents': timeline.length,
          'traceEventCount': trace.length,
          'bigJumpCount': trace.where((e) => e.isBigJump).length,
          'manualRescueCount': trace.where((e) => e.type == 'manual_sync').length,
        },
        'sessionNotes': sessionNotes,
        'errorMarkers': markers.map((m) => m.toJson()).toList(growable: false),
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

  /// Merge user-flagged error markers with auto-detected big cursor jumps from [trace].
  ///
  /// Any user flag placed within ±2.5 seconds of an auto-detected big jump is enriched
  /// with the jump's `fromEventIndex` / `delta` rather than duplicated.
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

      // Check if user already flagged within ±2.5 s of this jump.
      int nearbyUserIdx = -1;
      for (var i = 0; i < merged.length; i++) {
        if (!merged[i].autoDetected && (merged[i].timeMs - entry.timeMs).abs() <= 2500) {
          nearbyUserIdx = i;
          break;
        }
      }

      if (nearbyUserIdx >= 0) {
        final existing = merged[nearbyUserIdx];
        if (existing.delta == null) {
          merged[nearbyUserIdx] = existing.copyWith(
            fromEventIndex: fromIdx,
            fromPageIndex: fromEv?.pageIndex,
            fromSegmentIndex: fromEv?.segmentIndex,
            delta: entry.delta,
            heardLabel: existing.heardLabel.isNotEmpty ? existing.heardLabel : entry.label,
            issueType: existing.issueType == MicFollowIssueTypes.other
                ? inferredType
                : existing.issueType,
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
    final detectedCount = session.trace.where((e) => e.type == 'detected').length;
    final bigJumps = session.trace.where((e) => e.isBigJump).toList();
    final rescues = session.trace.where((e) => e.type == 'manual_sync').toList();

    buf.writeln('CheatMusic Mic Follow Diagnostic Report');
    buf.writeln('=======================================');
    buf.writeln('Score: ${session.scoreFileName}');
    buf.writeln('Recorded (UTC): ${session.recordedAtUtc.toIso8601String()}');
    buf.writeln('Duration: ${formatTimestamp(session.durationMs)} (${session.durationMs} ms)');
    buf.writeln('Reader Mode: ${session.readerMode} (${session.orientation})');
    buf.writeln('Limit Stuck Recovery to Screen: ${session.limitRecoveryToScreen}');
    buf.writeln('Timeline Beats: ${session.timeline.length} (started at beat ${session.initialEventIndex})');
    buf.writeln(
      'Stats: $detectedCount detected events | ${bigJumps.length} auto-detected big jumps | '
      '${rescues.length} manual scroll rescues | ${session.markers.length} error markers',
    );
    if (session.sessionNotes.trim().isNotEmpty) {
      buf.writeln('');
      buf.writeln('Session Notes:');
      buf.writeln(session.sessionNotes.trim());
    }

    buf.writeln('');
    buf.writeln('Annotated Error Markers & Big Jumps:');
    buf.writeln('------------------------------------');
    if (session.markers.isEmpty) {
      buf.writeln('(None recorded)');
    } else {
      for (final m in session.markers) {
        final src = m.autoDetected ? 'AUTO' : 'USER';
        final jumpStr = m.fromEventIndex != null && m.delta != null
            ? ' | beat ${m.fromEventIndex} -> ${m.eventIndex} (${m.delta! >= 0 ? '+' : ''}${m.delta})'
            : ' | beat ${m.eventIndex}';
        final locStr = m.fromPageIndex != null && m.fromSegmentIndex != null
            ? ' | P${m.fromPageIndex! + 1} S${m.fromSegmentIndex! + 1} -> P${m.pageIndex + 1} S${m.segmentIndex + 1}'
            : ' | P${m.pageIndex + 1} S${m.segmentIndex + 1}';
        final heardStr = m.heardLabel.isNotEmpty ? ' | heard: ${m.heardLabel}' : '';
        buf.writeln(
          '[${formatTimestamp(m.timeMs)}] [$src] ${MicFollowIssueTypes.labelFor(m.issueType)}'
          '$jumpStr$locStr$heardStr',
        );
        if (m.note.trim().isNotEmpty) {
          buf.writeln('    Note: ${m.note.trim()}');
        }
      }
    }

    if (rescues.isNotEmpty) {
      buf.writeln('');
      buf.writeln('Manual Scroll Rescues (User Corrected Cursor):');
      buf.writeln('----------------------------------------------');
      for (final r in rescues) {
        buf.writeln(
          '[${formatTimestamp(r.timeMs)}] beat ${r.prevEventIndex} -> ${r.nextEventIndex} '
          '(${r.delta >= 0 ? '+' : ''}${r.delta})',
        );
      }
    }

    return buf.toString();
  }

  /// Create a self-contained `.zip` containing `summary.txt`, `session.json`, and `audio.wav`.
  static Future<File> buildDiagnosticZip(
    MicFollowDiagnosticSession session, {
    required String outputZipPath,
  }) async {
    final archive = Archive();

    final summaryBytes = utf8.encode(buildHumanSummary(session));
    archive.addFile(ArchiveFile('summary.txt', summaryBytes.length, summaryBytes));

    final jsonBytes = utf8.encode(const JsonEncoder.withIndent('  ').convert(session.toJson()));
    archive.addFile(ArchiveFile('session.json', jsonBytes.length, jsonBytes));

    final wavFile = File(session.audioPath);
    if (await wavFile.exists()) {
      final wavBytes = await wavFile.readAsBytes();
      archive.addFile(ArchiveFile.noCompress('audio.wav', wavBytes.length, wavBytes));
    }

    final zipBytes = ZipEncoder().encode(archive);
    final outFile = File(outputZipPath);
    await outFile.parent.create(recursive: true);
    await outFile.writeAsBytes(zipBytes, flush: true);
    return outFile;
  }

  /// Save [localZipPath] into `Downloads/CheatMusic Diagnostics/<fileName>` on Android.
  static Future<SavedDiagnosticFile?> saveToDownloads(
    String localZipPath,
    String fileName,
  ) async {
    if (!Platform.isAndroid) {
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
    if (!Platform.isAndroid) return false;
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
