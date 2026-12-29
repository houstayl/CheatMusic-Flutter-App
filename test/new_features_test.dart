import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cheatmusic_reader/models/cmusic_models.dart';
import 'package:cheatmusic_reader/models/color_schemes.dart';
import 'package:cheatmusic_reader/models/fingering_annotation.dart';
import 'package:cheatmusic_reader/models/hand_isolation.dart';
import 'package:cheatmusic_reader/models/score_last_position.dart';
import 'package:cheatmusic_reader/rendering/fingering_note_snapper.dart';
import 'package:cheatmusic_reader/rendering/stave_strip_framing.dart';
import 'package:cheatmusic_reader/screens/cmusic_reader_screen.dart';
import 'package:cheatmusic_reader/screens/library_screen.dart';
import 'package:cheatmusic_reader/services/audio_sync_service.dart';
import 'package:cheatmusic_reader/services/fingering_store_service.dart';
import 'package:cheatmusic_reader/services/metronome_service.dart';
import 'package:cheatmusic_reader/services/score_playback_service.dart';
import 'package:cheatmusic_reader/services/settings_service.dart';
import 'package:cheatmusic_reader/theme/app_colors.dart';
import 'package:cheatmusic_reader/widgets/display_settings_sheet.dart';
import 'package:cheatmusic_reader/widgets/fingering_radial_picker.dart';
import 'package:cheatmusic_reader/widgets/fingering_toolbar.dart';
import 'package:cheatmusic_reader/widgets/metronome_widgets.dart';
import 'package:cheatmusic_reader/widgets/mini_piano_strip.dart';
import 'package:cheatmusic_reader/widgets/reader_hud_bars.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('Hand isolation filters grand-staff timeline to Both, Right Hand, or Left Hand', () {
    CmusicStaffLine staffLine(double y) => CmusicStaffLine(
          topleft: CmusicPoint(150, y - 1),
          bottomright: CmusicPoint(1450, y + 1),
          center: CmusicPoint(800, y),
        );
    CmusicFeature clef(double x, double y, String type) => CmusicFeature(
          topleft: CmusicPoint(x - 15, y - 30),
          bottomright: CmusicPoint(x + 15, y + 30),
          center: CmusicPoint(x, y),
          type: type,
        );
    CmusicFeature bar(double x, double top, double bottom) => CmusicFeature(
          topleft: CmusicPoint(x, top),
          bottomright: CmusicPoint(x + 4, bottom),
          center: CmusicPoint(x + 2, (top + bottom) / 2),
          type: 'barline',
        );
    CmusicNote note(double x, double y, String letter, {String acc = ''}) => CmusicNote(
          topleft: CmusicPoint(x - 8, y - 6),
          bottomright: CmusicPoint(x + 8, y + 6),
          center: CmusicPoint(x, y),
          letter: letter,
          accidental: acc,
        );

    final doc = CmusicDocument(
      formatVersion: 1,
      fileName: 'GrandStaffHandTest',
      numPages: 1,
      imageWidths: [1600],
      imageHeights: [1200],
      letterColorsBgr: {},
      typeColorsBgr: {},
      interpretTrebleAsAlto: false,
      interpretBassAsTenor: false,
      sourcePath: '',
      pages: [
        CmusicPage(
          index: 0,
          imageEntry: 'images/page_0.png',
          bwImageEntry: 'bw/page_0.png',
          width: 1600,
          height: 1200,
          barlines: [bar(180, 200, 560), bar(1420, 200, 560)],
          staffLines: [
            // Upper treble staff: y = 200..280 (lineSpace=20, middle=240 -> B4)
            for (final y in [200.0, 220.0, 240.0, 260.0, 280.0]) staffLine(y),
            // Lower bass staff: y = 440..520 (lineSpace=20, middle=480 -> D3)
            for (final y in [440.0, 460.0, 480.0, 500.0, 520.0]) staffLine(y),
          ],
          trebleClefs: [clef(210, 240, 'treble_clef')],
          bassClefs: [clef(210, 480, 'bass_clef')],
          notes: [
            // Beat 1: RH E5 (y=210, MIDI 76) + LH C3 (y=490, MIDI 48)
            note(400, 210, 'e'),
            note(402, 490, 'c'),
            // Beat 2: RH G4 only (y=260, MIDI 67)
            note(700, 260, 'g'),
            // Beat 3: LH G2 only (y=520, MIDI 43)
            note(1000, 520, 'g'),
          ],
        ),
      ],
    );

    final segments = StaveStripFraming.extractAll(doc);
    expect(segments.length, 1);
    expect(segments.first.grandStaffSplitY, isNotNull);
    expect(segments.first.grandStaffSplitY!, closeTo(360.0, 1.0));

    final both = StaveStripFraming.buildScoreTimeline(
      doc,
      segments,
      handFilter: HandIsolationMode.both,
    );
    expect(both.length, 3);
    expect(both[0].rightHandMidiNotes, {76});
    expect(both[0].leftHandMidiNotes, {48});

    final rhOnly = StaveStripFraming.buildScoreTimeline(
      doc,
      segments,
      handFilter: HandIsolationMode.rightHand,
    );
    expect(rhOnly.length, 2);
    expect(rhOnly[0].midiNotes, {76});
    expect(rhOnly[1].midiNotes, {67});

    final lhOnly = StaveStripFraming.buildScoreTimeline(
      doc,
      segments,
      handFilter: HandIsolationMode.leftHand,
    );
    expect(lhOnly.length, 2);
    expect(lhOnly[0].midiNotes, {48});
    expect(lhOnly[1].midiNotes, {43});
  });

  test('FingeringStoreService stores annotations externally and never modifies .cmusic archive', () async {
    final tempDir = await Directory.systemTemp.createTemp('fingering_ext_test_');
    try {
      final cmusicPath = '${tempDir.path}/piece.cmusic';
      final archive = Archive()
        ..addFile(
          ArchiveFile.bytes(
            'annotations.json',
            utf8.encode(jsonEncode({'format_version': 1, 'file_name': 'Piece', 'pages': []})),
          ),
        );
      final originalBytes = ZipEncoder().encode(archive);
      await File(cmusicPath).writeAsBytes(originalBytes);
      final originalHash = sha256.convert(await File(cmusicPath).readAsBytes()).toString();

      final store = FingeringStoreService(baseDirOverride: Directory('${tempDir.path}/app_support'));
      expect(await store.load(cmusicPath), isEmpty);

      final items = [
        const FingeringAnnotation(
          id: 'f1',
          pageIndex: 0,
          normX: 0.25,
          normY: 0.40,
          label: '3',
        ),
        const FingeringAnnotation(
          id: 'f2',
          pageIndex: 1,
          normX: 0.60,
          normY: 0.72,
          label: '5',
        ),
      ];
      await store.save(cmusicPath, items);

      // External file exists and loads cleanly
      final loaded = await store.load(cmusicPath);
      expect(loaded.length, 2);
      expect(loaded[0].label, '3');
      expect(loaded[1].pageIndex, 1);
      expect(loaded[1].label, '5');

      // Legacy JSON with `hand` field still parses cleanly without error
      final legacy = FingeringAnnotation.fromJson({
        'id': 'legacy_1',
        'pageIndex': 0,
        'normX': 0.5,
        'normY': 0.5,
        'label': '2',
        'hand': 'right',
      });
      expect(legacy.label, '2');
      expect(legacy.normX, 0.5);

      // Verify .cmusic archive is byte-for-byte untouched
      final afterHash = sha256.convert(await File(cmusicPath).readAsBytes()).toString();
      expect(afterHash, originalHash);

      // Clearing removes external JSON cleanly
      await store.save(cmusicPath, const []);
      expect(await store.load(cmusicPath), isEmpty);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('MetronomeService tap tempo computes accurate BPM and clamps range', () async {
    final metro = MetronomeService(bpm: 90, beatsPerMeasure: 4);
    addTearDown(metro.dispose);

    // 500 ms interval -> 120 BPM
    expect(await metro.recordTapTempo(nowMsOverride: 1000), isNull);
    expect(await metro.recordTapTempo(nowMsOverride: 1500), 120);
    expect(await metro.recordTapTempo(nowMsOverride: 2000), 120);
    expect(metro.bpm, 120);

    await metro.setBpm(999);
    expect(metro.bpm, MetronomeService.maxBpm);
    await metro.setBpm(5);
    expect(metro.bpm, MetronomeService.minBpm);
  });

  test('AppSettings persists last score position, hand isolation, piano, and metronome settings', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();

    await settings.setHandIsolationMode(HandIsolationMode.leftHand);
    await settings.setShowMiniPiano(true);
    await settings.setFingeringSize(FingeringSize.large);
    await settings.setFingeringNoteSnap(false);
    await settings.setMetronomeBpm(132);
    await settings.setMetronomeBeatsPerMeasure(3);
    await settings.saveLastPosition(
      '/scores/sonata.cmusic',
      const ScoreLastPosition(
        pageIndex: 4,
        staveIndex: 11,
        stripSegmentIndex: 11,
        stripFracX: 0.42,
        verticalNativeY: 980.0,
      ),
    );

    final reloaded = AppSettings();
    await reloaded.load();
    expect(reloaded.handIsolationMode, HandIsolationMode.leftHand);
    expect(reloaded.showMiniPiano, isTrue);
    expect(reloaded.fingeringSize, FingeringSize.large);
    expect(reloaded.fingeringNoteSnap, isFalse);
    expect(reloaded.metronomeBpm, 132);
    expect(reloaded.metronomeBeatsPerMeasure, 3);
    final pos = reloaded.lastPositionFor('/scores/sonata.cmusic');
    expect(pos, isNotNull);
    expect(pos!.pageIndex, 4);
    expect(pos.staveIndex, 11);
    expect(pos.stripSegmentIndex, 11);
    expect(pos.stripFracX, closeTo(0.42, 1e-6));
    expect(pos.verticalNativeY, closeTo(980.0, 1e-6));
  });

  testWidgets('MiniPianoStrip, MetronomeControlSheet, and FingeringToolbar render without overflow on 320px screens',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();
    final metro = MetronomeService(bpm: 108, beatsPerMeasure: 4);
    addTearDown(metro.dispose);

    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final sampleEvent = ScoreBeatEvent(
      index: 0,
      segmentIndex: 0,
      pageIndex: 0,
      segmentFracX: 0.2,
      nativeX: 200,
      midiNotes: const {60, 64, 67},
      pitchClasses: const {0, 4, 7},
      chromaTemplate: Float64List(12),
      rightHandMidiNotes: const {64, 67},
      leftHandMidiNotes: const {60},
    );

    HandIsolationMode currentHand = HandIsolationMode.both;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: Column(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              MiniPianoStrip(
                colorScheme: settings.activeScheme,
                timeline: [sampleEvent],
                activeEvent: sampleEvent,
                playedMidiNotes: const {60},
                preferFlats: true,
                showNoteStrips: true,
                isScorePlaying: true,
                playbackBpm: 112,
                handMode: currentHand,
                onCycleHandMode: (m) => currentHand = m,
                onToggleNoteStrips: (_) {},
                onToggleSharpFlat: () {},
                onToggleScorePlayback: () {},
                onChangePlaybackBpm: (_) {},
                onKeyTap: (_) {},
                onClose: () {},
              ),
              FingeringToolbar(
                activeFinger: '3',
                eraserMode: false,
                fingeringSize: FingeringSize.medium,
                noteSnapEnabled: true,
                showFingerings: true,
                canUndo: true,
                pageFingeringCount: 2,
                onSelectFinger: (_) {},
                onSetEraserMode: (_) {},
                onCycleFingeringSize: () {},
                onToggleNoteSnap: (_) {},
                onToggleShowFingerings: (_) {},
                onUndo: () {},
                onClearPage: () {},
                onDone: () {},
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Both'), findsOneWidget);
    expect(find.textContaining('Tap to place 3'), findsOneWidget);
    expect(find.text('Snap'), findsOneWidget);
    expect(find.text('Size: M'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: MetronomeControlSheet(metronome: metro, settings: settings),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('108 BPM'), findsOneWidget);
    expect(find.text('Tap Tempo'), findsOneWidget);
  });

  testWidgets('CmusicReaderScreen reopens at saved last page position', (tester) async {
    late AppSettings settings;
    late Directory tempDir;
    late String cmusicPath;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('reopen_pos_test_');
      cmusicPath = '${tempDir.path}/MultiPage.cmusic';
      final archive = Archive();
      final annJson = jsonEncode({
        'format_version': 1,
        'file_name': 'MultiPage',
        'num_pages': 4,
        'image_widths': [1000, 1000, 1000, 1000],
        'image_heights': [1400, 1400, 1400, 1400],
        'letter_colors': {},
        'type_colors': {},
        'pages': [
          {'index': 0, 'image': 'images/page_0.png', 'bw_image': 'bw/page_0.png'},
          {'index': 1, 'image': 'images/page_1.png', 'bw_image': 'bw/page_1.png'},
          {'index': 2, 'image': 'images/page_2.png', 'bw_image': 'bw/page_2.png'},
          {'index': 3, 'image': 'images/page_3.png', 'bw_image': 'bw/page_3.png'},
        ],
      });
      archive.addFile(ArchiveFile.bytes('annotations.json', utf8.encode(annJson)));
      await File(cmusicPath).writeAsBytes(ZipEncoder().encode(archive));

      SharedPreferences.setMockInitialValues({});
      settings = AppSettings();
      await settings.load();
      await settings.saveLastPosition(
        cmusicPath,
        const ScoreLastPosition(pageIndex: 2, verticalNativeY: 300.0),
      );
    });

    try {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: CmusicReaderScreen(filePath: cmusicPath, settings: settings),
        ),
      );
      for (var i = 0; i < 40; i++) {
        if (find.text('Page 3 of 4').evaluate().isNotEmpty) break;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      expect(find.text('Page 3 of 4'), findsOneWidget);
      // Redundant Piano, Metronome, and Fingerings chips are removed from bottom bar
      expect(find.text('Piano'), findsNothing);
      expect(find.text('Metronome'), findsNothing);
      expect(find.text('Fingerings'), findsNothing);
    } finally {
      await tester.runAsync(() => tempDir.delete(recursive: true));
    }
  });

  test('Black keys color by piece sharps vs flats and piecePrefersFlats detects accidentals', () {
    CmusicNote makeNote(String letter, String acc) => CmusicNote(
          topleft: CmusicPoint(10, 10),
          bottomright: CmusicPoint(24, 24),
          center: CmusicPoint(17, 17),
          letter: letter,
          accidental: acc,
        );

    final flatDoc = CmusicDocument(
      formatVersion: 1,
      fileName: 'Nocturne in E-flat',
      numPages: 1,
      imageWidths: const [1000],
      imageHeights: const [1400],
      letterColorsBgr: const {},
      typeColorsBgr: const {},
      interpretTrebleAsAlto: false,
      interpretBassAsTenor: false,
      sourcePath: '',
      pages: [
        CmusicPage(
          index: 0,
          imageEntry: null,
          bwImageEntry: null,
          width: 1000,
          height: 1400,
          notes: [
            makeNote('b', 'flat'),
            makeNote('e', 'flat'),
            makeNote('a', 'flat'),
          ],
        ),
      ],
    );
    final sharpDoc = CmusicDocument(
      formatVersion: 1,
      fileName: 'Prelude in G major',
      numPages: 1,
      imageWidths: const [1000],
      imageHeights: const [1400],
      letterColorsBgr: const {},
      typeColorsBgr: const {},
      interpretTrebleAsAlto: false,
      interpretBassAsTenor: false,
      sourcePath: '',
      pages: [
        CmusicPage(
          index: 0,
          imageEntry: null,
          bwImageEntry: null,
          width: 1000,
          height: 1400,
          notes: [
            makeNote('f', 'sharp'),
            makeNote('c', 'sharp'),
          ],
        ),
      ],
    );

    expect(StaveStripFraming.piecePrefersFlats(flatDoc), isTrue);
    expect(StaveStripFraming.piecePrefersFlats(sharpDoc), isFalse);

    final scheme = kBuiltInColorSchemes.first;
    // MIDI 61 = C#4 (sharp -> C color) vs Db4 (flat -> D color)
    expect(
      MiniPianoStrip.colorForMidi(61, scheme, preferFlats: false),
      scheme.colorForLetter('c'),
    );
    expect(
      MiniPianoStrip.colorForMidi(61, scheme, preferFlats: true),
      scheme.colorForLetter('d'),
    );
    // MIDI 70 = A#4 (sharp -> A color) vs Bb4 (flat -> B color)
    expect(
      MiniPianoStrip.colorForMidi(70, scheme, preferFlats: false),
      scheme.colorForLetter('a'),
    );
    expect(
      MiniPianoStrip.colorForMidi(70, scheme, preferFlats: true),
      scheme.colorForLetter('b'),
    );
  });

  test('ScorePlaybackService builds beat schedule, plays without MP3, and loops sections', () async {
    final timeline = [
      for (var i = 0; i < 4; i++)
        ScoreBeatEvent(
          index: i,
          segmentIndex: 0,
          pageIndex: 0,
          segmentFracX: 0.1 + i * 0.2,
          nativeX: 200.0 + i * 120.0,
          midiNotes: {60 + i * 2},
          pitchClasses: {(i * 2) % 12},
          chromaTemplate: Float64List(12),
        ),
    ];

    final (starts, durs) = ScorePlaybackService.buildBeatSchedule(timeline);
    expect(starts.length, 4);
    expect(durs.length, 4);
    expect(starts[0], 0.0);
    expect(starts[1], greaterThan(starts[0]));

    var frameCount = 0;
    var wrappedCount = 0;
    final playback = ScorePlaybackService(
      bpm: 240,
      onPlaybackFrame: (_, _) => frameCount++,
      onLoopWrapped: () => wrappedCount++,
    );
    addTearDown(playback.dispose);

    await playback.play(
      timeline: timeline,
      startIndex: 0,
      loopStartIndex: 0,
      loopEndIndex: 1,
    );
    expect(playback.isPlaying, isTrue);
    expect(frameCount, greaterThan(0));

    await Future<void>.delayed(const Duration(milliseconds: 650));
    expect(wrappedCount, greaterThanOrEqualTo(1));

    await playback.pause();
    expect(playback.isPaused, isTrue);
    await playback.stop();
    expect(playback.isActive, isFalse);
  });

  testWidgets('Library 3-dots menu removes redundant layout option and offers File Menu Color Schemes',
      (tester) async {
    late Directory tempDir;
    late AppSettings settings;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('lib_theme_test_');
      await File('${tempDir.path}/Piece.pdf').writeAsBytes([1, 2, 3]);
      SharedPreferences.setMockInitialValues({
        'root_directories': [tempDir.path],
      });
      settings = AppSettings();
      await settings.load();
    });

    try {
      await tester.pumpWidget(
        ListenableBuilder(
          listenable: settings,
          builder: (context, _) {
            final theme = settings.libraryColorTheme.toThemeData();
            return MaterialApp(
              theme: theme,
              darkTheme: theme,
              home: LibraryScreen(settings: settings),
            );
          },
        ),
      );
      for (var i = 0; i < 40; i++) {
        if (find.text('Piece').evaluate().isNotEmpty) break;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      expect(find.text('Piece'), findsOneWidget);

      await tester.tap(find.byTooltip('More Options'));
      await tester.pumpAndSettle();

      // Redundant File Menu Layout is removed from 3-dots menu
      expect(find.textContaining('File Menu Layout'), findsNothing);
      // Color Scheme option is present
      expect(find.textContaining('Color Scheme'), findsOneWidget);

      await tester.tap(find.textContaining('Color Scheme'));
      await tester.pumpAndSettle();
      expect(find.text('File Menu Color Scheme'), findsOneWidget);
      expect(find.text('Concert Gold'), findsOneWidget);
      expect(find.text('Ivory Paper'), findsOneWidget);
      // Color descriptions are removed from the File Menu color scheme picker
      expect(find.text(LibraryColorTheme.midnightTeal.description), findsNothing);
      expect(find.text(LibraryColorTheme.concertGold.description), findsNothing);
      expect(find.text(LibraryColorTheme.ivoryPaper.description), findsNothing);

      await tester.tap(find.text('Concert Gold'));
      await tester.pumpAndSettle();
      expect(settings.libraryColorTheme, LibraryColorTheme.concertGold);

      final reloaded = AppSettings();
      await tester.runAsync(() => reloaded.load());
      expect(reloaded.libraryColorTheme, LibraryColorTheme.concertGold);
    } finally {
      await tester.runAsync(() => tempDir.delete(recursive: true));
    }
  });

  testWidgets('CmusicReaderScreen keeps the same page when switching Horizontal, Vertical, View, Edit, and Add',
      (tester) async {
    late Directory tempDir;
    late String cmusicPath;
    late AppSettings settings;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('mode_sync_test_');
      cmusicPath = '${tempDir.path}/SyncPiece.cmusic';
      final archive = Archive();
      Map<String, dynamic> pageJson(int idx) => {
            'index': idx,
            'image': 'images/page_$idx.png',
            'bw_image': 'bw/page_$idx.png',
            'barlines': [
              {'topleft': [150, 200], 'bottomright': [154, 420], 'center': [152, 310], 'type': 'barline'},
              {'topleft': [850, 200], 'bottomright': [854, 420], 'center': [852, 310], 'type': 'barline'},
            ],
            'notes': [
              {'topleft': [300, 290], 'bottomright': [316, 306], 'center': [308, 298], 'letter': 'c', 'accidental': ''},
            ],
          };
      final annJson = jsonEncode({
        'format_version': 1,
        'file_name': 'SyncPiece',
        'num_pages': 4,
        'image_widths': [1000, 1000, 1000, 1000],
        'image_heights': [1400, 1400, 1400, 1400],
        'letter_colors': {},
        'type_colors': {},
        'pages': [pageJson(0), pageJson(1), pageJson(2), pageJson(3)],
      });
      archive.addFile(ArchiveFile.bytes('annotations.json', utf8.encode(annJson)));
      await File(cmusicPath).writeAsBytes(ZipEncoder().encode(archive));

      SharedPreferences.setMockInitialValues({});
      settings = AppSettings();
      await settings.load();
      await settings.setHorizontalStaveStrip(true);
      await settings.saveLastPosition(
        cmusicPath,
        const ScoreLastPosition(pageIndex: 2, stripSegmentIndex: 2, stripFracX: 0.25),
      );
    });

    try {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: CmusicReaderScreen(filePath: cmusicPath, settings: settings),
        ),
      );
      for (var i = 0; i < 40; i++) {
        if (find.text('Stave 3/4 • P3').evaluate().isNotEmpty) break;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      expect(find.text('Stave 3/4 • P3'), findsOneWidget);

      // Horizontal View (P3) -> Edit mode -> stays on Page 3!
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      expect(find.text('Page 3 of 4'), findsOneWidget);

      // Edit -> Add mode -> stays on Page 3!
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      expect(find.text('Page 3 of 4'), findsOneWidget);

      // Add -> View (Horizontal Scroll) -> returns to Stave 3 / P3!
      await tester.tap(find.text('View'));
      await tester.pumpAndSettle();
      expect(find.text('Stave 3/4 • P3'), findsOneWidget);

      // Horizontal Scroll -> Vertical Scroll -> stays on Page 3!
      await tester.runAsync(() => settings.setHorizontalStaveStrip(false));
      await tester.pumpAndSettle();
      expect(find.text('Page 3 of 4'), findsOneWidget);

      // Vertical Scroll -> Horizontal Scroll -> returns to Stave 3 / P3!
      await tester.runAsync(() => settings.setHorizontalStaveStrip(true));
      await tester.pumpAndSettle();
      expect(find.text('Stave 3/4 • P3'), findsOneWidget);
    } finally {
      await tester.runAsync(() => tempDir.delete(recursive: true));
    }
  });

  test('AudioSyncService builds real-time event schedule for MP3 Synthesia strips', () {
    final keyframes = const [
      AudioSyncKeyframe(timeMs: 0, eventIndex: 0),
      AudioSyncKeyframe(timeMs: 1000, eventIndex: 2),
      AudioSyncKeyframe(timeMs: 3000, eventIndex: 4),
    ];
    final (starts, durs) = AudioSyncService.buildEventTimeSchedule(keyframes, 5, 4000);
    expect(starts.length, 5);
    expect(durs.length, 5);
    expect(starts[0], closeTo(0.0, 1e-6));
    expect(starts[2], closeTo(1.0, 1e-6));
    expect(starts[4], closeTo(3.0, 1e-6));
    expect(durs[0], closeTo(0.5, 1e-6));
    expect(durs[2], closeTo(1.0, 1e-6));
    expect(durs[4], closeTo(1.0, 1e-6));
  });

  testWidgets('MiniPianoStrip full-screen Synthesia mode with MP3 scrubber renders cleanly without overflow',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();

    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final timeline = [
      ScoreBeatEvent(
        index: 0,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: 0.1,
        nativeX: 200,
        midiNotes: const {60, 64, 67},
        pitchClasses: const {0, 4, 7},
        chromaTemplate: Float64List(12),
      ),
      ScoreBeatEvent(
        index: 1,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: 0.4,
        nativeX: 400,
        midiNotes: const {62, 65, 69},
        pitchClasses: const {2, 5, 9},
        chromaTemplate: Float64List(12),
      ),
    ];

    var fullScreen = true;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: Column(
            children: [
              Expanded(
                child: MiniPianoStrip(
                  colorScheme: settings.activeScheme,
                  timeline: timeline,
                  activeEvent: timeline.first,
                  fractionalEventIndex: 0.25,
                  eventStartBeats: const [0.0, 1.0],
                  eventDurationBeats: const [1.0, 1.0],
                  currentBeatPos: 0.25,
                  lookAheadUnits: 6.0,
                  showNoteStrips: true,
                  isFullScreen: fullScreen,
                  isScorePlaying: true,
                  playbackButtonLabel: '1×',
                  showBpmControls: false,
                  audioPositionMs: 250,
                  audioDurationMs: 2000,
                  handMode: HandIsolationMode.both,
                  onCycleHandMode: (_) {},
                  onToggleNoteStrips: (_) {},
                  onToggleFullScreen: () => fullScreen = !fullScreen,
                  onToggleScorePlayback: () {},
                  onAudioSeek: (_) {},
                  onClose: () {},
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Exit'), findsOneWidget);
    expect(find.byType(Slider), findsOneWidget);
    await tester.tap(find.text('Exit'));
    expect(fullScreen, isFalse);
  });

  test('FingeringNoteSnapper snaps above/below nearest notehead and stacks chord fingerings', () {
    final page = CmusicPage(
      index: 0,
      imageEntry: null,
      bwImageEntry: null,
      width: 1000,
      height: 1400,
      notes: [
        CmusicNote(
          topleft: CmusicPoint(490, 492),
          bottomright: CmusicPoint(510, 508),
          center: CmusicPoint(500, 500),
          letter: 'c',
        ),
      ],
    );

    // Tap slightly above and right of the notehead -> snaps directly above note center
    final above = FingeringNoteSnapper.snap(
      page: page,
      normX: 0.512,
      normY: 0.345, // y = 483 (above y=500)
      existingOnPage: const [],
    );
    expect(above.snapped, isTrue);
    expect(above.normX, closeTo(0.5, 1e-4));
    expect(above.normY, lessThan(492 / 1400));

    // Second fingering above the same note stacks cleanly higher without overlapping
    final stacked = FingeringNoteSnapper.snap(
      page: page,
      normX: 0.505,
      normY: 0.345,
      existingOnPage: [
        FingeringAnnotation(
          id: 'existing',
          pageIndex: 0,
          normX: above.normX,
          normY: above.normY,
          label: '3',
        ),
      ],
    );
    expect(stacked.snapped, isTrue);
    expect(stacked.normY, lessThan(above.normY - 0.005));

    // Tap below notehead -> snaps below notehead
    final below = FingeringNoteSnapper.snap(
      page: page,
      normX: 0.495,
      normY: 0.370, // y = 518 (below y=500)
      existingOnPage: const [],
    );
    expect(below.snapped, isTrue);
    expect(below.normY, greaterThan(508 / 1400));

    // Tap far away in blank margin -> stays free (unsnapped)
    final far = FingeringNoteSnapper.snap(
      page: page,
      normX: 0.1,
      normY: 0.1,
      existingOnPage: const [],
    );
    expect(far.snapped, isFalse);
    expect(far.normX, closeTo(0.1, 1e-6));
    expect(far.normY, closeTo(0.1, 1e-6));
  });

  test('FingeringRadialPicker hitTestChoice resolves center dead-zone, digits 1-5, and erase', () {
    const viewport = Size(400, 800);
    const anchor = Offset(200, 400);
    final layout = FingeringRadialPicker.resolveLayout(anchor, viewport);
    final centers = FingeringRadialPicker.choiceCenters(
      layout.center,
      flipDown: layout.flipDown,
      showErase: true,
    );

    // Inside dead-zone -> null
    expect(
      FingeringRadialPicker.hitTestChoice(
        anchor: anchor,
        viewportSize: viewport,
        pointerPos: anchor + const Offset(5, -5),
        showErase: true,
      ),
      isNull,
    );

    // Each digit center resolves cleanly to itself
    for (final d in FingeringRadialPicker.digits) {
      expect(
        FingeringRadialPicker.hitTestChoice(
          anchor: anchor,
          viewportSize: viewport,
          pointerPos: centers[d]!,
          showErase: true,
        ),
        d,
      );
    }

    // Erase button center resolves to eraseChoiceId
    expect(
      FingeringRadialPicker.hitTestChoice(
        anchor: anchor,
        viewportSize: viewport,
        pointerPos: centers[FingeringRadialPicker.eraseChoiceId]!,
        showErase: true,
      ),
      FingeringRadialPicker.eraseChoiceId,
    );
  });

  testWidgets(
      'DisplaySettingsSheet switches between Layout, Practice, and Colors tabs with live Sheet Preview',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();
    await settings.setActiveScheme('custom');

    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: LibraryColorTheme.ivoryPaper.toThemeData(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.2)),
          child: child!,
        ),
        home: Scaffold(
          body: DisplaySettingsSheet(settings: settings, showReaderControls: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Layout'), findsOneWidget);
    expect(find.text('Practice'), findsOneWidget);
    expect(find.text('Colors'), findsOneWidget);
    expect(find.text('Reading Layout'), findsOneWidget);

    await tester.tap(find.text('Practice'));
    await tester.pumpAndSettle();
    expect(find.text('Practice & Overlays'), findsOneWidget);
    expect(find.text('Hand Isolation'), findsOneWidget);

    await tester.tap(find.text('Colors'));
    await tester.pumpAndSettle();
    expect(find.text('Sheet Preview'), findsOneWidget);
    expect(find.text('Custom'), findsAtLeastNWidgets(1));
  });

  testWidgets(
      'ReaderTopBar opens grouped Practice Tools sheet with active badge and adapts to Ivory Paper light theme',
      (tester) async {
    ReaderMoreOption? chosen;

    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: LibraryColorTheme.ivoryPaper.toThemeData(),
        home: Scaffold(
          body: Column(
            children: [
              ReaderTopBar(
                fileName: 'Clair de Lune',
                pageCount: 6,
                mode: ReaderMode.view,
                isDirty: false,
                canUndo: false,
                canRedo: false,
                isSaving: false,
                canSwitchScore: true,
                isFullScreen: false,
                isMidiActive: true,
                connectedMidiDeviceCount: 1,
                isScorePlaying: false,
                isMetronomeRunning: true,
                metronomeBpm: 92,
                showMiniPiano: false,
                isFingeringMode: false,
                isRecording: false,
                hasAudio: false,
                hideBottomOverlayBar: false,
                onBack: () {},
                onOpenScoreSwitcher: () {},
                onModeSelected: (_) {},
                onUndo: () {},
                onRedo: () {},
                onSave: () {},
                onOpenDisplaySettings: () {},
                onToggleFullScreen: () {},
                onSelectMoreOption: (opt) => chosen = opt,
              ),
              const Spacer(),
              ReaderBottomBar(
                totalPages: 6,
                currentPage: 1,
                scrubbingPage: null,
                inStripMode: false,
                stripSegments: const [],
                currentStripIndex: 0,
                focusArea: null,
                staveAreas: const [],
                currentStaveIndex: 0,
                halfPageActive: false,
                halfPageState: null,
                pageHalfActive: false,
                pageHalfState: null,
                transparentOverlay: false,
                horizontalStaveStrip: false,
                staveVerticalPadding: 0.35,
                showPlayedNoteBoxes: true,
                showPlayheadCursor: true,
                showCursorDetectedNotes: false,
                staveFocusMode: false,
                halfPageTurn: false,
                isMicActive: false,
                isRecording: false,
                isMusicFollowActive: false,
                allowVerticalHalfPage: true,
                allowVerticalLandscapeMicFollow: false,
                activePracticeSection: null,
                sectionLoopCount: 0,
                onStepStripSegment: (_) {},
                onJumpToStripSegment: (_) {},
                onStepStave: (_) {},
                onFocusStaveIndex: (_) {},
                onStepPage: (_) {},
                onStepPageHalf: (_) {},
                onPageScrubStart: (_) {},
                onPageScrubUpdate: (_) {},
                onPageScrubEnd: (_) {},
                onSetHorizontalStaveStrip: (_) {},
                onToggleMicFollow: () {},
                onOpenStavePaddingSheet: () {},
                onSetShowPlayedNoteBoxes: (_) {},
                onSetShowPlayheadCursor: (_) {},
                onSetShowCursorDetectedNotes: (_) {},
                onSetStaveFocusMode: (_) {},
                onSetHalfPageTurn: (_) {},
                onOpenPracticeSectionSheet: () {},
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Active count badge shows 2 active tools (MIDI + Metronome)
    expect(find.text('2'), findsOneWidget);
    // Light theme chrome uses dark onSurface text rather than white
    final titleText = tester.widget<Text>(find.text('Clair de Lune'));
    expect(titleText.style?.color, isNot(Colors.white));

    // Tap More Options -> opens grouped Practice Tools bottom sheet
    await tester.tap(find.byTooltip('More Options'));
    await tester.pumpAndSettle();

    expect(find.text('Practice Tools'), findsOneWidget);
    expect(find.text('2 Active'), findsOneWidget);
    expect(find.text('Playback'), findsOneWidget);
    expect(find.text('Live Follow & Audio'), findsOneWidget);
    expect(find.text('Annotate & Export'), findsOneWidget);

    await tester.tap(find.text('Metronome (92 BPM)'));
    await tester.pumpAndSettle();
    expect(chosen, ReaderMoreOption.metronome);
  });
}
