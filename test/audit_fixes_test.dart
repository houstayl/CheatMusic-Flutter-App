import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:cheatmusic_reader/models/cmusic_models.dart';
import 'package:cheatmusic_reader/models/composer_pack.dart';
import 'package:cheatmusic_reader/models/practice_section.dart';
import 'package:cheatmusic_reader/models/reader_mode.dart';
import 'package:cheatmusic_reader/rendering/stave_focus_framing.dart';
import 'package:cheatmusic_reader/rendering/stave_strip_framing.dart';
import 'package:cheatmusic_reader/services/audio_sync_service.dart';
import 'package:cheatmusic_reader/services/external_link_service.dart';
import 'package:cheatmusic_reader/services/library_service.dart';
import 'package:cheatmusic_reader/services/metronome_service.dart';
import 'package:cheatmusic_reader/services/music_follow_service.dart';
import 'package:cheatmusic_reader/services/real_fft.dart';
import 'package:cheatmusic_reader/services/score_playback_service.dart';
import 'package:cheatmusic_reader/services/settings_service.dart';
import 'package:cheatmusic_reader/services/undo_manager.dart';
import 'package:cheatmusic_reader/theme/app_colors.dart';
import 'package:cheatmusic_reader/widgets/horizontal_sheet_page.dart';
import 'package:cheatmusic_reader/widgets/practice_section_sheet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

CmusicPage _makeSamplePage({int width = 1000, int height = 1400}) {
  return CmusicPage(
    index: 0,
    imageEntry: 'page_0.png',
    bwImageEntry: 'page_0_bw.png',
    width: width,
    height: height,
    staffLines: [
      for (final y in [180.0, 195.0, 210.0, 225.0, 240.0])
        CmusicStaffLine(
          topleft: CmusicPoint(40, y - 1),
          bottomright: CmusicPoint(960, y + 1),
          center: CmusicPoint(500, y),
        ),
    ],
    trebleClefs: [
      CmusicFeature(
        topleft: CmusicPoint(45, 175),
        bottomright: CmusicPoint(75, 245),
        center: CmusicPoint(60, 210),
        type: 'treble_clef',
      ),
    ],
    barlines: [
      CmusicFeature(
        topleft: CmusicPoint(38, 180),
        bottomright: CmusicPoint(42, 240),
        center: CmusicPoint(40, 210),
        type: 'barline',
      ),
      CmusicFeature(
        topleft: CmusicPoint(958, 180),
        bottomright: CmusicPoint(962, 240),
        center: CmusicPoint(960, 210),
        type: 'barline',
      ),
    ],
    notes: [
      CmusicNote(
        topleft: CmusicPoint(100, 200),
        bottomright: CmusicPoint(120, 220),
        center: CmusicPoint(110, 210),
        letter: 'c',
        noteType: 'quarter',
      ),
    ],
    accidentals: [],
    regions: [],
  );
}

CmusicDocument _makeSampleDoc({int width = 1000, int height = 1400}) {
  final page = _makeSamplePage(width: width, height: height);
  return CmusicDocument(
    fileName: 'sample',
    formatVersion: 1,
    numPages: 1,
    imageWidths: [width],
    imageHeights: [height],
    letterColorsBgr: const {},
    typeColorsBgr: const {},
    interpretTrebleAsAlto: false,
    interpretBassAsTenor: false,
    sourcePath: '/sample.cmusic',
    pages: [page],
  );
}

Future<ui.Image> _makeTinyImage(int w, int h) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = const Color(0xFFFFFFFF),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(w, h);
  picture.dispose();
  return image;
}

