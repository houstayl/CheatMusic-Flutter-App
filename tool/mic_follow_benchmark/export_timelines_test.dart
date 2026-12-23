import 'dart:convert';
import 'dart:io';

import 'package:cheatmusic_reader/rendering/stave_strip_framing.dart';
import 'package:cheatmusic_reader/services/cmusic_archive_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Exports exact production `ScoreBeatEvent` timelines and measure boundaries
/// from a folder of `.cmusic` files so `generate_scenarios.py` can synthesize
/// realistic MIDI/WAV sight-reading benchmarks with exact ground-truth indices.
///
/// Usage:
///   CMUSIC_DIR=/path/to/cmusic OUT_DIR=/path/to/timelines \
///     flutter test tool/mic_follow_benchmark/export_timelines_test.dart
void main() {
  test('Export .cmusic timelines for Mic Follow benchmark', () async {
    final cmusicDirPath = Platform.environment['CMUSIC_DIR'];
    final outDirPath = Platform.environment['OUT_DIR'];
    if (cmusicDirPath == null || cmusicDirPath.isEmpty || outDirPath == null || outDirPath.isEmpty) {
      fail('Set CMUSIC_DIR and OUT_DIR environment variables before running export_timelines_test.dart');
    }

    final cmusicDir = Directory(cmusicDirPath);
    if (!cmusicDir.existsSync()) {
      fail('CMUSIC_DIR does not exist: $cmusicDirPath');
    }
    final outDir = Directory(outDirPath)..createSync(recursive: true);

    final files = cmusicDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.cmusic'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    if (files.isEmpty) {
      fail('No .cmusic files found in $cmusicDirPath');
    }

    for (final file in files) {
      final fileName = file.uri.pathSegments.last;
      final stem = fileName.substring(0, fileName.length - '.cmusic'.length);
      final session = await CmusicArchiveSession.open(file.path);
      final doc = session.document;
      final segments = StaveStripFraming.extractAll(doc);
      final timeline = StaveStripFraming.buildScoreTimeline(doc, segments);
      final measures = StaveStripFraming.buildScoreMeasures(doc, segments, timeline);

      // Map each event index to its measure index and normalized X within that measure
      final eventToMeasure = <int, ScoreMeasure>{};
      for (final m in measures) {
        for (var idx = m.firstEventIndex; idx <= m.lastEventIndex; idx++) {
          eventToMeasure[idx] = m;
        }
      }

      final payload = <String, dynamic>{
        'pieceId': stem,
        'sourceFile': fileName,
        'pageCount': doc.pages.length,
        'segmentCount': segments.length,
        'measureCount': measures.length,
        'eventCount': timeline.length,
        'measures': [
          for (final m in measures)
            {
              'index': m.index,
              'segmentIndex': m.segmentIndex,
              'pageIndex': m.pageIndex,
              'startFracX': m.startFracX,
              'endFracX': m.endFracX,
              'firstEventIndex': m.firstEventIndex,
              'lastEventIndex': m.lastEventIndex,
              'noteCount': m.noteCount,
            },
        ],
        'events': [
          for (final ev in timeline)
            () {
              final m = eventToMeasure[ev.index];
              final midiSorted = ev.midiNotes.toList()..sort();
              final pcSorted = ev.pitchClasses.toList()..sort();
              double fracInMeasure = 0.0;
              if (m != null && m.endFracX > m.startFracX) {
                fracInMeasure =
                    ((ev.segmentFracX - m.startFracX) / (m.endFracX - m.startFracX))
                        .clamp(0.0, 1.0);
              }
              return {
                'index': ev.index,
                'segmentIndex': ev.segmentIndex,
                'pageIndex': ev.pageIndex,
                'segmentFracX': ev.segmentFracX,
                'nativeX': ev.nativeX,
                'measureIndex': m?.index ?? -1,
                'fracInMeasure': fracInMeasure,
                'midiNotes': midiSorted,
                'pitchClasses': pcSorted,
              };
            }(),
        ],
      };

      final outFile = File('${outDir.path}/$stem.timeline.json');
      await outFile.writeAsString(jsonEncode(payload));
      // ignore: avoid_print
      print(
        'Exported $stem: ${timeline.length} events, ${measures.length} measures, '
        '${doc.pages.length} pages -> ${outFile.path}',
      );
    }
  });
}