void main() {
  group('Audit Fix Regressions — Core Services & Security', () {
    test('CmusicUndoManager stays dirty after Save -> Undo -> divergent Edit', () {
      final undo = CmusicUndoManager();
      final doc = _makeSampleDoc();

      // Edit A
      undo.pushSnapshot(doc, 0, 'Set D');
      doc.pages[0].notes!.first.letter = 'd';
      expect(undo.isDirty, isTrue);

      // Save at Edit A
      undo.markSaved();
      expect(undo.isDirty, isFalse);

      // Undo back to initial state
      undo.undo(doc);
      expect(doc.pages[0].notes!.first.letter, 'c');
      expect(undo.isDirty, isTrue);

      // Divergent Edit B at the SAME undo depth as saved Edit A
      undo.pushSnapshot(doc, 0, 'Set E');
      doc.pages[0].notes!.first.letter = 'e';
      expect(undo.isDirty, isTrue);

      // Undo then Redo back to saved state only clears dirty when exact state returns
      undo.markSaved();
      expect(undo.isDirty, isFalse);
      undo.undo(doc);
      expect(undo.isDirty, isTrue);
      undo.redo(doc);
      expect(undo.isDirty, isFalse);
    });

    test('ExternalLinkService.validateWebUrl accepts safe URLs and rejects unsafe schemes/spaces', () {
      expect(ExternalLinkService.validateWebUrl(ExternalLinkService.websiteUrl), isNotNull);
      expect(ExternalLinkService.validateWebUrl(ExternalLinkService.patreonUrl), isNotNull);
      expect(ExternalLinkService.validateWebUrl('http://example.com/a?b=1&c=2'), isNotNull);

      expect(ExternalLinkService.validateWebUrl('javascript:alert(1)'), isNull);
      expect(ExternalLinkService.validateWebUrl('file:///etc/passwd'), isNull);
      expect(ExternalLinkService.validateWebUrl('https://example.com/foo bar'), isNull);
      expect(ExternalLinkService.validateWebUrl('https://example.com/\ncalc'), isNull);
      expect(ExternalLinkService.validateWebUrl(''), isNull);
      expect(ExternalLinkService.validateWebUrl('https://'), isNull);
    });

    test('ComposerPack validates productUrl and strips unsafe imageUrl', () {
      // Cached JSON with unsafe productUrl is rejected outright
      final rejected = ComposerPack.fromJson({
        'id': 'chopin',
        'name': 'Chopin Pack',
        'productUrl': 'javascript:alert(1)',
        'imageUrl': 'file:///tmp/x.png',
      });
      expect(rejected, isNull);

      // Cached JSON with safe productUrl strips unsafe imageUrl
      final sanitized = ComposerPack.fromJson({
        'id': 'chopin',
        'name': 'Chopin Pack',
        'productUrl': 'https://cheatmusic.org/products/chopin-collection',
        'imageUrl': 'file:///tmp/x.png',
      });
      expect(sanitized, isNotNull);
      expect(sanitized!.imageUrl, isNull);

      // Remote Shopify catalog payload falls back to safe store URL and strips unsafe imageUrl
      final catalogPack = ComposerPack.fromCatalogProduct({
        'handle': 'chopin-collection',
        'title': 'Chopin Collection',
        'url': 'javascript:alert(1)',
        'featuredImage': {'url': 'javascript:evil()'},
      });
      expect(catalogPack, isNotNull);
      expect(catalogPack!.productUrl, 'https://cheatmusic.org/products/chopin-collection');
      expect(catalogPack.imageUrl, isNull);
    });

    test('StripPosition == and hashCode obey contract across tiny float deltas', () {
      const a = StripPosition(segmentIndex: 1, fracX: 0.25001);
      const b = StripPosition(segmentIndex: 1, fracX: 0.25004);
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));

      const c = StripPosition(segmentIndex: 1, fracX: 0.2502);
      expect(a == c, isFalse);
    });

    test('LibraryColorTheme.toThemeData caches ThemeData instances', () {
      final t1 = LibraryColorTheme.midnightTeal.toThemeData();
      final t2 = LibraryColorTheme.midnightTeal.toThemeData();
      expect(identical(t1, t2), isTrue);
    });

    test('LibraryService.compareNatural orders embedded numbers naturally', () {
      final names = ['Page 10.cmusic', 'Page 2.cmusic', 'Page 1.cmusic', 'page 02.cmusic'];
      names.sort(LibraryService.compareNatural);
      expect(names.first, 'Page 1.cmusic');
      expect(names.last, 'Page 10.cmusic');
      expect(LibraryService.compareNatural('Etude 5', 'Etude 5'), 0);
      expect(LibraryService.compareNatural('etude 2', 'Etude 10'), lessThan(0));
    });

    test('LibraryService.extractZipBundle blocks Zip-Slip and dot-dot folderName', () async {
      final tmp = await Directory.systemTemp.createTemp('cm_zip_test_');
      try {
        final archive = Archive()
          ..addFile(ArchiveFile('../escape.cmusic', 4, utf8.encode('evil')))
          ..addFile(ArchiveFile('good/sonata.cmusic', 4, utf8.encode('good')));
        final zipPath = p.join(tmp.path, 'bundle.zip');
        await File(zipPath).writeAsBytes(ZipEncoder().encode(archive));

        final destParent = Directory(p.join(tmp.path, 'dest'));
        await destParent.create();

        final result = await LibraryService.extractZipBundle(
          zipPath: zipPath,
          destinationRoot: destParent.path,
          folderName: '..',
        );

        expect(p.isWithin(destParent.path, result.targetDirectory), isTrue);
        expect(result.cmusicCount, 1);
        expect(File(p.join(tmp.path, 'escape.cmusic')).existsSync(), isFalse);
        expect(File(p.join(destParent.path, 'escape.cmusic')).existsSync(), isFalse);
        expect(File(p.join(result.targetDirectory, 'good', 'sonata.cmusic')).existsSync(), isTrue);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('AppSettings.load survives single corrupt JSON entry and scopes notifiers', () async {
      SharedPreferences.setMockInitialValues({
        'score_last_positions_v1': jsonEncode({
          '/a.cmusic': 'corrupt_string',
          '/b.cmusic': {'pageIndex': 3, 'stripSegmentIndex': 5},
        }),
        'saved_practice_sections_v1': jsonEncode({
          '/b.cmusic': [
            'corrupt_item',
            {
              'id': 's1',
              'name': 'Valid Loop',
              'kind': 'custom',
              'start': {'segmentIndex': 0, 'fracX': 0.1},
              'end': {'segmentIndex': 0, 'fracX': 0.8},
            },
          ],
        }),
      });

      final settings = AppSettings();
      await settings.load();

      expect(settings.savedPracticeSectionsFor('/b.cmusic').length, 1);
      expect(settings.savedPracticeSectionsFor('/b.cmusic').first.name, 'Valid Loop');

      var themeChanges = 0;
      var libChanges = 0;
      settings.themeNotifier.addListener(() => themeChanges++);
      settings.libraryRevision.addListener(() => libChanges++);

      await settings.setColorsEnabled(false);
      expect(themeChanges, 0);
      expect(libChanges, 0);

      await settings.setLibraryColorTheme(LibraryColorTheme.ivoryPaper);
      expect(themeChanges, 1);
      expect(libChanges, 1); // libraryRevision bumps on theme change too

      await settings.toggleFavorite('/b.cmusic');
      expect(themeChanges, 1);
      expect(libChanges, 2);

      settings.dispose();
    });
  });

  group('Audit Fix Regressions — DSP, Alignment, and Score Follower', () {
    test('RealFft4096 resolves pure sinusoid bin accurately', () {
      const n = RealFft4096.size;
      const targetBin = 100;
      final pcm = Float64List(n);
      for (var i = 0; i < n; i++) {
        pcm[i] = math.sin(2.0 * math.pi * targetBin * i / n) * RealFft4096.hannWindow[i];
      }
      final fft = RealFft4096();
      final outRe = Float64List(RealFft4096.halfSize + 1);
      final outIm = Float64List(RealFft4096.halfSize + 1);
      fft.transform(pcm, outRe, outIm);

      var peakBin = 0;
      var peakVal = -1.0;
      for (var k = 4; k < RealFft4096.halfSize; k++) {
        final m = math.sqrt(outRe[k] * outRe[k] + outIm[k] * outIm[k]);
        if (m > peakVal) {
          peakVal = m;
          peakBin = k;
        }
      }
      expect(peakBin, targetBin);
      expect(peakVal, greaterThan(500.0));
      final offBin = math.sqrt(
        outRe[targetBin + 20] * outRe[targetBin + 20] +
            outIm[targetBin + 20] * outIm[targetBin + 20],
      );
      expect(offBin, lessThan(1.0));
    });

    test('AudioScoreAligner.buildSmoothKeyframes handles last anchor at exact durationMs', () {
      final result = AudioScoreAligner.buildSmoothKeyframes(
        rawAnchors: const [
          AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
          AudioSyncKeyframe(timeMs: 1000, eventIndex: 4),
          AudioSyncKeyframe(timeMs: 2000, eventIndex: 8),
        ],
        eventCount: 12,
        durationMs: 2000,
      );
      expect(result, isNotEmpty);
      expect(result.last.timeMs, 2000);
      expect(result.last.eventIndex, inInclusiveRange(0, 11));
    });

    test('SequenceScoreFollower off-screen cursor does not bypass margin check', () {
      final emptyChroma = Float64List(12);
      final timeline = List<ScoreBeatEvent>.generate(
        20,
        (i) => ScoreBeatEvent(
          index: i,
          pageIndex: 0,
          segmentIndex: 0,
          segmentFracX: i / 20.0,
          nativeX: i * 50.0,
          notes: const [],
          midiNotes: {60 + (i % 7)},
          pitchClasses: {(i % 7)},
          chromaTemplate: emptyChroma,
        ),
      );
      final follower = SequenceScoreFollower(timeline, initialIndex: 0);
      // Visible window [10..19], cursor is off-screen at 0.
      // Single unrelated note should NOT jump blindly to an arbitrary visible index.
      follower.processPlayedEvent(
        const DetectedPlayedEvent(
          midiNotes: {66},
          pitchClasses: {6},
          label: 'F♯4',
          timeMs: 100,
        ),
        limitRecoveryToVisible: true,
        visibleBounds: (10, 19),
        acousticMicInput: false,
      );
      expect(follower.currentIndex, 0);
    });

    test('SequenceScoreFollower MIDI input does not suppress bass octave notes', () {
      final emptyChroma = Float64List(12);
      final timeline = [
        ScoreBeatEvent(
          index: 0,
          pageIndex: 0,
          segmentIndex: 0,
          segmentFracX: 0.1,
          nativeX: 10,
          notes: const [],
          midiNotes: const {60},
          pitchClasses: const {0},
          chromaTemplate: emptyChroma,
        ),
        ScoreBeatEvent(
          index: 1,
          pageIndex: 0,
          segmentIndex: 0,
          segmentFracX: 0.5,
          nativeX: 50,
          notes: const [],
          midiNotes: const {48}, // exact octave below 60
          pitchClasses: const {0},
          chromaTemplate: emptyChroma,
        ),
      ];
      final follower = SequenceScoreFollower(timeline, initialIndex: 0);
      follower.processPlayedEvent(
        const DetectedPlayedEvent(
          midiNotes: {60},
          pitchClasses: {0},
          label: 'C4',
          timeMs: 100,
        ),
        acousticMicInput: false,
      );
      follower.processPlayedEvent(
        const DetectedPlayedEvent(
          midiNotes: {48},
          pitchClasses: {0},
          label: 'C3',
          timeMs: 180,
        ),
        acousticMicInput: false,
      );
      expect(follower.currentIndex, 1);
    });

    test('StaveStripFraming handles out-of-bounds feature coordinates without clamp RangeError', () {
      final doc = _makeSampleDoc(width: 200, height: 200);
      doc.pages[0].notes!.add(
        CmusicNote(
          topleft: CmusicPoint(-20, -10),
          bottomright: CmusicPoint(230, 240),
          center: CmusicPoint(100, 200),
          letter: 'g',
          noteType: 'quarter',
        ),
      );
      final segments = StaveStripFraming.extractAll(doc);
      expect(segments, isNotEmpty);
      expect(segments.first.leftX, greaterThanOrEqualTo(0));
      expect(segments.first.rightX, lessThanOrEqualTo(200));
    });

    test('PageHalfTurnState honors custom splitFraction threshold', () {
      const state = PageHalfTurnState.single(0);
      // With splitFraction = 0.65, threshold is max(0.58, 0.67) = 0.67.
      // At y=0.60 it should NOT trigger lower-half turn yet.
      final before = state.advance(
        eventPageIndex: 0,
        fracY: 0.60,
        totalPages: 3,
        splitFraction: 0.65,
      );
      expect(before.isSplit, isFalse);
      // At y=0.70 it SHOULD advance top half to page 1.
      final after = state.advance(
        eventPageIndex: 0,
        fracY: 0.70,
        totalPages: 3,
        splitFraction: 0.65,
      );
      expect(after.isSplit, isTrue);
      expect(after.topPageIndex, 1);
    });

    test('Audio/playback services dispose cleanly without throwing', () {
      final follow = MusicFollowService(onEventTracked: (_) {});
      final audio = AudioSyncService(onScrollFrame: (_, _) {});
      final metro = MetronomeService();
      final play = ScorePlaybackService(onPlaybackFrame: (_, _) {});

      expect(() {
        follow.dispose();
        audio.dispose();
        metro.dispose();
        play.dispose();
      }, returnsNormally);
    });
  });

  group('Audit Fix Regressions — Widgets', () {
    testWidgets('HorizontalSheetPage in Add mode delivers drag callbacks cleanly', (tester) async {
      final page = _makeSamplePage(width: 400, height: 600);
      final img = await _makeTinyImage(400, 600);
      addTearDown(img.dispose);

      Rect? drawnRect;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 400,
              height: 600,
              child: HorizontalSheetPage(
                pageIndex: 0,
                pageData: page,
                image: img,
                mode: ReaderMode.add,
                autoCenter: false,
                selectedFeature: null,
                onCenterTap: () {},
                onLeftEdgeTap: () {},
                onRightEdgeTap: () {},
                onEditTap: (_, _, _, _) {},
                onAddBoxDrawn: (_, rect, _) => drawnRect = rect,
              ),
            ),
          ),
        ),
      );

      await tester.drag(find.byType(HorizontalSheetPage), const Offset(80, 60));
      await tester.pumpAndSettle();

      expect(drawnRect, isNotNull);
      expect(drawnRect!.width, greaterThan(20));
      expect(drawnRect!.height, greaterThan(20));
    });

    testWidgets('PracticeSectionSheet updates active banner immediately on delete', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final settings = AppSettings();
      await settings.load();
      addTearDown(settings.dispose);

      const sec = PracticeSection(
        id: 'sec1',
        name: 'Bridge Loop',
        kind: PracticeSectionKind.custom,
        start: StripPosition(segmentIndex: 0, fracX: 0.1),
        end: StripPosition(segmentIndex: 0, fracX: 0.9),
      );
      await settings.savePracticeSection('/song.cmusic', sec);

      final doc = _makeSampleDoc();
      final segments = StaveStripFraming.extractAll(doc);
      PracticeSection? lastSelected = sec;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PracticeSectionSheet(
              settings: settings,
              filePath: '/song.cmusic',
              segments: segments,
              currentPage: 0,
              currentStripIndex: 0,
              activeSection: sec,
              loopCount: 0,
              onSelectSection: (s) => lastSelected = s,
              onStartCustomPick: () {},
            ),
          ),
        ),
      );

      expect(find.text('Active: Bridge Loop'), findsOneWidget);
      await tester.tap(find.byTooltip('Delete section'));
      await tester.pumpAndSettle();

      expect(lastSelected, isNull);
      expect(find.text('Active: Bridge Loop'), findsNothing);
    });
  });
}
