import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cheatmusic_reader/models/cmusic_models.dart';
import 'package:cheatmusic_reader/models/color_schemes.dart';
import 'package:cheatmusic_reader/models/composer_pack.dart';
import 'package:cheatmusic_reader/models/practice_section.dart';
import 'package:cheatmusic_reader/rendering/barline_framing.dart';
import 'package:cheatmusic_reader/rendering/sheet_painter.dart';
import 'package:cheatmusic_reader/rendering/stave_focus_framing.dart';
import 'package:cheatmusic_reader/rendering/stave_strip_framing.dart';
import 'package:cheatmusic_reader/screens/cmusic_reader_screen.dart';
import 'package:cheatmusic_reader/screens/composers_store_screen.dart';
import 'package:cheatmusic_reader/screens/library_screen.dart';
import 'package:cheatmusic_reader/services/audio_sync_service.dart';
import 'package:cheatmusic_reader/services/cmusic_archive_service.dart';
import 'package:cheatmusic_reader/services/composer_catalog_service.dart';
import 'package:cheatmusic_reader/services/external_link_service.dart';
import 'package:cheatmusic_reader/services/library_service.dart';
import 'package:cheatmusic_reader/services/mic_follow_diagnostics.dart';
import 'package:cheatmusic_reader/services/music_follow_service.dart';
import 'package:cheatmusic_reader/services/settings_service.dart';
import 'package:cheatmusic_reader/services/starter_scores_service.dart';
import 'package:cheatmusic_reader/services/undo_manager.dart';
import 'package:cheatmusic_reader/widgets/add_mode_bar.dart';
import 'package:cheatmusic_reader/widgets/continuous_sheet_viewport.dart';
import 'package:cheatmusic_reader/widgets/display_settings_sheet.dart';
import 'package:cheatmusic_reader/widgets/edit_inspector.dart';
import 'package:cheatmusic_reader/widgets/horizontal_stave_strip_viewport.dart';
import 'package:cheatmusic_reader/widgets/mic_follow_diagnostic_sheet.dart';
import 'package:cheatmusic_reader/widgets/reader_overlay_bars.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('bgrToColor matches CheatMusic colors.txt palette', () {
    expect(bgrToColor([182, 58, 103]), kDefaultCheatMusicColors['a']);
    expect(bgrToColor([62, 47, 246]), kDefaultCheatMusicColors['c']);
    expect(bgrToColor([1, 224, 255]), kDefaultCheatMusicColors['e']);
    expect(bgrToColor([136, 151, 1]), kDefaultCheatMusicColors['g']);
  });

  test('CmusicNote parses note_type and legacy is_half_note cleanly', () {
    final modern = CmusicNote.fromJson({
      'topleft': [10, 20],
      'bottomright': [30, 40],
      'center': [20, 30],
      'letter': 'c',
      'accidental': 'sharp',
      'note_type': 'half',
      'auto_extended': true,
      'is_on_line': true,
    });
    expect(modern.noteType, 'half');
    expect(modern.isHollow, isTrue);
    expect(modern.toJson()['note_type'], 'half');

    final legacy = CmusicNote.fromJson({
      'topleft': [10, 20],
      'bottomright': [30, 40],
      'is_half_note': 'whole',
    });
    expect(legacy.noteType, 'whole');
    expect(legacy.isHollow, isTrue);
  });

  test('SheetMusicPainter directionalRect matches desktop accidental shading rules', () {
    CmusicNote make(String acc) => CmusicNote(
          topleft: CmusicPoint(100, 200),
          bottomright: CmusicPoint(140, 220),
          center: CmusicPoint(120, 210),
          letter: 'c',
          accidental: acc,
        );

    expect(SheetMusicPainter.directionalRect(make('')), const Rect.fromLTRB(100, 200, 140, 220));
    expect(SheetMusicPainter.directionalRect(make('sharp')), const Rect.fromLTRB(100, 200, 140, 210));
    expect(SheetMusicPainter.directionalRect(make('flat')), const Rect.fromLTRB(100, 210, 140, 220));
    expect(SheetMusicPainter.directionalRect(make('double_flat')), const Rect.fromLTRB(100, 200, 120, 220));
    expect(SheetMusicPainter.directionalRect(make('double_sharp')), const Rect.fromLTRB(120, 200, 140, 220));
  });

  test('MusicHorizontalBounds computes tight barline-centered framing', () {
    final page = CmusicPage(
      index: 0,
      imageEntry: 'images/page_0.png',
      bwImageEntry: 'bw/page_0.png',
      width: 1000,
      height: 1400,
      barlines: [
        CmusicFeature(
          topleft: CmusicPoint(150, 100),
          bottomright: CmusicPoint(154, 400),
          center: CmusicPoint(152, 250),
          type: 'barline',
        ),
        CmusicFeature(
          topleft: CmusicPoint(846, 100),
          bottomright: CmusicPoint(850, 400),
          center: CmusicPoint(848, 250),
          type: 'barline',
        ),
      ],
    );
    final bounds = MusicHorizontalBounds.fromPage(page, paddingFraction: 0.02);
    expect(bounds.isTight, isTrue);
    expect(bounds.left, closeTo(130, 0.1));
    expect(bounds.right, closeTo(870, 0.1));
    expect(bounds.centerX, closeTo(500, 0.1));
  });

  test('CmusicArchiveSession opens, reads page PNG, and saves annotations losslessly', () async {
    final tempDir = await Directory.systemTemp.createTemp('cmusic_test_');
    try {
      final path = '${tempDir.path}/sample.cmusic';
      final archive = Archive();
      final annJson = jsonEncode({
        'format_version': 1,
        'file_name': 'Test Piece',
        'num_pages': 1,
        'image_widths': [1000],
        'image_heights': [1400],
        'letter_colors': {
          'c': [62, 47, 246],
        },
        'type_colors': {},
        'pages': [
          {
            'index': 0,
            'image': 'images/page_0.png',
            'bw_image': 'bw/page_0.png',
            'notes': [
              {
                'topleft': [100, 200],
                'bottomright': [120, 216],
                'center': [110, 208],
                'letter': 'c',
                'accidental': 'sharp',
                'note_type': 'half',
                'auto_extended': true,
                'is_on_line': false,
              }
            ],
          }
        ],
      });
      archive.addFile(ArchiveFile.bytes('annotations.json', utf8.encode(annJson)));
      final fakePng = [137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4];
      archive.addFile(ArchiveFile.noCompress('images/page_0.png', fakePng.length, fakePng));

      await File(path).writeAsBytes(ZipEncoder().encode(archive));

      final session = await CmusicArchiveSession.open(path);
      expect(session.document.fileName, 'Test Piece');
      expect(session.document.pages.length, 1);
      expect(session.document.pages[0].notes!.first.noteType, 'half');
      expect(session.readPageImageBytes(0), fakePng);

      // Mutate note letter and save back
      session.document.pages[0].notes!.first.letter = 'g';
      await session.save();

      final reopened = await CmusicArchiveSession.open(path);
      expect(reopened.document.pages[0].notes!.first.letter, 'g');
      expect(reopened.readPageImageBytes(0), fakePng);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test('UndoManager supports snapshot undo/redo and dirty tracking', () {
    final doc = CmusicDocument(
      formatVersion: 1,
      fileName: 'UndoTest',
      numPages: 1,
      imageWidths: [1000],
      imageHeights: [1400],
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
          width: 1000,
          height: 1400,
          notes: [
            CmusicNote(
              topleft: CmusicPoint(50, 60),
              bottomright: CmusicPoint(70, 76),
              center: CmusicPoint(60, 68),
              letter: 'c',
              accidental: '',
              noteType: 'quarter',
            ),
          ],
          accidentals: [],
        ),
      ],
    );

    final undo = CmusicUndoManager();
    expect(undo.isDirty, isFalse);
    expect(undo.canUndo, isFalse);

    // Edit note letter + accidental
    undo.pushSnapshot(doc, 0, 'Change letter');
    doc.pages[0].notes!.first.letter = 'F';
    doc.pages[0].notes!.first.accidental = 'sharp';
    expect(undo.isDirty, isTrue);
    expect(undo.canUndo, isTrue);

    // Undo restores original state
    final undonePage = undo.undo(doc);
    expect(undonePage, 0);
    expect(doc.pages[0].notes!.first.letter, 'c');
    expect(doc.pages[0].notes!.first.accidental, '');
    expect(undo.isDirty, isFalse);
    expect(undo.canRedo, isTrue);

    // Redo re-applies
    final redonePage = undo.redo(doc);
    expect(redonePage, 0);
    expect(doc.pages[0].notes!.first.letter, 'F');
    expect(doc.pages[0].notes!.first.accidental, 'sharp');
    expect(undo.isDirty, isTrue);

    undo.markSaved();
    expect(undo.isDirty, isFalse);
  });

  test('StaveFocusFraming groups 4 grand-staff barline rows into 4 focusable areas', () {
    CmusicFeature bar(double x, double top, double bottom) => CmusicFeature(
          topleft: CmusicPoint(x, top),
          bottomright: CmusicPoint(x + 4, bottom),
          center: CmusicPoint(x + 2, (top + bottom) / 2),
          type: 'barline',
        );

    final page = CmusicPage(
      index: 0,
      imageEntry: 'images/page_0.png',
      bwImageEntry: 'bw/page_0.png',
      width: 1654,
      height: 2339,
      barlines: [
        // Row 0 (center ~300)
        bar(200, 200, 400),
        bar(700, 202, 402),
        bar(1400, 198, 398),
        // Row 1 (center ~800)
        bar(200, 700, 900),
        bar(850, 705, 905),
        bar(1400, 695, 895),
        // Row 2 (center ~1350)
        bar(200, 1250, 1450),
        bar(1400, 1250, 1450),
        // Row 3 (center ~1900)
        bar(200, 1800, 2000),
        bar(900, 1800, 2000),
        bar(1400, 1800, 2000),
      ],
    );

    final areas = StaveFocusFraming.extractForPage(page);
    expect(areas.length, 4);
    expect(areas[0].centerY, closeTo(300, 5));
    expect(areas[1].centerY, closeTo(800, 5));
    expect(areas[2].centerY, closeTo(1350, 5));
    expect(areas[3].centerY, closeTo(1900, 5));
    expect(areas[0].rowsOnPage, 4);
    expect(StaveFocusFraming.findClosestIndex(areas, 0, 1320), 2);
  });

  test('LibraryService.compareNatural orders numbers naturally (1, 2, 3, 10, 100, 101)', () {
    final raw = ['100', '2', '10', '1', '101', '3'];
    raw.sort(LibraryService.compareNatural);
    expect(raw, ['1', '2', '3', '10', '100', '101']);

    final prefixed = [
      'Etude 101.cmusic',
      'Etude 2.cmusic',
      'Etude 10.cmusic',
      'Etude 1.cmusic',
      'Etude 100.cmusic',
      'Etude 3.cmusic',
    ];
    prefixed.sort(LibraryService.compareNatural);
    expect(prefixed, [
      'Etude 1.cmusic',
      'Etude 2.cmusic',
      'Etude 3.cmusic',
      'Etude 10.cmusic',
      'Etude 100.cmusic',
      'Etude 101.cmusic',
    ]);
  });

  test('LibraryService.listDirectory sorts folders and files naturally', () async {
    final tempDir = await Directory.systemTemp.createTemp('library_sort_test_');
    try {
      await Directory('${tempDir.path}/Book 10').create();
      await Directory('${tempDir.path}/Book 2').create();
      for (final n in ['100', '2', '10', '1', '101', '3']) {
        await File('${tempDir.path}/$n.pdf').writeAsBytes([1, 2, 3]);
      }

      final items = await LibraryService.listDirectory(tempDir.path);
      expect(
        items.map((e) => e.displayName).toList(),
        ['Book 2', 'Book 10', '1', '2', '3', '10', '100', '101'],
      );
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  Future<void> pumpUntilFound(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 40; i++) {
      if (finder.evaluate().isNotEmpty) return;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
  }

  testWidgets('LibraryScreen shows no preview images, no ellipsis on file/folder names, and no overflow',
      (tester) async {
    late Directory tempDir;
    late AppSettings settings;

    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('library_ui_test_');
      final subDir = Directory(
        '${tempDir.path}/Very Long Folder Name That Should Wrap Completely Without Ellipses',
      );
      await subDir.create();
      for (final name in [
        '10.pdf',
        '2.pdf',
        '1.cmusic',
        '100.pdf',
        '101.pdf',
        '3.pdf',
        'Beethoven Piano Sonata No 14 Op 27 No 2 Moonlight Complete Edition.cmusic',
      ]) {
        await File('${tempDir.path}/$name').writeAsBytes([1, 2, 3, 4]);
      }

      SharedPreferences.setMockInitialValues({
        'root_directories': [tempDir.path],
      });
      settings = AppSettings();
      await settings.load();
    });

    try {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.25)),
            child: child!,
          ),
          home: LibraryScreen(settings: settings),
        ),
      );
      final folderFinder = find.text(
        'Very Long Folder Name That Should Wrap Completely Without Ellipses',
      );
      await pumpUntilFound(tester, folderFinder);

      // No preview images rendered on file/folder tiles; only the app logo appears in SliverAppBar
      expect(find.descendant(of: find.byType(Card), matching: find.byType(Image)), findsNothing);
      expect(
        find.descendant(of: find.byType(SliverAppBar), matching: find.byType(Image)),
        findsOneWidget,
      );

      // Folder breadcrumb text has no ellipsis truncation
      final dirText = tester.widget<Text>(find.text(tempDir.path));
      expect(dirText.maxLines, isNull);
      expect(dirText.overflow, isNot(TextOverflow.ellipsis));

      // Long folder name item has no ellipsis truncation
      final folderText = tester.widget<Text>(folderFinder);
      expect(folderText.maxLines, isNull);
      expect(folderText.overflow, isNot(TextOverflow.ellipsis));

      // Natural ordering on screen: 1 < 2 < 3 < 10 < 100 < 101
      final orderedLabels = ['1', '2', '3', '10', '100', '101'];
      double? prevY;
      for (final label in orderedLabels) {
        final y = tester.getTopLeft(find.text(label)).dy;
        if (prevY != null) {
          expect(y, greaterThan(prevY), reason: '$label should appear below previous item');
        }
        prevY = y;
      }

      // Open Library Folders via the 3-dots More Options menu and verify zero overflow & no ellipsis
      expect(find.byTooltip('Library Folders'), findsNothing);
      await tester.tap(find.byTooltip('More Options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Library Folders'));
      await tester.pumpAndSettle();
      final sheetSubtitle = tester.widget<Text>(find.text(tempDir.path).last);
      expect(sheetSubtitle.maxLines, isNull);
      expect(sheetSubtitle.overflow, isNot(TextOverflow.ellipsis));
      Navigator.of(tester.element(find.text('Library Folders'))).pop();
      await tester.pumpAndSettle();

      // Long filename item has no ellipsis truncation
      final longFileFinder = find.text(
        'Beethoven Piano Sonata No 14 Op 27 No 2 Moonlight Complete Edition',
      );
      await tester.scrollUntilVisible(
        longFileFinder,
        120,
        scrollable: find.byType(Scrollable).first,
      );
      final fileText = tester.widget<Text>(longFileFinder);
      expect(fileText.maxLines, isNull);
      expect(fileText.overflow, isNot(TextOverflow.ellipsis));
    } finally {
      await tester.runAsync(() => tempDir.delete(recursive: true));
    }
  });

  testWidgets('DisplaySettingsSheet, EditInspector, AddModeBar, and CmusicReaderScreen render without overflow on compact screens',
      (tester) async {
    late AppSettings settings;
    late Directory tempDir;
    late String cmusicPath;

    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      settings = AppSettings();
      await settings.load();
      await settings.setActiveScheme('custom');

      tempDir = await Directory.systemTemp.createTemp('reader_ui_test_');
      cmusicPath = '${tempDir.path}/Very Long Score Title Without Ellipses.cmusic';
      final archive = Archive();
      final annJson = jsonEncode({
        'format_version': 1,
        'file_name': 'Very Long Score Title Without Ellipses',
        'num_pages': 3,
        'image_widths': [1000, 1000, 1000],
        'image_heights': [1400, 1400, 1400],
        'letter_colors': {},
        'type_colors': {},
        'pages': [
          {'index': 0, 'image': 'images/page_0.png', 'bw_image': 'bw/page_0.png'},
          {'index': 1, 'image': 'images/page_1.png', 'bw_image': 'bw/page_1.png'},
          {'index': 2, 'image': 'images/page_2.png', 'bw_image': 'bw/page_2.png'},
        ],
      });
      archive.addFile(ArchiveFile.bytes('annotations.json', utf8.encode(annJson)));
      await File(cmusicPath).writeAsBytes(ZipEncoder().encode(archive));
    });

    try {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 1. DisplaySettingsSheet
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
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

      // 2. EditInspector (phone bottom sheet & Center tab & landscape short viewport)
      final sampleNote = CmusicNote(
        topleft: CmusicPoint(10, 10),
        bottomright: CmusicPoint(30, 30),
        center: CmusicPoint(20, 20),
        letter: 'c',
        accidental: 'sharp',
        noteType: 'quarter',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: EditInspector(
                feature: sampleNote,
                colorScheme: settings.activeScheme,
                isSideRail: false,
                onSetLetter: (_) {},
                onSetAccidental: (_) {},
                onNudgeBorder: ({dLeft = 0, dTop = 0, dRight = 0, dBottom = 0}) {},
                onNudgeCenter: ({dx = 0, dy = 0}) {},
                onResetCenter: () {},
                onDelete: () {},
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Center'));
      await tester.pumpAndSettle();

      // Test EditInspector side rail at 300px width
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: Align(
              alignment: Alignment.centerRight,
              child: EditInspector(
                feature: sampleNote,
                colorScheme: settings.activeScheme,
                isSideRail: true,
                onSetLetter: (_) {},
                onSetAccidental: (_) {},
                onNudgeBorder: ({dLeft = 0, dTop = 0, dRight = 0, dBottom = 0}) {},
                onNudgeCenter: ({dx = 0, dy = 0}) {},
                onResetCenter: () {},
                onDelete: () {},
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 3. AddModeBar
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: AddModeBar(
              category: AddCategory.note,
              noteType: 'quarter',
              accidentalType: 'sharp',
              onCategoryChanged: (_) {},
              onNoteTypeChanged: (_) {},
              onAccidentalTypeChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 4. CmusicReaderScreen with a real temp .cmusic file in View, Edit, and Add modes
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: CmusicReaderScreen(filePath: cmusicPath, settings: settings),
        ),
      );
      final titleFinder = find.text('Very Long Score Title Without Ellipses');
      await pumpUntilFound(tester, titleFinder);

      final titleText = tester.widget<Text>(titleFinder);
      expect(titleText.maxLines, isNull);
      expect(titleText.overflow, isNot(TextOverflow.ellipsis));

      // Switch to Edit and Add modes on 320px screen
      await tester.tap(find.text('Edit'));
      await tester.pump();
      await tester.tap(find.text('Add'));
      await tester.pump();
    } finally {
      await tester.runAsync(() => tempDir.delete(recursive: true));
    }
  });

  testWidgets('Tapping reader title opens Quick Score Switcher and switches to adjacent score',
      (tester) async {
    late AppSettings settings;
    late Directory tempDir;
    late String score1Path;
    late String score2Path;

    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      settings = AppSettings();
      await settings.load();

      tempDir = await Directory.systemTemp.createTemp('switcher_ui_test_');
      Future<void> writeScore(String path, String title) async {
        final archive = Archive();
        final annJson = jsonEncode({
          'format_version': 1,
          'file_name': title,
          'num_pages': 1,
          'image_widths': [1000],
          'image_heights': [1400],
          'letter_colors': {},
          'type_colors': {},
          'pages': [
            {'index': 0, 'image': 'images/page_0.png', 'bw_image': 'bw/page_0.png'},
          ],
        });
        archive.addFile(ArchiveFile.bytes('annotations.json', utf8.encode(annJson)));
        await File(path).writeAsBytes(ZipEncoder().encode(archive));
      }

      score1Path = '${tempDir.path}/1 - Prelude.cmusic';
      score2Path = '${tempDir.path}/2 - Fugue in C Minor.cmusic';
      await writeScore(score1Path, '1 - Prelude');
      await writeScore(score2Path, '2 - Fugue in C Minor');
    });

    try {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: CmusicReaderScreen(
            filePath: score1Path,
            settings: settings,
            siblingPaths: [score1Path, score2Path],
          ),
        ),
      );
      await pumpUntilFound(tester, find.text('1 - Prelude'));

      // Tap title to open quick score switcher bottom sheet
      await tester.tap(find.text('1 - Prelude'));
      await tester.pumpAndSettle();

      expect(find.text('Switch Score'), findsOneWidget);
      expect(find.text('1 of 2'), findsOneWidget);
      expect(find.text('2 - Fugue in C Minor'), findsOneWidget);

      // Tap adjacent score to switch directly
      await tester.tap(find.text('2 - Fugue in C Minor'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await pumpUntilFound(tester, find.text('2 - Fugue in C Minor'));
      expect(find.text('2 - Fugue in C Minor'), findsOneWidget);
    } finally {
      await tester.runAsync(() => tempDir.delete(recursive: true));
    }
  });

  test('StaveStripFraming slices staves with configurable vertical padding and builds chord timeline', () {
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
      fileName: 'StripTest',
      numPages: 1,
      imageWidths: [1600],
      imageHeights: [2200],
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
          height: 2200,
          barlines: [
            // Stave 0: y 300..500 (coreHeight = 200)
            bar(200, 300, 500),
            bar(1400, 300, 500),
            // Stave 1: y 1100..1300 (coreHeight = 200)
            bar(200, 1100, 1300),
            bar(1400, 1100, 1300),
          ],
          notes: [
            // C4 + E4 chord on stave 0 at x=400
            note(400, 380, 'c'),
            note(405, 440, 'e'),
            // F#4 on stave 0 at x=700
            note(700, 390, 'f', acc: 'sharp'),
            // G4 on stave 1 at x=350
            note(350, 1180, 'g'),
          ],
        ),
      ],
    );

    final tight = StaveStripFraming.extractAll(doc, verticalPaddingFraction: 0.0);
    final padded = StaveStripFraming.extractAll(doc, verticalPaddingFraction: 0.5);
    expect(tight.length, 2);
    expect(padded.length, 2);
    expect(tight[0].cropTopY, closeTo(300, 0.1));
    expect(tight[0].cropBottomY, closeTo(500, 0.1));
    expect(padded[0].cropTopY, closeTo(200, 0.1));
    expect(padded[0].cropBottomY, closeTo(600, 0.1));

    final timeline = StaveStripFraming.buildScoreTimeline(doc, padded);
    expect(timeline.length, 3);
    expect(timeline[0].segmentIndex, 0);
    expect(timeline[0].pitchClasses, {0, 4}); // C + E chord clustered together
    expect(timeline[1].segmentIndex, 0);
    expect(timeline[1].pitchClasses, {6}); // F#
    expect(timeline[2].segmentIndex, 1);
    expect(timeline[2].pitchClasses, {7}); // G
  });

  test('StaveStripFraming derives exact MIDI octaves from stafflines, clefs, and note letters', () {
    CmusicStaffLine staffLine(double y) => CmusicStaffLine(
          topleft: CmusicPoint(200, y - 1),
          bottomright: CmusicPoint(1400, y + 1),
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
      fileName: 'OctaveTest',
      numPages: 1,
      imageWidths: [1600],
      imageHeights: [1000],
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
          height: 1000,
          staffLines: [
            // Treble staff: y = 200, 220, 240 (B4), 260, 280
            for (final y in [200.0, 220.0, 240.0, 260.0, 280.0]) staffLine(y),
            // Bass staff: y = 400, 420, 440 (D3), 460, 480
            for (final y in [400.0, 420.0, 440.0, 460.0, 480.0]) staffLine(y),
          ],
          trebleClefs: [clef(230, 240, 'treble_clef')],
          bassClefs: [clef(230, 430, 'bass_clef')],
          barlines: [bar(200, 200, 480), bar(1400, 200, 480)],
          notes: [
            // Beat 0: C4 (ledger line below treble at y=300) + G2 (bottom line bass at y=480)
            note(400, 300, 'c'),
            note(402, 480, 'g'),
            // Beat 1: F#5 (top line treble at y=200)
            note(650, 200, 'f', acc: 'sharp'),
            // Beat 2: C6 (2 ledger lines above treble at y=160)
            note(900, 160, 'c'),
          ],
        ),
      ],
    );

    final segs = StaveStripFraming.extractAll(doc, verticalPaddingFraction: 0.35);
    final timeline = StaveStripFraming.buildScoreTimeline(doc, segs);
    expect(timeline.length, 3);
    expect(timeline[0].midiNotes, {60, 43}); // C4 + G2
    expect(timeline[1].midiNotes, {78}); // F#5
    expect(timeline[2].midiNotes, {84}); // C6
  });

  test('MidiNoteDetector rejects harmonics/sustain re-triggers and SequenceScoreFollower aligns past history without rhythm', () {
    // Rich harmonic tone (fundamental + 2nd/3rd/4th harmonics like a piano)
    List<double> synthPianoTone(double f0, int sampleCount, {int phaseOffset = 0}) {
      return List<double>.generate(sampleCount, (i) {
        final t = (i + phaseOffset) / MidiNoteDetector.sampleRate;
        final s = 1.0 * math.sin(2 * math.pi * f0 * t) +
            0.6 * math.sin(2 * math.pi * f0 * 2 * t) +
            0.35 * math.sin(2 * math.pi * f0 * 3 * t) +
            0.2 * math.sin(2 * math.pi * f0 * 4 * t);
        return s * 0.25;
      });
    }

    // 1. Sustained C4 with strong overtones for 24 frames (~1.1s) must emit ONCE as MIDI 60 (C4).
    final detector = MidiNoteDetector();
    final emitted = <DetectedPlayedEvent>[];
    for (var f = 0; f < 24; f++) {
      final ev = detector.pushSamples(
        synthPianoTone(261.63, 1024, phaseOffset: f * 1024),
      );
      if (ev != null) emitted.add(ev);
    }
    expect(emitted.length, 1);
    expect(emitted.first.midiNotes, {60}); // exact C4, no overtone hallucinations

    // 2. SequenceScoreFollower aligns played notes + past notes against score notes + past score notes
    // without using rhythm and without skipping ahead.
    ScoreBeatEvent scoreNote(int idx, int midi) {
      final pc = midi % 12;
      final tmpl = Float64List(12);
      tmpl[pc] = 1.0;
      return ScoreBeatEvent(
        index: idx,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: (idx + 1) / 8.0,
        nativeX: (idx + 1) * 150.0,
        midiNotes: {midi},
        pitchClasses: {pc},
        chromaTemplate: tmpl,
      );
    }

    DetectedPlayedEvent played(int midi) => DetectedPlayedEvent(
          midiNotes: {midi},
          pitchClasses: {midi % 12},
          label: DetectedPlayedEvent.midiToName(midi),
        );

    // Score: C4(60), D4(62), E4(64), F4(65), G4(67), E4(64), C4(60)
    final score = [
      scoreNote(0, 60),
      scoreNote(1, 62),
      scoreNote(2, 64),
      scoreNote(3, 65),
      scoreNote(4, 67),
      scoreNote(5, 64),
      scoreNote(6, 60),
    ];
    final follower = SequenceScoreFollower(score);
    var t = DateTime(2026, 1, 1, 12, 0, 0);

    // Play C4 (note 0) -> stays at 0
    follower.processPlayedEvent(played(60), nowOverride: t);
    expect(follower.currentIndex, 0);

    // Play random wrong note A#5 (82) -> must NOT advance!
    t = t.add(const Duration(seconds: 1));
    follower.processPlayedEvent(played(82), nowOverride: t);
    expect(follower.currentIndex, 0);

    // Play wrong octave D5 (74) instead of D4 (62) -> weak octave-off score must NOT advance!
    t = t.add(const Duration(seconds: 1));
    follower.processPlayedEvent(played(74), nowOverride: t);
    expect(follower.currentIndex, 0);

    // Now play the real melody with wildly varying pauses (rhythm-free!):
    // C4 -> D4 -> E4 -> F4 -> G4 -> E4 -> C4
    for (final (midi, expectedIdx, waitSec) in [
      (60, 0, 2),
      (62, 1, 5),
      (64, 2, 1), // Matches E4 at index 2 (NOT index 5!) thanks to past history [C4, D4, E4]
      (65, 3, 8),
      (67, 4, 1),
      (64, 5, 3), // Now matches E4 at index 5 thanks to past history [F4, G4, E4]
      (60, 6, 4),
    ]) {
      t = t.add(Duration(seconds: waitSec));
      follower.processPlayedEvent(played(midi), nowOverride: t);
      expect(follower.currentIndex, expectedIdx);
    }
    expect(follower.matchedEventIndices, {0, 1, 2, 3, 4, 5, 6});
    expect(follower.skippedEventIndices, isEmpty);
  });

  test('SequenceScoreFollower handles two-hand rolled chords and held bass without skipping ahead', () {
    ScoreBeatEvent chord(int idx, Set<int> midis) {
      final pcs = midis.map((m) => m % 12).toSet();
      return ScoreBeatEvent(
        index: idx,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: (idx + 1) / 5.0,
        nativeX: (idx + 1) * 200.0,
        midiNotes: midis,
        pitchClasses: pcs,
        chromaTemplate: Float64List(12),
      );
    }

    DetectedPlayedEvent struck(Set<int> newlyStruck, {Set<int>? allSounding}) {
      final all = allSounding ?? newlyStruck;
      return DetectedPlayedEvent(
        midiNotes: all,
        newMidiNotes: newlyStruck,
        pitchClasses: newlyStruck.map((m) => m % 12).toSet(),
        label: newlyStruck.map(DetectedPlayedEvent.midiToName).join(' '),
      );
    }

    // Two-hand score:
    // Beat 0: LH C3(48) + RH E4(64)
    // Beat 1: RH F4(65) (while LH C3 is still held!)
    // Beat 2: RH G4(67) (while LH C3 is still held!)
    // Beat 3: LH G2(43) + RH B4(71)
    final score = [
      chord(0, {48, 64}),
      chord(1, {65}),
      chord(2, {67}),
      chord(3, {43, 71}),
    ];
    final follower = SequenceScoreFollower(score);
    var t = DateTime(2026, 1, 1, 12, 0, 0);

    // Beat 0 played slightly rolled: LH C3 hits first, RH E4 lands 90ms later -> stays on Beat 0!
    follower.processPlayedEvent(struck({48}), nowOverride: t);
    t = t.add(const Duration(milliseconds: 90));
    follower.processPlayedEvent(struck({64}, allSounding: {48, 64}), nowOverride: t);
    expect(follower.currentIndex, 0);

    // Beat 1: RH plays F4 while LH C3 is still held -> advances cleanly to Beat 1 (not 2 or 3!)
    t = t.add(const Duration(milliseconds: 600));
    follower.processPlayedEvent(struck({65}, allSounding: {48, 65}), nowOverride: t);
    expect(follower.currentIndex, 1);

    // Beat 2: RH plays G4 while LH C3 is still held -> advances cleanly to Beat 2
    t = t.add(const Duration(milliseconds: 500));
    follower.processPlayedEvent(struck({67}, allSounding: {48, 67}), nowOverride: t);
    expect(follower.currentIndex, 2);

    // Beat 3: both hands hit together (G2 + B4) -> advances to Beat 3
    t = t.add(const Duration(milliseconds: 700));
    follower.processPlayedEvent(struck({43, 71}), nowOverride: t);
    expect(follower.currentIndex, 3);
    expect(follower.matchedEventIndices, {0, 1, 2, 3});
    expect(follower.skippedEventIndices, isEmpty);
  });

  testWidgets('Horizontal Stave Strip mode and padding sheet render without overflow on 320px screen',
      (tester) async {
    late AppSettings settings;
    late Directory tempDir;
    late String path;

    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      settings = AppSettings();
      await settings.load();

      tempDir = await Directory.systemTemp.createTemp('strip_ui_test_');
      path = '${tempDir.path}/Strip Score.cmusic';
      final archive = Archive();
      final annJson = jsonEncode({
        'format_version': 1,
        'file_name': 'Strip Score',
        'num_pages': 1,
        'image_widths': [1600],
        'image_heights': [2200],
        'letter_colors': {},
        'type_colors': {},
        'pages': [
          {
            'index': 0,
            'image': 'images/page_0.png',
            'bw_image': 'bw/page_0.png',
            'barlines': [
              {'topleft': [200, 300], 'bottomright': [204, 500], 'center': [202, 400], 'type': 'barline'},
              {'topleft': [1400, 300], 'bottomright': [1404, 500], 'center': [1402, 400], 'type': 'barline'},
              {'topleft': [200, 1100], 'bottomright': [204, 1300], 'center': [202, 1200], 'type': 'barline'},
              {'topleft': [1400, 1100], 'bottomright': [1404, 1300], 'center': [1402, 1200], 'type': 'barline'},
            ],
            'notes': [
              {'topleft': [400, 380], 'bottomright': [416, 396], 'center': [408, 388], 'letter': 'c', 'accidental': ''},
              {'topleft': [600, 1180], 'bottomright': [616, 1196], 'center': [608, 1188], 'letter': 'g', 'accidental': ''},
            ],
          },
        ],
      });
      archive.addFile(ArchiveFile.bytes('annotations.json', utf8.encode(annJson)));
      await File(path).writeAsBytes(ZipEncoder().encode(archive));
    });

    try {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: CmusicReaderScreen(filePath: path, settings: settings),
        ),
      );
      await pumpUntilFound(tester, find.text('Horizontal Scroll'));

      // Top-right bar should not show redundant audio import or removed voice control icons
      expect(find.byTooltip('Sync Audio File & Export Video'), findsNothing);
      expect(find.byTooltip('Voice Control ("next" / "back")'), findsNothing);

      // Auto-Fit is removed from bottom bar
      expect(find.text('Auto-Fit'), findsNothing);

      // Toggle Horizontal Scroll mode on -> controls show directly without collapsible Tools drawer
      await tester.tap(find.text('Horizontal Scroll'));
      await tester.pumpAndSettle();

      expect(find.text('Stave 1/2 • P1'), findsOneWidget);
      expect(find.text('Tools'), findsNothing);
      expect(find.text('Hide Tools'), findsNothing);
      expect(find.text('Loop'), findsOneWidget);
      expect(find.text('Mic Follow'), findsOneWidget);
      expect(find.text('MIDI'), findsNothing);
      expect(find.text('Record'), findsNothing);
      expect(find.text('Audio'), findsNothing);
      expect(find.text('Video'), findsNothing);
      // Boxes, Cursor, and Cursor Notes are hidden until Mic Follow is active
      expect(find.text('Boxes'), findsNothing);
      expect(find.text('Cursor'), findsNothing);
      expect(find.text('Cursor Notes'), findsNothing);
      expect(find.text('Pad 35%'), findsOneWidget);

      // Open top-right More Options dropdown and verify MIDI, Record, Import Audio, Export Video with Audio were moved there
      expect(find.byTooltip('More Options'), findsOneWidget);
      await tester.tap(find.byTooltip('More Options'));
      await tester.pumpAndSettle();
      expect(find.text('MIDI'), findsOneWidget);
      expect(find.text('Record'), findsOneWidget);
      expect(find.text('Import Audio'), findsOneWidget);
      expect(find.text('Export Video with Audio'), findsOneWidget);

      // Dismiss popup menu cleanly
      Navigator.of(tester.element(find.text('MIDI'))).pop();
      await tester.pumpAndSettle();

      // Open Practice Sections sheet and verify presets + zero overflow on 320px screen
      await tester.tap(find.text('Loop'));
      await tester.pumpAndSettle();
      expect(find.text('Practice Sections'), findsOneWidget);
      expect(find.text('Current Page (P1)'), findsOneWidget);
      expect(find.text('Current Stave (1)'), findsOneWidget);

      // Select Current Stave preset and verify Loop chip reflects active section
      await tester.tap(find.text('Current Stave (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Loop: Stave 1 (P1)'), findsOneWidget);

      // Open Stave Padding quick sheet and verify zero overflow
      await tester.tap(find.text('Pad 35%'));
      await tester.pumpAndSettle();
      expect(find.text('Stave Top & Bottom Padding'), findsOneWidget);

      // Dismiss sheet cleanly
      Navigator.of(tester.element(find.text('Stave Top & Bottom Padding'))).pop();
      await tester.pumpAndSettle();
    } finally {
      await tester.runAsync(() => tempDir.delete(recursive: true));
    }
  });

  test('PracticeSection presets, custom normalization, persistence, and SequenceScoreFollower looping', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();

    final segs = [
      const StaveStripSegment(
        globalIndex: 0,
        pageIndex: 0,
        rowIndex: 0,
        rowsOnPage: 2,
        leftX: 100,
        rightX: 1500,
        coreTopY: 200,
        coreBottomY: 400,
        cropTopY: 130,
        cropBottomY: 470,
        pageWidth: 1600,
        pageHeight: 2200,
      ),
      const StaveStripSegment(
        globalIndex: 1,
        pageIndex: 0,
        rowIndex: 1,
        rowsOnPage: 2,
        leftX: 100,
        rightX: 1500,
        coreTopY: 900,
        coreBottomY: 1100,
        cropTopY: 830,
        cropBottomY: 1170,
        pageWidth: 1600,
        pageHeight: 2200,
      ),
      const StaveStripSegment(
        globalIndex: 2,
        pageIndex: 1,
        rowIndex: 0,
        rowsOnPage: 1,
        leftX: 100,
        rightX: 1500,
        coreTopY: 200,
        coreBottomY: 400,
        cropTopY: 130,
        cropBottomY: 470,
        pageWidth: 1600,
        pageHeight: 2200,
      ),
    ];

    final page0 = PracticeSection.forPage(segs, 0)!;
    expect(page0.start.segmentIndex, 0);
    expect(page0.end.segmentIndex, 1);

    final stave1 = PracticeSection.forStave(segs, 1)!;
    expect(stave1.start.segmentIndex, 1);
    expect(stave1.end.segmentIndex, 1);

    // Custom section with reversed points swaps automatically
    final custom = PracticeSection.custom(
      id: 'sec_chorus',
      name: 'Chorus',
      a: const StripPosition(segmentIndex: 2, fracX: 0.75),
      b: const StripPosition(segmentIndex: 1, fracX: 0.25),
      segmentCount: segs.length,
    );
    expect(custom.start, const StripPosition(segmentIndex: 1, fracX: 0.25));
    expect(custom.end, const StripPosition(segmentIndex: 2, fracX: 0.75));

    // Persistence round-trip across AppSettings reloads
    await settings.savePracticeSection('/scores/song.cmusic', custom);
    await settings.renamePracticeSection('/scores/song.cmusic', 'sec_chorus', 'Hard Bridge');
    final reloaded = AppSettings();
    await reloaded.load();
    final restored = reloaded.savedPracticeSectionsFor('/scores/song.cmusic');
    expect(restored.length, 1);
    expect(restored.first.name, 'Hard Bridge');
    expect(restored.first.start, const StripPosition(segmentIndex: 1, fracX: 0.25));
    expect(restored.first.end, const StripPosition(segmentIndex: 2, fracX: 0.75));

    await reloaded.deletePracticeSection('/scores/song.cmusic', 'sec_chorus');
    expect(reloaded.savedPracticeSectionsFor('/scores/song.cmusic'), isEmpty);

    // SequenceScoreFollower stays within loop bounds and wraps to start on replay
    ScoreBeatEvent ev(int idx, int segIdx, double fracX, int midi) => ScoreBeatEvent(
          index: idx,
          segmentIndex: segIdx,
          pageIndex: segIdx == 2 ? 1 : 0,
          segmentFracX: fracX,
          nativeX: fracX * 1400,
          midiNotes: {midi},
          pitchClasses: {midi % 12},
          chromaTemplate: Float64List(12),
        );
    DetectedPlayedEvent played(int midi) => DetectedPlayedEvent(
          midiNotes: {midi},
          pitchClasses: {midi % 12},
          label: DetectedPlayedEvent.midiToName(midi),
        );

    final timeline = [
      ev(0, 0, 0.2, 60), // outside loop
      ev(1, 1, 0.3, 62), // inside loop start
      ev(2, 1, 0.7, 64), // inside loop
      ev(3, 2, 0.5, 65), // inside loop end
      ev(4, 2, 0.9, 67), // outside loop
    ];
    final bounds = custom.resolveTimelineBounds(timeline)!;
    expect(bounds, (1, 3));

    final follower = SequenceScoreFollower(
      timeline,
      initialIndex: bounds.$1,
      loopStartIndex: bounds.$1,
      loopEndIndex: bounds.$2,
    );
    var t = DateTime(2026, 1, 1, 12, 0, 0);
    follower.processPlayedEvent(played(62), nowOverride: t);
    t = t.add(const Duration(seconds: 1));
    follower.processPlayedEvent(played(64), nowOverride: t);
    t = t.add(const Duration(seconds: 1));
    follower.processPlayedEvent(played(65), nowOverride: t);
    expect(follower.currentIndex, 3);
    expect(follower.isAtCompletedLoopEnd, isTrue);

    // Playing note 4 (G4, outside loop) must NOT leave the loop
    t = t.add(const Duration(seconds: 1));
    follower.processPlayedEvent(played(67), nowOverride: t);
    expect(follower.currentIndex, 3);

    // Playing note 1 (D4, loop start) wraps cleanly back to loopStartIndex and increments loopCount!
    t = t.add(const Duration(seconds: 1));
    follower.processPlayedEvent(played(62), nowOverride: t);
    expect(follower.currentIndex, 1);
    expect(follower.didWrapOnLastStep, isTrue);
    expect(follower.loopCount, 1);
  });

  testWidgets('Open-source, Patreon, and Custom Conversion links render in order without overflow',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();

    expect(ExternalLinkService.websiteUrl, 'https://cheatmusic.org');
    expect(
      ExternalLinkService.patreonUrl,
      'https://patreon.com/CheatMusic?utm_medium=unknown&utm_source=join_link&utm_campaign=creatorshare_creator&utm_content=copyLink',
    );
    expect(
      ExternalLinkService.customConversionUrl,
      'https://cheatmusic.org/products/custom-conversion',
    );
    expect(
      ExternalLinkService.sightReadingTrainerUrl,
      'https://cheatmusic.org/pages/sight-reading-trainer',
    );

    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: DisplaySettingsSheet(settings: settings, showReaderControls: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final storeFinder = find.text('Composers Store');
    final websiteFinder = find.text('Convert your sheet music using free and open source software');
    final patreonFinder = find.text(
      'Subscribe to my Patreon for lower rates on converting your sheet music',
    );
    final customFinder = find.text('Request a Custom Conversion');
    final trainerFinder = find.text('Try the Sight Reading Trainer');

    expect(storeFinder, findsOneWidget);
    expect(websiteFinder, findsOneWidget);
    expect(patreonFinder, findsOneWidget);
    expect(customFinder, findsOneWidget);
    expect(trainerFinder, findsOneWidget);

    expect(tester.getTopLeft(websiteFinder).dy, lessThan(tester.getTopLeft(patreonFinder).dy));
    expect(tester.getTopLeft(patreonFinder).dy, lessThan(tester.getTopLeft(customFinder).dy));
    expect(tester.getTopLeft(customFinder).dy, lessThan(tester.getTopLeft(trainerFinder).dy));
  });

  test('SequenceScoreFollower detects stalled tracking and recovers when user jumps far ahead or back', () {
    ScoreBeatEvent noteEv(int idx, int midi) => ScoreBeatEvent(
          index: idx,
          segmentIndex: idx ~/ 10,
          pageIndex: idx ~/ 30,
          segmentFracX: (idx % 10) / 10.0,
          nativeX: (idx % 10) * 120.0,
          midiNotes: {midi},
          pitchClasses: {midi % 12},
          chromaTemplate: Float64List(12),
        );
    DetectedPlayedEvent played(int midi) => DetectedPlayedEvent(
          midiNotes: {midi},
          pitchClasses: {midi % 12},
          label: DetectedPlayedEvent.midiToName(midi),
        );

    // Build a 60-beat score with distinct melodic regions (no identical global repeats)
    final midis = <int>[
      // 0..9
      60, 62, 64, 65, 67, 69, 71, 72, 71, 69,
      // 10..19 (distinct region A)
      48, 52, 55, 59, 60, 57, 53, 50, 48, 55,
      // 20..29
      61, 63, 66, 68, 70, 73, 75, 73, 70, 68,
      // 30..39
      45, 49, 52, 57, 61, 64, 61, 57, 52, 49,
      // 40..49 (distinct region B far ahead)
      74, 76, 78, 79, 81, 83, 84, 81, 78, 74,
      // 50..59
      50, 54, 57, 62, 66, 69, 66, 62, 57, 54,
    ];
    final timeline = List<ScoreBeatEvent>.generate(midis.length, (i) => noteEv(i, midis[i]));
    final follower = SequenceScoreFollower(timeline, initialIndex: 0);
    var t = DateTime(2026, 1, 1, 12, 0, 0);

    // Match beats 0, 1 normally
    follower.processPlayedEvent(played(midis[0]), nowOverride: t);
    t = t.add(const Duration(seconds: 1));
    follower.processPlayedEvent(played(midis[1]), nowOverride: t);
    expect(follower.currentIndex, 1);

    // Random gibberish notes that don't match anywhere must NOT trigger a false jump
    for (final bogus in [36, 95, 37, 94, 38, 93]) {
      t = t.add(const Duration(seconds: 1));
      follower.processPlayedEvent(played(bogus), nowOverride: t);
    }
    expect(follower.currentIndex, 1);

    // User skips ahead to Region A (beats 10, 11, 12) -> recovers within 3-4 notes!
    for (var i = 10; i <= 13; i++) {
      t = t.add(const Duration(seconds: 1));
      follower.processPlayedEvent(played(midis[i]), nowOverride: t);
    }
    expect(follower.currentIndex, 13);

    // Now user skips WAY ahead to Region B (beats 42..47, distance ~30+ beats) -> recovers!
    for (var i = 42; i <= 47; i++) {
      t = t.add(const Duration(seconds: 1));
      follower.processPlayedEvent(played(midis[i]), nowOverride: t);
    }
    expect(follower.currentIndex, 47);

    // Now user jumps backward to beats 20..25 -> recovers backward cleanly!
    for (var i = 20; i <= 25; i++) {
      t = t.add(const Duration(seconds: 1));
      follower.processPlayedEvent(played(midis[i]), nowOverride: t);
    }
    expect(follower.currentIndex, 25);

    // With limitRecoveryToVisible: true and visibleBounds: (0, 15), off-screen jumps are blocked
    // while on-screen recovery still works!
    final screenFollower = SequenceScoreFollower(timeline, initialIndex: 0);
    t = DateTime(2026, 1, 1, 13, 0, 0);
    screenFollower.processPlayedEvent(
      played(midis[0]),
      nowOverride: t,
      limitRecoveryToVisible: true,
      visibleBounds: (0, 15),
    );
    for (var i = 42; i <= 47; i++) {
      t = t.add(const Duration(seconds: 1));
      screenFollower.processPlayedEvent(
        played(midis[i]),
        nowOverride: t,
        limitRecoveryToVisible: true,
        visibleBounds: (0, 15),
      );
    }
    expect(screenFollower.currentIndex, 0); // off-screen beat 42..47 ignored!

    for (var i = 10; i <= 13; i++) {
      t = t.add(const Duration(seconds: 1));
      screenFollower.processPlayedEvent(
        played(midis[i]),
        nowOverride: t,
        limitRecoveryToVisible: true,
        visibleBounds: (0, 15),
      );
    }
    expect(screenFollower.currentIndex, 13); // on-screen beat 10..13 recovered!
  });

  test('AudioScoreAligner aligns synthesized multi-note PCM16 audio and interpolates smoothly', () {
    const sr = AudioScoreAligner.sampleRate; // 22050
    final noteMidis = [60, 64, 67, 72]; // C4, E4, G4, C5
    final samplesPerNote = (sr * 0.7).round();
    final silenceSamples = (sr * 0.15).round();
    final totalSamples = noteMidis.length * (samplesPerNote + silenceSamples);
    final pcmBytes = Uint8List(totalSamples * 2);
    final bd = ByteData.sublistView(pcmBytes);

    var writeSample = 0;
    for (final midi in noteMidis) {
      final f0 = MidiNoteDetector.midiToHz(midi);
      for (var i = 0; i < samplesPerNote; i++) {
        final t = i / sr;
        final env = i < 400 ? i / 400.0 : 1.0;
        final s = env *
            0.35 *
            (math.sin(2 * math.pi * f0 * t) +
                0.45 * math.sin(2 * math.pi * f0 * 2 * t) +
                0.20 * math.sin(2 * math.pi * f0 * 3 * t));
        bd.setInt16(writeSample * 2, (s * 32767).round().clamp(-32768, 32767), Endian.little);
        writeSample++;
      }
      writeSample += silenceSamples;
    }

    final timeline = List<ScoreBeatEvent>.generate(
      noteMidis.length,
      (i) => ScoreBeatEvent(
        index: i,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: (i + 1) / 5.0,
        nativeX: (i + 1) * 200.0,
        midiNotes: {noteMidis[i]},
        pitchClasses: {noteMidis[i] % 12},
        chromaTemplate: Float64List(12),
      ),
    );

    final durationMs = ((totalSamples * 1000) / sr).round();
    final keyframes = AudioScoreAligner.alignPcmBytesToScore(pcmBytes, timeline, durationMs);
    expect(keyframes.length, greaterThanOrEqualTo(4));
    expect(keyframes.first.timeMs, 0);
    expect(keyframes.last.timeMs, durationMs);
    for (var i = 1; i < keyframes.length; i++) {
      expect(keyframes[i].timeMs, greaterThanOrEqualTo(keyframes[i - 1].timeMs));
      expect(keyframes[i].eventIndex, greaterThanOrEqualTo(keyframes[i - 1].eventIndex));
    }

    // Mid-song fractional event index should lie strictly between start and end
    final midIdx = AudioScoreAligner.fractionalEventIndexAt(keyframes, durationMs ~/ 2);
    expect(midIdx, greaterThan(0.5));
    expect(midIdx, lessThan(3.0));
  });

  testWidgets('DisplaySettingsSheet shows Limit Stuck Recovery to Screen toggle in Horizontal Scroll',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();
    await settings.setHorizontalStaveStrip(true);

    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: DisplaySettingsSheet(settings: settings, showReaderControls: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Horizontal Scroll'), findsOneWidget);
    final limitFinder = find.text('Limit Stuck Recovery to Screen');
    expect(limitFinder, findsOneWidget);
    expect(
      find.ancestor(of: limitFinder, matching: find.byType(SwitchListTile)),
      findsOneWidget,
    );
    expect(
      find.ancestor(of: limitFinder, matching: find.byType(CheckboxListTile)),
      findsNothing,
    );
    expect(settings.limitRecoveryToScreen, isTrue);

    await tester.ensureVisible(limitFinder);
    await tester.pumpAndSettle();
    await tester.tap(limitFinder);
    await tester.pumpAndSettle();
    expect(settings.limitRecoveryToScreen, isFalse);

    await tester.ensureVisible(find.text('Show Detected Notes on Cursor'));
    await tester.pumpAndSettle();
    expect(find.text('Show Detected Notes on Cursor'), findsOneWidget);
    expect(settings.showCursorDetectedNotes, isFalse);
    await tester.tap(find.text('Show Detected Notes on Cursor'));
    await tester.pumpAndSettle();
    expect(settings.showCursorDetectedNotes, isTrue);
  });

  test('AudioScoreAligner tracks steady-tempo notes via live note follower with even bar durations', () {
    const sr = AudioScoreAligner.sampleRate; // 22050
    // Build a 4-measure steady-tempo 4/4 score on 1 page (1 stave, 5 barlines -> 4 measures).
    final barLetters = [
      ['c', 'd', 'e', 'g'], // Bar 0
      ['f', 'e', 'd', 'c'], // Bar 1
      ['g', 'a', 'b', 'c'], // Bar 2
      ['a', 'f', 'd', 'g'], // Bar 3
    ];
    final barMidis = [
      [60, 62, 64, 67],
      [65, 64, 62, 60],
      [67, 69, 71, 72],
      [69, 65, 62, 67],
    ];
    final barXs = [100.0, 400.0, 700.0, 1000.0, 1300.0];
    final barlines = barXs
        .map(
          (x) => CmusicFeature(
            topleft: CmusicPoint(x - 2, 200),
            bottomright: CmusicPoint(x + 2, 420),
            center: CmusicPoint(x, 310),
            type: 'barline',
          ),
        )
        .toList();
    final notes = <CmusicNote>[];
    const beatFracs = [0.10, 0.35, 0.60, 0.85];
    for (var m = 0; m < 4; m++) {
      final lx = barXs[m];
      final rx = barXs[m + 1];
      for (var k = 0; k < 4; k++) {
        final nx = lx + (rx - lx) * beatFracs[k];
        notes.add(
          CmusicNote(
            topleft: CmusicPoint(nx - 8, 280),
            bottomright: CmusicPoint(nx + 8, 300),
            center: CmusicPoint(nx, 290),
            letter: barLetters[m][k],
          ),
        );
      }
    }
    final doc = CmusicDocument(
      formatVersion: 1,
      fileName: 'SteadyTempoTest',
      numPages: 1,
      imageWidths: [1400],
      imageHeights: [1000],
      letterColorsBgr: {},
      typeColorsBgr: {},
      interpretTrebleAsAlto: false,
      interpretBassAsTenor: false,
      pages: [
        CmusicPage(
          index: 0,
          imageEntry: 'page_0.png',
          bwImageEntry: null,
          width: 1400,
          height: 1000,
          barlines: barlines,
          notes: notes,
        ),
      ],
      sourcePath: '/tmp/steady.cmusic',
    );

    final segments = StaveStripFraming.extractAll(doc);
    final timeline = StaveStripFraming.buildScoreTimeline(doc, segments);
    final measures = StaveStripFraming.buildScoreMeasures(doc, segments, timeline);
    expect(measures.length, 4);
    expect(timeline.length, 16);

    // Synthesize 2.0s leading silence + 4 steady 2.0s measures (0.5s per beat) + 1.5s trailing silence.
    final leadSamples = (sr * 2.0).round();
    final beatSamples = (sr * 0.5).round();
    final trailSamples = (sr * 1.5).round();
    final totalSamples = leadSamples + 4 * 4 * beatSamples + trailSamples;
    final pcmBytes = Uint8List(totalSamples * 2);
    final bd = ByteData.sublistView(pcmBytes);

    var writeSample = leadSamples;
    for (var m = 0; m < 4; m++) {
      for (var k = 0; k < 4; k++) {
        final f0 = MidiNoteDetector.midiToHz(barMidis[m][k]);
        for (var i = 0; i < beatSamples; i++) {
          final t = i / sr;
          final env = i < 400 ? (i / 400.0) : math.exp(-3.0 * t);
          final s = 0.45 *
              env *
              (math.sin(2 * math.pi * f0 * t) +
                  0.40 * math.sin(2 * math.pi * f0 * 2 * t) +
                  0.15 * math.sin(2 * math.pi * f0 * 3 * t));
          bd.setInt16(writeSample * 2, (s * 32767).round().clamp(-32768, 32767), Endian.little);
          writeSample++;
        }
      }
    }

    final durationMs = ((totalSamples * 1000) / sr).round();
    final keyframes = AudioScoreAligner.alignPcmBytesToScore(pcmBytes, timeline, durationMs);
    expect(keyframes.length, greaterThanOrEqualTo(4));

    // Leading silence should be respected (first onset near 2.0s, not at 0s)
    final firstOnsetMs = AudioScoreAligner.timeMsForEventIndex(keyframes, 0);
    expect(firstOnsetMs, inInclusiveRange(1750, 2300));

    // Measure durations across barlines (start of bar m -> start of bar m+1) should stay steady (~2.0s)
    final barStartTimes = [
      for (final m in measures)
        AudioScoreAligner.timeMsForEventIndex(keyframes, m.firstEventIndex),
    ];
    for (var m = 0; m < measures.length - 1; m++) {
      final barDurMs = barStartTimes[m + 1] - barStartTimes[m];
      expect(barDurMs, inInclusiveRange(1750, 2250));
    }

    // Playhead interpolation must move monotonically forward across the piece
    double? prevFracX;
    for (var t = firstOnsetMs; t <= barStartTimes.last + 1500; t += 200) {
      final fIdx = AudioScoreAligner.fractionalEventIndexAt(keyframes, t);
      final pos = AudioScoreAligner.stripPositionForFractionalEvent(timeline, fIdx);
      expect(pos, isNotNull);
      if (prevFracX != null) {
        expect(pos!.fracX, greaterThanOrEqualTo(prevFracX - 1e-6));
      }
      prevFracX = pos!.fracX;
    }
  });

  test('AudioScoreAligner detects unrolled repeats, rejects leading/trailing live applause, and handles detuned audio',
      () {
    const sr = AudioScoreAligner.sampleRate; // 22050
    // Build an 80-event non-repeating melodic score (Section A = 0..39, Section B = 40..79)
    final rng = math.Random(42);
    final scoreMidis = List<int>.generate(80, (i) {
      final base = i < 40 ? 60 : 65;
      final pattern = [0, 4, 7, 11, 2, 5, 9, 12, 7, 3, 10, 6];
      return base + pattern[(i * 7 + (i ~/ 4) * 3) % pattern.length];
    });

    final timeline = List<ScoreBeatEvent>.generate(80, (i) {
      final m = scoreMidis[i];
      final pc = m % 12;
      final chroma = Float64List(12);
      chroma[pc] = 1.0;
      return ScoreBeatEvent(
        index: i,
        segmentIndex: i ~/ 20,
        pageIndex: 0,
        segmentFracX: (i % 20) / 20.0,
        nativeX: (i % 20) * 50.0,
        midiNotes: {m},
        pitchClasses: {pc},
        chromaTemplate: chroma,
      );
    });

    // Performance plays: 4s loud broadband applause + Section A (0..39) + REPEAT Section A (0..39)
    // + Section B (40..79) + 5s loud broadband applause, detuned +30 cents sharp!
    final playedEvents = <int>[
      for (var i = 0; i < 40; i++) i,
      for (var i = 0; i < 40; i++) i,
      for (var i = 40; i < 80; i++) i,
    ];
    final leadApplauseSamples = sr * 4;
    final trailApplauseSamples = sr * 5;
    final noteSamples = (sr * 0.45).round(); // 120 events * 0.45s = 54s of music
    final totalSamples =
        leadApplauseSamples + playedEvents.length * noteSamples + trailApplauseSamples;
    final pcmBytes = Uint8List(totalSamples * 2);
    final bd = ByteData.sublistView(pcmBytes);

    // 1. Leading broadband concert applause
    for (var i = 0; i < leadApplauseSamples; i++) {
      final n = (rng.nextDouble() * 2.0 - 1.0) * 0.14;
      bd.setInt16(i * 2, (n * 32767).round().clamp(-32768, 32767), Endian.little);
    }

    // 2. Piano performance detuned +30 cents sharp
    const tuningRatio = 1.01747969; // 2^(0.30/12)
    var writePos = leadApplauseSamples;
    for (final evIdx in playedEvents) {
      final f0 = MidiNoteDetector.midiToHz(scoreMidis[evIdx]) * tuningRatio;
      for (var i = 0; i < noteSamples; i++) {
        final t = i / sr;
        final env = i < 300 ? (i / 300.0) : math.exp(-3.2 * t);
        final s = 0.45 *
            env *
            (math.sin(2 * math.pi * f0 * t) +
                0.45 * math.sin(2 * math.pi * f0 * 2 * t) +
                0.20 * math.sin(2 * math.pi * f0 * 3 * t));
        bd.setInt16(writePos * 2, (s * 32767).round().clamp(-32768, 32767), Endian.little);
        writePos++;
      }
    }

    // 3. Trailing broadband concert applause
    for (var i = 0; i < trailApplauseSamples; i++) {
      final n = (rng.nextDouble() * 2.0 - 1.0) * 0.16;
      bd.setInt16((writePos + i) * 2, (n * 32767).round().clamp(-32768, 32767), Endian.little);
    }

    final durationMs = ((totalSamples * 1000) / sr).round();
    final keyframes = AudioScoreAligner.alignPcmBytesToScore(pcmBytes, timeline, durationMs);
    expect(keyframes.length, greaterThanOrEqualTo(20));

    // Leading 4s applause must hold near event 0 (not drift during applause)
    expect(AudioScoreAligner.eventIndexAt(keyframes, 2000, 80), lessThanOrEqualTo(2));

    // Mid pass 1 (t = 4s + 20 * 0.45s = 13.0s) should be near event 20
    final pass1Mid = AudioScoreAligner.eventIndexAt(keyframes, 13000, 80);
    expect(pass1Mid, inInclusiveRange(15, 25));

    // Repeat jump must be detected between pass 1 (ends at 22s) and pass 2 (22s..40s)
    int backJumps = 0;
    for (var i = 1; i < keyframes.length; i++) {
      if (keyframes[i].eventIndex < keyframes[i - 1].eventIndex - 10) {
        backJumps++;
      }
    }
    expect(backJumps, greaterThanOrEqualTo(1));

    // Mid pass 2 repeat (t = 22s + 20 * 0.45s = 31.0s) should again be near event 20
    final pass2Mid = AudioScoreAligner.eventIndexAt(keyframes, 31000, 80);
    expect(pass2Mid, inInclusiveRange(15, 25));

    // Mid Section B (t = 40s + 20 * 0.45s = 49.0s) should be near event 60
    final secBMid = AudioScoreAligner.eventIndexAt(keyframes, 49000, 80);
    expect(secBMid, inInclusiveRange(55, 65));

    // Trailing applause (last 4s) must hold near the end of the score (event 79)
    expect(AudioScoreAligner.eventIndexAt(keyframes, durationMs - 2000, 80), greaterThanOrEqualTo(75));
  });

  testWidgets('ComposersStoreScreen lists 36 composers, filters cleanly, and opens from LibraryScreen',
      (tester) async {
    expect(kComposerPacks.length, 36);
    expect(kComposerPacks.map((p) => p.id).toSet().length, 36);
    for (final pack in kComposerPacks) {
      expect(pack.productUrl, startsWith('https://cheatmusic.org/'));
    }

    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();

    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: LibraryScreen(settings: settings),
      ),
    );
    await tester.pumpAndSettle();

    // File select screen should not show the color palette button
    expect(find.byIcon(Icons.palette_outlined), findsNothing);
    expect(find.byTooltip('Color Schemes'), findsNothing);

    // Navigate via the app bar 3-dots More Options menu on narrow 320px screen
    expect(find.byTooltip('Composers Store'), findsNothing);
    expect(find.byTooltip('More Options'), findsOneWidget);
    await tester.tap(find.byTooltip('More Options'));
    await tester.pumpAndSettle();
    expect(find.text('Composers Store'), findsWidgets);
    expect(find.text('Open Single File'), findsWidgets);
    expect(find.text('Library Folders'), findsOneWidget);
    expect(find.text('CheatMusic Community'), findsWidgets);
    await tester.tap(find.text('Composers Store').last);
    await tester.pumpAndSettle();

    expect(find.byType(ComposersStoreScreen), findsOneWidget);
    expect(find.text('Composers Store'), findsOneWidget);
    expect(find.text('36 Composer Collections'), findsOneWidget);

    // Verify era grouping/filter chips are removed from Composers Store
    expect(find.widgetWithText(ChoiceChip, 'Baroque'), findsNothing);
    expect(find.widgetWithText(ChoiceChip, 'Classical'), findsNothing);
    expect(find.widgetWithText(ChoiceChip, 'Romantic'), findsNothing);
    expect(find.widgetWithText(ChoiceChip, 'Modern'), findsNothing);

    // Search narrows down to Bach cleanly
    await tester.enterText(find.byType(TextField), 'Bach');
    await tester.pumpAndSettle();
    expect(find.text('Johann Sebastian Bach'), findsOneWidget);
    expect(find.text('Frédéric Chopin'), findsNothing);

    // Clear search restores full ungrouped list
    await tester.tap(find.byIcon(Icons.clear_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Johann Sebastian Bach'), findsOneWidget);

    // Go back to LibraryScreen and verify CheatMusic Community drawer opens from 3-dots menu and links to Composers Store
    Navigator.of(tester.element(find.byType(ComposersStoreScreen))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('More Options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('CheatMusic Community').last);
    await tester.pumpAndSettle();
    expect(find.text('CheatMusic Community'), findsWidgets);
    await tester.tap(find.text('Composers Store').last);
    await tester.pumpAndSettle();
    expect(find.byType(ComposersStoreScreen), findsOneWidget);
  });

  test('AudioSyncService supports increasing and formatting playback speed', () async {
    final svc = AudioSyncService(onScrollFrame: (_, _) {});
    addTearDown(svc.dispose);

    expect(svc.playbackSpeed, 1.0);
    expect(
      AudioSyncService.supportedPlaybackSpeeds,
      containsAll(<double>[1.0, 1.25, 1.5, 2.0]),
    );
    expect(AudioSyncService.formatSpeedLabel(1.0), '1×');
    expect(AudioSyncService.formatSpeedLabel(1.25), '1.25×');
    expect(AudioSyncService.formatSpeedLabel(1.5), '1.5×');
    expect(AudioSyncService.formatSpeedLabel(2.0), '2×');

    await svc.setPlaybackSpeed(1.5);
    expect(svc.playbackSpeed, 1.5);

    await svc.setPlaybackSpeed(5.0);
    expect(svc.playbackSpeed, 3.0);

    await svc.setPlaybackSpeed(0.1);
    expect(svc.playbackSpeed, 0.5);
  });

  testWidgets('DisplaySettingsSheet toggles Show Playhead Cursor and persists setting',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();
    await settings.setHorizontalStaveStrip(true);
    expect(settings.showPlayheadCursor, isTrue);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: DisplaySettingsSheet(settings: settings, showReaderControls: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final cursorTile = find.text('Show Playhead Cursor');
    expect(cursorTile, findsOneWidget);
    await tester.ensureVisible(cursorTile);
    await tester.pumpAndSettle();
    await tester.tap(cursorTile);
    await tester.pumpAndSettle();
    expect(settings.showPlayheadCursor, isFalse);

    final reloaded = AppSettings();
    await reloaded.load();
    expect(reloaded.showPlayheadCursor, isFalse);
  });

  test('MusicFollowService WAV header and AudioSyncService.loadRecordedSession preserve partial sight-read bounds',
      () async {
    // 1. Validate 44-byte RIFF/WAVE PCM16 header
    const pcmBytes = 44100; // 1.0s at 22050 Hz, 16-bit mono
    final header = MusicFollowService.buildWavHeader(pcmDataBytes: pcmBytes);
    expect(header.length, 44);
    expect(String.fromCharCodes(header.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(header.sublist(8, 12)), 'WAVE');
    expect(String.fromCharCodes(header.sublist(12, 16)), 'fmt ');
    expect(String.fromCharCodes(header.sublist(36, 40)), 'data');
    final bd = ByteData.sublistView(header);
    expect(bd.getUint32(4, Endian.little), 36 + pcmBytes);
    expect(bd.getUint16(20, Endian.little), 1); // PCM
    expect(bd.getUint16(22, Endian.little), 1); // mono
    expect(bd.getUint32(24, Endian.little), 22050);
    expect(bd.getUint16(34, Endian.little), 16);
    expect(bd.getUint32(40, Endian.little), pcmBytes);

    // 2. Partial sight-reading session (events 5..12 out of 30) should NOT jump to event 29
    final timeline = List<ScoreBeatEvent>.generate(
      30,
      (i) => ScoreBeatEvent(
        index: i,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: i / 30.0,
        nativeX: i * 40.0,
        midiNotes: {60 + (i % 12)},
        pitchClasses: {i % 12},
        chromaTemplate: Float64List(12),
      ),
    );
    final rec = SightReadingRecording(
      audioPath: '/tmp/fake_sightread.wav',
      durationMs: 8000,
      rawHits: const [
        (0, 5),
        (1200, 6),
        (2200, 7),
        (3300, 8),
        (4400, 9),
        (5500, 10),
        (6500, 12),
      ],
      timelineLength: timeline.length,
      initialEventIndex: 5,
    );

    final svc = AudioSyncService(onScrollFrame: (_, _) {});
    addTearDown(svc.dispose);
    final ok = await svc.loadRecordedSession(
      recording: rec,
      displayName: 'Test Score (Sight-Read)',
      timeline: timeline,
      deleteOnUnload: false,
    );
    expect(ok, isTrue);
    expect(svc.hasAudio, isTrue);
    expect(svc.audioName, 'Test Score (Sight-Read)');
    expect(svc.keyframes.first.eventIndex, 5);
    expect(svc.keyframes.last.eventIndex, 12);
    expect(svc.keyframes.last.timeMs, 8000);
  });

  test('MidiEventAssembler batches simultaneous chord attacks and tracks score cleanly via MusicFollowService',
      () {
    final assembler = MidiEventAssembler();
    var t = DateTime(2026, 1, 1, 12, 0, 0);

    // Strike C3 (48) and E4 (64) 12ms apart -> batched into one chord event
    expect(assembler.handleNote(isNoteOn: true, midiNote: 48, velocity: 90, nowOverride: t), isNull);
    t = t.add(const Duration(milliseconds: 12));
    expect(assembler.handleNote(isNoteOn: true, midiNote: 64, velocity: 95, nowOverride: t), isNull);

    final chordEv = assembler.flushPending();
    expect(chordEv, isNotNull);
    expect(chordEv!.newMidiNotes, {48, 64});
    expect(chordEv.midiNotes, {48, 64});

    // Release E4 while holding C3, then strike G4 (67) -> only G4 is newly struck, C3 remains held
    assembler.handleNote(isNoteOn: false, midiNote: 64, velocity: 0, nowOverride: t);
    t = t.add(const Duration(milliseconds: 300));
    assembler.handleNote(isNoteOn: true, midiNote: 67, velocity: 100, nowOverride: t);
    final nextEv = assembler.flushPending();
    expect(nextEv, isNotNull);
    expect(nextEv!.newMidiNotes, {67});
    expect(nextEv.midiNotes, {48, 67});

    // Wire through MusicFollowService.processMidiNoteMessage against a 3-beat score
    final timeline = [
      ScoreBeatEvent(
        index: 0,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: 0.1,
        nativeX: 100,
        midiNotes: const {48, 64},
        pitchClasses: const {0, 4},
        chromaTemplate: Float64List(12),
      ),
      ScoreBeatEvent(
        index: 1,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: 0.4,
        nativeX: 300,
        midiNotes: const {67},
        pitchClasses: const {7},
        chromaTemplate: Float64List(12),
      ),
      ScoreBeatEvent(
        index: 2,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: 0.7,
        nativeX: 500,
        midiNotes: const {72},
        pitchClasses: const {0},
        chromaTemplate: Float64List(12),
      ),
    ];

    final tracked = <int>[];
    final svc = MusicFollowService(onEventTracked: (ev) => tracked.add(ev.index));
    addTearDown(svc.dispose);
    svc.updateTimeline(timeline, initialIndex: 0);

    var mt = DateTime(2026, 1, 1, 13, 0, 0);
    svc.processMidiNoteMessage(isNoteOn: true, midiNote: 48, nowOverride: mt);
    svc.processMidiNoteMessage(
      isNoteOn: true,
      midiNote: 64,
      nowOverride: mt.add(const Duration(milliseconds: 10)),
      flushImmediately: true,
    );
    expect(svc.currentEventIndex, 0);

    mt = mt.add(const Duration(milliseconds: 400));
    svc.processMidiNoteMessage(
      isNoteOn: true,
      midiNote: 67,
      nowOverride: mt,
      flushImmediately: true,
    );
    expect(svc.currentEventIndex, 1);

    mt = mt.add(const Duration(milliseconds: 400));
    svc.processMidiNoteMessage(
      isNoteOn: true,
      midiNote: 72,
      nowOverride: mt,
      flushImmediately: true,
    );
    expect(svc.currentEventIndex, 2);
    expect(tracked, [0, 1, 2]);
  });

  test('LibraryService.extractZipBundle unpacks .cmusic and .pdf safely and blocks Zip Slip & junk',
      () async {
    final tempDir = await Directory.systemTemp.createTemp('cheatmusic_zip_test_');
    addTearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    final archive = Archive()
      ..addFile(ArchiveFile('Bach Pack/Invention 1.cmusic', 4, [1, 2, 3, 4]))
      ..addFile(ArchiveFile('Bach Pack/Sub/Sonata.pdf', 3, [5, 6, 7]))
      ..addFile(ArchiveFile('__MACOSX/._Invention 1.cmusic', 2, [9, 9]))
      ..addFile(ArchiveFile('.DS_Store', 2, [8, 8]))
      ..addFile(ArchiveFile('../../evil.cmusic', 2, [6, 6]))
      ..addFile(ArchiveFile('Bach Pack/README.txt', 5, utf8.encode('hello')));

    final zipBytes = ZipEncoder().encode(archive);
    final zipFile = File('${tempDir.path}/Bach Pack.zip');
    await zipFile.writeAsBytes(zipBytes);

    final destRoot = Directory('${tempDir.path}/library');
    await destRoot.create();

    final res = await LibraryService.extractZipBundle(
      zipPath: zipFile.path,
      destinationRoot: destRoot.path,
    );

    expect(res.cmusicCount, 1);
    expect(res.pdfCount, 1);
    expect(res.totalCount, 2);
    expect(await File('${res.targetDirectory}/Invention 1.cmusic').exists(), isTrue);
    expect(await File('${res.targetDirectory}/Sub/Sonata.pdf').exists(), isTrue);
    expect(await File('${tempDir.path}/evil.cmusic').exists(), isFalse);
  });

  test('Bundled starter .cmusic scores install cleanly and open with valid pages and notes',
      () async {
    expect(StarterScoresService.starterAssetPaths.length, 8);
    for (final assetPath in StarterScoresService.starterAssetPaths) {
      final f = File(assetPath);
      expect(await f.exists(), isTrue, reason: 'Missing bundled starter asset: $assetPath');
      final session = await CmusicArchiveSession.open(f.path);
      expect(session.document.pages, isNotEmpty);
      final totalNotes =
          session.document.pages.fold<int>(0, (sum, p) => sum + (p.notes?.length ?? 0));
      expect(totalNotes, greaterThan(50));
    }
  });

  test('ComposerCatalogService fetches remote JSON, caches locally, and falls back when offline',
      () async {
    SharedPreferences.setMockInitialValues({});

    final remotePayload = jsonEncode({
      'updatedAt': '2026-12-22',
      'composers': [
        {
          'id': 'bach',
          'name': 'Johann Sebastian Bach',
          'era': 'baroque',
          'summary': 'Complete keyboard works (.cmusic)',
          'productUrl': 'https://cheatmusic.org/products/bach-complete',
          'workCount': 142,
          'priceLabel': '\$19',
          'badge': 'Popular',
        },
        {
          'id': 'bad-entry',
          'name': 'Invalid Non-HTTPS',
          'era': 'classical',
          'productUrl': 'http://insecure.example.com/nope',
        },
      ],
    });

    final okClient = MockClient((_) async => http.Response(remotePayload, 200));
    final service = ComposerCatalogService(httpClient: okClient);

    final fetched = await service.fetchRemote();
    expect(fetched.source, ComposerCatalogSource.remote);
    expect(fetched.updatedAt, '2026-12-22');
    expect(fetched.packs.length, 1);
    expect(fetched.packs.first.id, 'bach');
    expect(fetched.packs.first.workCount, 142);
    expect(fetched.packs.first.priceLabel, '\$19');
    expect(fetched.packs.first.badge, 'Popular');

    // Offline client should now serve the cached remote catalog instead of failing
    final offlineClient = MockClient((_) async => throw const SocketException('offline'));
    final offlineService = ComposerCatalogService(httpClient: offlineClient);
    final cached = await offlineService.fetchRemote();
    expect(cached.source, ComposerCatalogSource.cached);
    expect(cached.packs.length, 1);
    expect(cached.packs.first.productUrl, 'https://cheatmusic.org/products/bach-complete');
  });

  test('ComposerCatalogService parses Cloudflare Worker /api/catalog Collection items cleanly',
      () async {
    SharedPreferences.setMockInitialValues({});
    expect(
      ComposerCatalogService.defaultCatalogUrl,
      'https://cheatmusic-r2-downloads.cheatmusic-r2-downloads-worker.workers.dev/api/catalog',
    );

    final workerJson = jsonEncode({
      'ok': true,
      'count': 4,
      'generatedAt': '2026-12-25T13:55:00.000Z',
      'currencyCode': 'USD',
      'products': [
        {
          'id': '1001',
          'gid': 'gid://shopify/Product/1001',
          'handle': 'chopin-collection',
          'title': 'Frédéric Chopin Collection',
          'url': 'https://cheatmusic.org/products/chopin-collection',
          'productType': 'Sheet Music',
          'vendor': 'CheatMusic',
          'tags': ['Piano'],
          'updatedAt': '2026-12-20T10:00:00Z',
          'description': '120 pieces · 1,450 pages total. All Nocturnes & Études.',
          'pageCount': 1450,
          'price': '14.99',
          'compareAtPrice': '24.99',
          'currencyCode': 'USD',
          'availableForSale': true,
          'featuredImage': {
            'url': 'https://cdn.shopify.com/s/files/1/chopin-cover.jpg',
            'altText': 'Chopin',
            'width': 800,
            'height': 800,
          },
          'images': [
            {'url': 'https://cdn.shopify.com/s/files/1/chopin-cover.jpg'},
          ],
          'variants': [
            {
              'id': '9001',
              'price': '14.99',
              'compareAtPrice': '24.99',
              'availableForSale': true,
            },
          ],
        },
        {
          'id': '1002',
          'gid': 'gid://shopify/Product/1002',
          'handle': 'bach-collection',
          'title': 'Bach Complete Collection',
          'url': 'https://cheatmusic.org/products/bach-collection',
          'tags': ['Baroque'],
          'updatedAt': '2026-12-21T10:00:00Z',
          'description': 'Includes 48 pieces across 612 pages of colored sheet music.',
          'pageCount': 612,
          'price': '0.00',
          'compareAtPrice': '15.00',
          'currencyCode': 'USD',
          'availableForSale': true,
          'featuredImage': null,
          'images': [
            {'url': 'https://cdn.shopify.com/s/files/1/bach-cover.jpg'},
          ],
          'variants': [
            {'id': '9002', 'price': '0.00', 'compareAtPrice': '15.00'},
          ],
        },
        {
          'id': '1003',
          'handle': 'custom-conversion',
          'title': 'Custom Conversion',
          'url': 'https://cheatmusic.org/products/custom-conversion',
          'description': 'Convert your own PDF',
          'pageCount': null,
          'price': '3.00',
          'compareAtPrice': null,
        },
        {
          'id': '1004',
          'handle': 'chords',
          'title': 'All Chords',
          'url': 'https://cheatmusic.org/products/chords',
          'description': '',
          'pageCount': null,
          'price': '0.00',
          'compareAtPrice': null,
        },
      ],
    });

    final client = MockClient((req) async {
      expect(
        req.url.toString(),
        'https://cheatmusic-r2-downloads.cheatmusic-r2-downloads-worker.workers.dev/api/catalog',
      );
      return http.Response(
        workerJson,
        200,
        headers: const {'etag': '"cat-v1"'},
      );
    });
    final service = ComposerCatalogService(httpClient: client);
    final res = await service.fetchRemote();

    expect(res.source, ComposerCatalogSource.remote);
    expect(res.updatedAt, '2026-12-25T13:55:00.000Z');
    // Only products containing "Collection" are included, sorted alphabetically
    expect(res.packs.length, 2);

    expect(res.packs[0].id, 'bach-collection');
    expect(res.packs[0].era, ComposerEra.baroque);
    expect(res.packs[0].imageUrl, 'https://cdn.shopify.com/s/files/1/bach-cover.jpg');
    expect(res.packs[0].workCount, 48);
    expect(res.packs[0].pageCount, 612);
    expect(res.packs[0].summary, '48 pieces • 612 pages');
    expect(res.packs[0].priceLabel, 'Free');
    expect(res.packs[0].badge, 'Sale');
    expect(res.packs[0].productUrl, 'https://cheatmusic.org/products/bach-collection');

    expect(res.packs[1].id, 'chopin-collection');
    expect(res.packs[1].era, ComposerEra.romantic);
    expect(res.packs[1].imageUrl, 'https://cdn.shopify.com/s/files/1/chopin-cover.jpg');
    expect(res.packs[1].workCount, 120);
    expect(res.packs[1].pageCount, 1450);
    expect(res.packs[1].summary, '120 pieces • 1,450 pages');
    expect(res.packs[1].priceLabel, '\$14.99');
    expect(res.packs[1].badge, 'Sale');
  });

  test('ComposerCatalogService caches for 5 minutes, sends If-None-Match ETag, handles 304, and fetches single product',
      () async {
    SharedPreferences.setMockInitialValues({});

    var fakeNow = DateTime.utc(2026, 12, 25, 14, 0, 0);
    var requestCount = 0;
    String? lastIfNoneMatch;

    final catalogJson = jsonEncode({
      'ok': true,
      'count': 1,
      'generatedAt': '2026-12-25T14:00:00.000Z',
      'currencyCode': 'USD',
      'products': [
        {
          'id': '123',
          'handle': 'bach-collection',
          'title': 'Bach Collection',
          'url': 'https://cheatmusic.org/products/bach-collection',
          'description': '188 pieces · 1,200 pages total',
          'pageCount': 1200,
          'price': '0.00',
          'compareAtPrice': '15.00',
          'featuredImage': {'url': 'https://cdn.shopify.com/s/files/1/bach.jpg'},
        },
      ],
    });

    final singleProductJson = jsonEncode({
      'ok': true,
      'generatedAt': '2026-12-25T14:00:00.000Z',
      'product': {
        'id': '123',
        'handle': 'bach-collection',
        'title': 'Bach Collection',
        'url': 'https://cheatmusic.org/products/bach-collection',
        'description': '188 pieces · 1,200 pages total',
        'pageCount': 1200,
        'price': '0.00',
        'compareAtPrice': '15.00',
        'featuredImage': {'url': 'https://cdn.shopify.com/s/files/1/bach.jpg'},
      },
    });

    final client = MockClient((req) async {
      if (req.url.queryParameters['handle'] == 'bach-collection') {
        return http.Response(singleProductJson, 200);
      }
      if (req.url.queryParameters['handle'] == 'missing-product') {
        return http.Response('{"ok":false,"error":"Product not found"}', 404);
      }
      requestCount++;
      lastIfNoneMatch = req.headers['If-None-Match'];
      if (lastIfNoneMatch == '"cat-etag-1"') {
        return http.Response('', 304, headers: const {'etag': '"cat-etag-1"'});
      }
      return http.Response(catalogJson, 200, headers: const {'etag': '"cat-etag-1"'});
    });

    final service = ComposerCatalogService(
      httpClient: client,
      now: () => fakeNow,
    );

    // 1. Initial fetch -> HTTP 200, stores ETag + timestamp
    final first = await service.fetchRemote();
    expect(first.source, ComposerCatalogSource.remote);
    expect(first.packs.length, 1);
    expect(requestCount, 1);
    expect(lastIfNoneMatch, isNull);

    // 2. Within 5 minutes (2 min later) -> served from local cache with zero network requests
    fakeNow = fakeNow.add(const Duration(minutes: 2));
    final cachedWithinTtl = await service.fetchRemote();
    expect(cachedWithinTtl.source, ComposerCatalogSource.cached);
    expect(cachedWithinTtl.packs.first.id, 'bach-collection');
    expect(requestCount, 1);

    // 3. After 5 minutes (6 min total) -> sends If-None-Match and handles HTTP 304 Not Modified
    fakeNow = fakeNow.add(const Duration(minutes: 4));
    final revalidated = await service.fetchRemote();
    expect(revalidated.source, ComposerCatalogSource.remote);
    expect(revalidated.packs.length, 1);
    expect(requestCount, 2);
    expect(lastIfNoneMatch, '"cat-etag-1"');

    // 4. Single-product endpoint: 200 & 404
    final single = await service.fetchProduct('bach-collection');
    expect(single, isNotNull);
    expect(single!.pageCount, 1200);
    expect(single.workCount, 188);
    expect(await service.fetchProduct('missing-product'), isNull);
  });

  testWidgets('Switching between Horizontal and Vertical scroll preserves stave position instead of resetting to page start',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();
    await settings.setHorizontalStaveStrip(true);

    tester.view.physicalSize = const Size(900, 480);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const bachPath =
        'assets/starter_scores/Bach Minuet in G major, BWV Anh. 114.cmusic';
    expect(File(bachPath).existsSync(), isTrue);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: CmusicReaderScreen(filePath: bachPath, settings: settings),
      ),
    );

    // Wait for async document open + horizontal strip mount
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
      if (find.byType(HorizontalStaveStripViewport).evaluate().isNotEmpty) break;
    }
    expect(find.byType(HorizontalStaveStripViewport), findsOneWidget);

    final stripState = tester.state<HorizontalStaveStripViewportState>(
      find.byType(HorizontalStaveStripViewport),
    );
    final segments = stripState.widget.segments;
    expect(segments.length, greaterThanOrEqualTo(4));

    // Move to a mid-page stave (stave index 3, not stave 0 and not start of page!)
    final targetSegIdx = segments.length > 5 ? 4 : segments.length - 1;
    final targetSeg = segments[targetSegIdx];
    stripState.scrollToPosition(
      StripPosition(segmentIndex: targetSegIdx, fracX: 0.45),
      animate: false,
    );
    await tester.pump();

    // Switch Horizontal -> Vertical scroll
    await settings.setHorizontalStaveStrip(false);
    await tester.pumpAndSettle();

    expect(find.byType(ContinuousSheetViewport), findsOneWidget);
    final vertState = tester.state<ContinuousSheetViewportState>(
      find.byType(ContinuousSheetViewport),
    );
    final vertAnchor = vertState.getCurrentVerticalAnchor(viewportFracY: 0.40);
    expect(vertAnchor, isNotNull);
    expect(vertAnchor!.$1, targetSeg.pageIndex);
    final expectedCenterY = (targetSeg.coreTopY + targetSeg.coreBottomY) * 0.5;
    // Anchor must be close to the stave center (not reset to 0 / top of page!)
    expect((vertAnchor.$2 - expectedCenterY).abs(), lessThan(260.0));

    // Switch Vertical -> Horizontal scroll: must preserve the exact same stave (and mid-stave fracX!)
    await settings.setHorizontalStaveStrip(true);
    await tester.pumpAndSettle();

    expect(find.byType(HorizontalStaveStripViewport), findsOneWidget);
    final restoredStrip = tester.state<HorizontalStaveStripViewportState>(
      find.byType(HorizontalStaveStripViewport),
    );
    final restoredPos = restoredStrip.getCurrentPlayheadPosition();
    expect(restoredPos.segmentIndex, targetSegIdx);
    expect(restoredPos.fracX, closeTo(0.45, 0.08));
  });

  testWidgets('Vertical scroll enables Mic Follow in landscape and hides it in portrait',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();
    await settings.setHorizontalStaveStrip(false);
    await settings.setContinuousScroll(true);

    const bachPath =
        'assets/starter_scores/Bach Minuet in G major, BWV Anh. 114.cmusic';

    // Portrait: Mic Follow chip should NOT clutter vertical scroll bar
    tester.view.physicalSize = const Size(400, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: CmusicReaderScreen(filePath: bachPath, settings: settings),
      ),
    );
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
      if (find.byType(ContinuousSheetViewport).evaluate().isNotEmpty) break;
    }
    expect(find.byType(ContinuousSheetViewport), findsOneWidget);
    expect(find.text('Mic Follow'), findsNothing);

    // Rotate to Landscape: Mic Follow chip MUST appear in vertical scroll mode!
    tester.view.physicalSize = const Size(920, 480);
    await tester.pumpAndSettle();
    expect(find.text('Mic Follow'), findsOneWidget);

    // Verify vertical viewport visible bounds and closest-event lookup work cleanly
    final vertState = tester.state<ContinuousSheetViewportState>(
      find.byType(ContinuousSheetViewport),
    );
    final bounds = vertState.getVisibleEventBounds();
    expect(bounds, isNotNull);
    expect(bounds!.$2, greaterThan(bounds.$1));
    expect(vertState.findClosestEventAtViewport(), inInclusiveRange(bounds.$1, bounds.$2));
  });

  testWidgets('MicFollowDiagnosticExporter auto-detects jumps, builds valid .zip, and diagnostic UI renders cleanly',
      (tester) async {
    final timeline = List<ScoreBeatEvent>.generate(
      80,
      (i) => ScoreBeatEvent(
        index: i,
        segmentIndex: i ~/ 10,
        pageIndex: i ~/ 40,
        segmentFracX: (i % 10) / 10.0,
        nativeX: 100.0 + (i % 10) * 100.0,
        midiNotes: {60 + (i % 12)},
        pitchClasses: {i % 12},
        chromaTemplate: Float64List(12),
      ),
    );

    final trace = <MicDiagnosticTraceEntry>[
      const MicDiagnosticTraceEntry(
        timeMs: 1000,
        type: 'detected',
        newMidiNotes: [60],
        allMidiNotes: [60],
        label: 'C4',
        rms: 0.08,
        maxMag: 120.5,
        prevEventIndex: 0,
        nextEventIndex: 1,
        delta: 1,
        bestCandidateIndex: 1,
        bestCandidateSim: 2.2,
        currentIndexSim: -1.1,
        nextIndexSim: 2.2,
      ),
      // Big forward jump (+32 beats)
      const MicDiagnosticTraceEntry(
        timeMs: 4200,
        type: 'detected',
        newMidiNotes: [64],
        allMidiNotes: [64],
        label: 'E4',
        rms: 0.11,
        maxMag: 145.0,
        prevEventIndex: 10,
        nextEventIndex: 42,
        delta: 32,
        bestCandidateIndex: 42,
        bestCandidateSim: 1.9,
        currentIndexSim: -1.1,
        nextIndexSim: -1.1,
        didRelocalize: true,
        pageIndex: 1,
        segmentIndex: 4,
      ),
      // User scrolled back manually to rescue cursor
      const MicDiagnosticTraceEntry(
        timeMs: 5600,
        type: 'manual_sync',
        prevEventIndex: 42,
        nextEventIndex: 11,
        delta: -31,
        pageIndex: 0,
        segmentIndex: 1,
      ),
      // Big backward jump (-8 beats) without a nearby user flag
      const MicDiagnosticTraceEntry(
        timeMs: 9100,
        type: 'detected',
        newMidiNotes: [62],
        allMidiNotes: [62],
        label: 'D4',
        prevEventIndex: 18,
        nextEventIndex: 10,
        delta: -8,
        pageIndex: 0,
        segmentIndex: 1,
      ),
    ];

    // User tapped Flag Jump 1.2s after the +32 jump
    final userFlags = <MicFollowErrorMarker>[
      const MicFollowErrorMarker(
        id: 'user_5400_1',
        timeMs: 5400,
        eventIndex: 42,
        pageIndex: 1,
        segmentIndex: 4,
        heardLabel: 'E4',
        autoDetected: false,
        issueType: MicFollowIssueTypes.jumpedAhead,
        note: 'Still on bar 3, page 1',
      ),
    ];

    final merged = MicFollowDiagnosticExporter.mergeWithAutoDetectedJumps(
      userMarkers: userFlags,
      trace: trace,
      timeline: timeline,
    );
    // Should merge user flag with the +32 jump (2 markers total, not 3)
    expect(merged.length, 2);
    expect(merged[0].autoDetected, isFalse);
    expect(merged[0].fromEventIndex, 10);
    expect(merged[0].delta, 32);
    expect(merged[1].autoDetected, isTrue);
    expect(merged[1].issueType, MicFollowIssueTypes.jumpedBack);
    expect(merged[1].delta, -8);

    // Build and inspect the .zip bundle
    late Directory tempDir;
    late File zipFile;
    await tester.runAsync(() async {
      tempDir = await Directory.systemTemp.createTemp('mic_diag_test_');
      final wavFile = File('${tempDir.path}/audio.wav');
      final pcm = Uint8List(4410); // 100 ms of PCM16
      final wavBytes = Uint8List(44 + pcm.length)
        ..setRange(0, 44, MusicFollowService.buildWavHeader(pcmDataBytes: pcm.length))
        ..setRange(44, 44 + pcm.length, pcm);
      await wavFile.writeAsBytes(wavBytes);

      final session = MicFollowDiagnosticSession(
        audioPath: wavFile.path,
        durationMs: 12000,
        scoreFileName: 'Bach Invention 1',
        readerMode: 'vertical_scroll_landscape',
        orientation: 'landscape',
        limitRecoveryToScreen: false,
        initialEventIndex: 0,
        timeline: timeline,
        trace: trace,
        markers: merged,
        sessionNotes: 'Upright piano, phone on music stand',
      );
      zipFile = await MicFollowDiagnosticExporter.buildDiagnosticZip(
        session,
        outputZipPath: '${tempDir.path}/report.zip',
      );

      final decoded = ZipDecoder().decodeBytes(await zipFile.readAsBytes());
      final names = decoded.map((f) => f.name).toSet();
      expect(names, containsAll(<String>['summary.txt', 'session.json', 'audio.wav']));

      final summaryText = utf8.decode(
        decoded.firstWhere((f) => f.name == 'summary.txt').content as List<int>,
      );
      expect(summaryText, contains('Bach Invention 1'));
      expect(summaryText, contains('Upright piano'));
      expect(summaryText, contains('Still on bar 3, page 1'));
      expect(summaryText, contains('Manual Scroll Rescues'));

      final jsonMap = jsonDecode(
        utf8.decode(decoded.firstWhere((f) => f.name == 'session.json').content as List<int>),
      ) as Map<String, dynamic>;
      expect(jsonMap['schemaVersion'], 1);
      expect(jsonMap['readerMode'], 'vertical_scroll_landscape');
      expect((jsonMap['scoreTimeline'] as List).length, 80);
      expect((jsonMap['trace'] as List).length, 4);
      expect((jsonMap['errorMarkers'] as List).length, 2);

      final extractedWav = decoded.firstWhere((f) => f.name == 'audio.wav').content as List<int>;
      expect(extractedWav.length, wavBytes.length);
    });
    addTearDown(() => tester.runAsync(() => tempDir.delete(recursive: true)));

    // Verify SightReadRecordBar Flag Jump button + MicFollowDiagnosticSheet UI without overflow
    int flags = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: StatefulBuilder(
          builder: (ctx, setState) => Scaffold(
            body: Column(
              children: [
                SightReadRecordBar(
                  recordingDurationMs: 12000,
                  flaggedErrorCount: flags,
                  showBoxes: false,
                  showCursor: true,
                  onStopAndSave: () {},
                  onFlagError: () => setState(() => flags++),
                  onToggleBoxes: (_) {},
                  onToggleCursor: (_) {},
                ),
                Expanded(
                  child: MicFollowDiagnosticSheet(
                    recording: SightReadingRecording(
                      audioPath: '${tempDir.path}/audio.wav',
                      durationMs: 12000,
                      rawHits: const [(0, 0), (4200, 42)],
                      timelineLength: timeline.length,
                      initialEventIndex: 0,
                      diagnosticTrace: trace,
                      flaggedMarkers: userFlags,
                    ),
                    scoreFileName: 'Bach Invention 1',
                    readerMode: 'vertical_scroll_landscape',
                    orientation: 'landscape',
                    limitRecoveryToScreen: false,
                    timeline: timeline,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Flag Jump'), findsOneWidget);
    await tester.tap(find.text('Flag Jump'));
    await tester.pump();
    expect(find.text('Flag Jump (1)'), findsOneWidget);
    expect(find.text('Mic Follow Session Report'), findsOneWidget);
    expect(find.text('Save & Share Report (.zip)'), findsOneWidget);
  });

  test('MidiNoteDetector rejects broadband thumps and SequenceScoreFollower stays anchored during sight-reading mistakes without ping-ponging',
      () {
    // 1. Broadband noise / hammer thump (low spectral tonality) must not emit bogus chord events.
    final detector = MidiNoteDetector();
    final rng = math.Random(42);
    int bogusEvents = 0;
    for (var frame = 0; frame < 12; frame++) {
      final noise = List<double>.generate(1024, (_) => (rng.nextDouble() * 2.0 - 1.0) * 0.08);
      if (detector.pushSamples(noise) != null) {
        bogusEvents++;
      }
    }
    expect(bogusEvents, 0);

    // 2. Identical repeated bars (e.g. Chopin Mazurka): re-trying notes of bar 1 or hitting wrong
    //    notes while searching must keep the cursor anchored in bar 1 instead of jumping to bar 2.
    ScoreBeatEvent chordEv(int idx, Set<int> midis) => ScoreBeatEvent(
          index: idx,
          segmentIndex: idx ~/ 8,
          pageIndex: 0,
          segmentFracX: (idx % 8) / 8.0,
          nativeX: 100.0 + (idx % 8) * 90.0,
          midiNotes: midis,
          pitchClasses: midis.map((m) => m % 12).toSet(),
          chromaTemplate: Float64List(12),
        );
    DetectedPlayedEvent struck(Set<int> midis) => DetectedPlayedEvent(
          midiNotes: midis,
          newMidiNotes: midis,
          pitchClasses: midis.map((m) => m % 12).toSet(),
          label: midis.map(DetectedPlayedEvent.midiToName).join(' '),
        );

    final repeatedTimeline = <ScoreBeatEvent>[
      // Bar 1 (beats 0..3)
      chordEv(0, {50, 57, 65}),
      chordEv(1, {74}),
      chordEv(2, {73}),
      chordEv(3, {50, 57, 71}),
      // Identical Bar 2 (beats 4..7)
      chordEv(4, {50, 57, 65}),
      chordEv(5, {74}),
      chordEv(6, {73}),
      chordEv(7, {50, 57, 71}),
      // Distinct Bar 3 (beats 8..11)
      chordEv(8, {45, 57, 64}),
      chordEv(9, {68}),
      chordEv(10, {69}),
      chordEv(11, {76}),
    ];

    final follower = SequenceScoreFollower(repeatedTimeline, initialIndex: 0);
    var t = DateTime(2026, 1, 1, 12, 0, 0);

    // Match beat 0, then fumble with wrong notes and re-strike beat 0's D3 (50) — must stay on beat 0!
    follower.processPlayedEvent(struck({50, 57}), nowOverride: t);
    expect(follower.currentIndex, 0);
    for (final fumble in [{46}, {54}, {55, 57}, {50}]) {
      t = t.add(const Duration(milliseconds: 350));
      follower.processPlayedEvent(
        struck(fumble),
        nowOverride: t,
        limitRecoveryToVisible: true,
        visibleBounds: (0, 11),
      );
      expect(follower.currentIndex, 0);
    }

    // Now pianist skips cleanly past bar 1 & bar 2 and plays distinct Bar 3 (beats 8, 9, 10, 11).
    // Cursor should catch up cleanly and never ping-pong back.
    for (final notes in [{45, 57, 64}, {68}, {69}, {76}]) {
      t = t.add(const Duration(milliseconds: 400));
      follower.processPlayedEvent(
        struck(notes),
        nowOverride: t,
        limitRecoveryToVisible: true,
        visibleBounds: (0, 11),
      );
    }
    expect(follower.currentIndex, 11);
  });

  test('SequenceScoreFollower tracks sub-C2 bass harmonics and holds on post-pause +2 fumble notes', () {
    ScoreBeatEvent beat(int idx, Set<int> midis) => ScoreBeatEvent(
          index: idx,
          segmentIndex: 0,
          pageIndex: 0,
          segmentFracX: idx / 10.0,
          nativeX: idx * 25.0,
          midiNotes: midis,
          pitchClasses: midis.map((m) => m % 12).toSet(),
          chromaTemplate: Float64List(12),
        );

    DetectedPlayedEvent struck(Set<int> midis) => DetectedPlayedEvent(
          midiNotes: midis,
          newMidiNotes: midis,
          pitchClasses: midis.map((m) => m % 12).toSet(),
          label: midis.map(DetectedPlayedEvent.midiToName).join(' '),
        );

    // 1. Sub-C2 bass passage (e.g. Grieg / Satie): B1(35) -> F#1(30) -> A1(33) -> B0(23)
    //    observed via their 2nd/4th harmonics (47, 42, 45, 47) above MidiNoteDetector.minMidi (36).
    final bassTimeline = [
      beat(0, {54, 66}),
      beat(1, {23, 35}), // B0 + B1 -> 2nd harmonic 47
      beat(2, {30}),     // F#1 -> 2nd harmonic 42
      beat(3, {33}),     // A1 -> 2nd harmonic 45
      beat(4, {26}),     // D1 -> 4th harmonic 50
    ];
    final bassFollower = SequenceScoreFollower(bassTimeline, initialIndex: 0);
    var t = DateTime(2026, 1, 1, 12, 0, 0);
    for (final obs in [{54, 66}, {47}, {42}, {45}, {50}]) {
      t = t.add(const Duration(milliseconds: 400));
      bassFollower.processPlayedEvent(struck(obs), nowOverride: t);
    }
    expect(bassFollower.currentIndex, 4);

    // 2. Post-pause single fumble note accidentally matching cur + 2 must NOT skip ahead.
    final fumbleTimeline = [
      beat(0, {60, 64, 67}),
      beat(1, {52, 59, 64, 68, 76}),
      beat(2, {69}), // single pitch A4 two beats ahead of beat 0
      beat(3, {71}),
    ];
    final fumbleFollower = SequenceScoreFollower(fumbleTimeline, initialIndex: 0);
    var t2 = DateTime(2026, 1, 1, 12, 0, 0);
    fumbleFollower.processPlayedEvent(struck({60, 64, 67}), nowOverride: t2);
    expect(fumbleFollower.currentIndex, 0);

    // User pauses 1.4 seconds while reading beat 1, then hits wrong note 69 (which happens to be beat 2).
    t2 = t2.add(const Duration(milliseconds: 1400));
    fumbleFollower.processPlayedEvent(struck({69}), nowOverride: t2);
    expect(fumbleFollower.currentIndex, 0);

    // 3. Repeated theme off-screen: when limitRecoveryToVisible is true, earlier off-screen
    //    belief paths must be pruned so they can NEVER teleport the cursor back to an earlier page.
    final theme = [60, 64, 67, 72, 71, 67, 64, 62];
    final repeatedScore = <ScoreBeatEvent>[
      for (var i = 0; i < 8; i++) beat(i, {theme[i]}),
      for (var i = 8; i < 38; i++) beat(i, {48 + (i % 7)}),
      for (var i = 38; i < 46; i++) beat(i, {theme[i - 38]}),
    ];
    final visFollower = SequenceScoreFollower(repeatedScore, initialIndex: 0);
    var t3 = DateTime(2026, 1, 1, 12, 0, 0);
    // Play through opening theme (0..7) so beats 0..7 had strong belief, then sync to later section (38).
    for (var i = 0; i < 8; i++) {
      t3 = t3.add(const Duration(milliseconds: 300));
      visFollower.processPlayedEvent(
        struck({theme[i]}),
        nowOverride: t3,
        limitRecoveryToVisible: true,
        visibleBounds: (0, 20),
      );
    }
    // Advance manually or play to beat 38; play the repeating theme with visibleBounds (30, 45).
    for (var i = 8; i < 38; i++) {
      t3 = t3.add(const Duration(milliseconds: 250));
      visFollower.processPlayedEvent(
        struck({48 + (i % 7)}),
        nowOverride: t3,
        limitRecoveryToVisible: true,
        visibleBounds: (math.max(0, visFollower.currentIndex - 10), math.min(45, visFollower.currentIndex + 15)),
      );
    }
    expect(visFollower.currentIndex, greaterThanOrEqualTo(35));
    // Replaying the theme on page 2 must stay inside visibleBounds and NEVER jump back to beats 0..7!
    for (var i = 0; i < 8; i++) {
      t3 = t3.add(const Duration(milliseconds: 300));
      visFollower.processPlayedEvent(
        struck({theme[i]}),
        nowOverride: t3,
        limitRecoveryToVisible: true,
        visibleBounds: (30, 45),
      );
      expect(visFollower.currentIndex, greaterThanOrEqualTo(30));
    }
  });

  testWidgets(
      'SightReadRecordBar and AudioSyncOverlayBar render transparent overlays when recording or playing without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    bool showCursorNotes = false;
    bool recHidden = false;
    bool audioHidden = false;
    final audioSvc = _FakeAudioSyncService(isPlayingNow: true);
    addTearDown(audioSvc.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: StatefulBuilder(
          builder: (ctx, setState) => Scaffold(
            body: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!recHidden)
                  SightReadRecordBar(
                    recordingDurationMs: 42000,
                    flaggedErrorCount: 1,
                    showBoxes: true,
                    showCursor: true,
                    showCursorNotes: showCursorNotes,
                    onStopAndSave: () {},
                    onFlagError: () {},
                    onHide: () => setState(() => recHidden = true),
                    onToggleBoxes: (_) {},
                    onToggleCursor: (_) {},
                    onToggleCursorNotes: (v) => setState(() => showCursorNotes = v),
                  ),
                if (!audioHidden)
                  AudioSyncOverlayBar(
                    service: audioSvc,
                    showBoxes: false,
                    showCursor: true,
                    onToggleBoxes: (_) {},
                    onToggleCursor: (_) {},
                    onTogglePlayPause: () =>
                        setState(() => audioSvc.isPlayingNow = !audioSvc.isPlayingNow),
                    onSeek: (_) {},
                    onSelectSpeed: (_) {},
                    onExportVideo: () {},
                    onPickAudio: () {},
                    onHide: () => setState(() => audioHidden = true),
                    onClose: () {},
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify SightReadRecordBar outer container is transparent and Notes toggle works
    final recOuter = tester.widget<Container>(
      find.descendant(of: find.byType(SightReadRecordBar), matching: find.byType(Container)).first,
    );
    expect((recOuter.decoration as BoxDecoration).color, Colors.transparent);
    expect(find.text('Notes'), findsOneWidget);
    await tester.ensureVisible(find.text('Notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    expect(showCursorNotes, isTrue);

    // Verify AudioSyncOverlayBar outer container is transparent while playing & video label updated
    final audioOuterPlaying = tester.widget<Container>(
      find.descendant(of: find.byType(AudioSyncOverlayBar), matching: find.byType(Container)).first,
    );
    expect((audioOuterPlaying.decoration as BoxDecoration).color, Colors.transparent);
    expect(find.text('Export Video with Audio'), findsOneWidget);

    // Pause audio -> outer container transitions to semi-transparent backdrop
    await tester.tap(find.byTooltip('Pause Audio'));
    await tester.pumpAndSettle();
    final audioOuterPaused = tester.widget<Container>(
      find.descendant(of: find.byType(AudioSyncOverlayBar), matching: find.byType(Container)).first,
    );
    expect((audioOuterPaused.decoration as BoxDecoration).color, isNot(Colors.transparent));

    // Verify Hide Bottom Bar button hides both SightReadRecordBar and AudioSyncOverlayBar
    expect(find.byTooltip('Hide Bottom Bar'), findsNWidgets(2));
    await tester.ensureVisible(find.byTooltip('Hide Bottom Bar').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Hide Bottom Bar').first);
    await tester.pumpAndSettle();
    expect(recHidden, isTrue);
    await tester.tap(find.byTooltip('Hide Bottom Bar').first);
    await tester.pumpAndSettle();
    expect(audioHidden, isTrue);
  });

  test('StaveStripFraming keeps consecutive melody notes separate while grouping chords and seconds',
      () {
    CmusicStaffLine staffLine(double y) => CmusicStaffLine(
          topleft: CmusicPoint(80, y - 1),
          bottomright: CmusicPoint(920, y + 1),
          center: CmusicPoint(500, y),
        );
    CmusicNote noteAt(double cx, double cy, String letter, {double w = 18.0, double h = 14.0}) {
      return CmusicNote(
        topleft: CmusicPoint(cx - w / 2, cy - h / 2),
        bottomright: CmusicPoint(cx + w / 2, cy + h / 2),
        center: CmusicPoint(cx, cy),
        letter: letter,
        accidental: '',
      );
    }

    final doc = CmusicDocument(
      formatVersion: 1,
      fileName: 'ClusterTest',
      numPages: 1,
      imageWidths: [1000],
      imageHeights: [600],
      letterColorsBgr: {},
      typeColorsBgr: {},
      interpretTrebleAsAlto: false,
      interpretBassAsTenor: false,
      sourcePath: '',
      pages: [
        CmusicPage(
          index: 0,
          imageEntry: 'images/page0.png',
          bwImageEntry: 'bw/page0.png',
          width: 1000,
          height: 600,
          staffLines: [
            for (var k = 0; k < 5; k++) staffLine(200.0 + k * 12.0),
          ],
          trebleClefs: [
            CmusicFeature(
              topleft: CmusicPoint(90, 195),
              bottomright: CmusicPoint(120, 255),
              center: CmusicPoint(105, 225),
              type: 'treble_clef',
            ),
          ],
          notes: [
            // Event 0: simultaneous chord (dx = 4 px)
            noteAt(200, 260, 'c'),
            noteAt(204, 248, 'e'),
            // Events 1, 2, 3: consecutive fast melody notes (dx = 26 px) — must NOT merge!
            noteAt(230, 236, 'g'),
            noteAt(256, 230, 'a'),
            noteAt(282, 224, 'b'),
            // Event 4: adjacent harmonic 2nd (dx = 12 px, dy = 6 px) — MUST cluster together!
            noteAt(340, 218, 'c'),
            noteAt(352, 212, 'd'),
          ],
        ),
      ],
    );
    final segs = StaveStripFraming.extractAll(doc, verticalPaddingFraction: 0.35);
    final timeline = StaveStripFraming.buildScoreTimeline(doc, segs);

    expect(timeline.length, 5);
    expect(timeline[0].notes.length, 2);
    expect(timeline[1].notes.length, 1);
    expect(timeline[2].notes.length, 1);
    expect(timeline[3].notes.length, 1);
    expect(timeline[4].notes.length, 2);
  });

  test('MidiNoteDetector detects newly struck treble melody over loud sustained bass and sets currentActiveLabel',
      () {
    final detector = MidiNoteDetector();
    const sr = MidiNoteDetector.sampleRate;
    final fBass = MidiNoteDetector.midiToHz(55); // G3
    final fTreble = MidiNoteDetector.midiToHz(79); // G5
    var sampleIdx = 0;

    List<double> synthFrame({required bool includeTreble}) {
      return List<double>.generate(1024, (_) {
        final t = (sampleIdx++) / sr;
        double s = 0.24 * math.sin(2 * math.pi * fBass * t) +
            0.12 * math.sin(2 * math.pi * fBass * 2 * t) +
            0.06 * math.sin(2 * math.pi * fBass * 3 * t);
        if (includeTreble) {
          s += 0.045 * math.sin(2 * math.pi * fTreble * t) +
              0.020 * math.sin(2 * math.pi * fTreble * 2 * t);
        }
        return s;
      });
    }

    // Sustain loud G3 for 10 frames so G3 settles into sustained background
    for (var i = 0; i < 10; i++) {
      detector.pushSamples(synthFrame(includeTreble: false));
    }
    // Strike soft G5 (18.75% of G3 amplitude) while G3 continues ringing
    bool detectedG5 = false;
    for (var i = 0; i < 6; i++) {
      final ev = detector.pushSamples(synthFrame(includeTreble: true));
      if (ev != null && ev.newMidiNotes.contains(79)) {
        detectedG5 = true;
      }
    }
    expect(detectedG5, isTrue);
    expect(detector.currentActiveLabel, contains('G5'));
  });

  test(
      'MidiNoteDetector rejects broadband applause noise, detects top-octave D#7..C8 notes, and adapts to detuned piano',
      () {
    const sr = MidiNoteDetector.sampleRate;
    const hop = 1024;
    final detector = MidiNoteDetector();
    final rng = math.Random(123);

    // 1. Broadband applause / clapping noise must produce zero false detections
    var noiseHits = 0;
    for (var frame = 0; frame < 30; frame++) {
      final buf = List<double>.generate(hop, (_) => (rng.nextDouble() * 2.0 - 1.0) * 0.15);
      if (detector.pushSamples(buf) != null) noiseHits++;
    }
    expect(noiseHits, 0);

    // 2. Top-octave notes above old D7 (98) cap: D#7 (99, La Campanella) and C8 (108)
    for (final targetMidi in [99, 108]) {
      detector.reset();
      final f0 = MidiNoteDetector.midiToHz(targetMidi);
      bool detected = false;
      for (var frame = 0; frame < 14; frame++) {
        final buf = List<double>.generate(hop, (i) {
          final sIdx = frame * hop + i;
          final t = sIdx / sr;
          final env = sIdx < 250 ? sIdx / 250.0 : math.exp(-2.0 * t);
          return 0.35 *
              env *
              (math.sin(2 * math.pi * f0 * t) + 0.35 * math.sin(2 * math.pi * f0 * 2 * t));
        });
        final ev = detector.pushSamples(buf);
        if (ev != null && ev.newMidiNotes.contains(targetMidi)) {
          detected = true;
        }
      }
      expect(detected, isTrue, reason: 'Expected MidiNoteDetector to detect MIDI $targetMidi');
    }

    // 3. Out-of-tune upright piano (-30 cents flat): adapts tuning and still detects exact MIDI notes
    detector.reset();
    const flatRatio = 0.9828205985; // 2^(-0.30/12)
    final detunedMidis = [60, 64, 67, 72]; // C4, E4, G4, C5
    final detectedMidis = <int>{};
    for (final m in detunedMidis) {
      final f0 = MidiNoteDetector.midiToHz(m) * flatRatio;
      for (var frame = 0; frame < 12; frame++) {
        final buf = List<double>.generate(hop, (i) {
          final sIdx = frame * hop + i;
          final t = sIdx / sr;
          final env = sIdx < 300 ? sIdx / 300.0 : math.exp(-2.2 * t);
          return 0.40 *
              env *
              (math.sin(2 * math.pi * f0 * t) +
                  0.45 * math.sin(2 * math.pi * f0 * 2 * t) +
                  0.20 * math.sin(2 * math.pi * f0 * 3 * t));
        });
        final ev = detector.pushSamples(buf);
        if (ev != null) detectedMidis.addAll(ev.newMidiNotes);
      }
      // Brief silence gap between notes
      for (var frame = 0; frame < 3; frame++) {
        detector.pushSamples(List<double>.filled(hop, 0.0));
      }
    }
    expect(detectedMidis, containsAll(detunedMidis));
    expect(detector.estimatedTuningCents, inInclusiveRange(-35.0, -15.0));
  });

  test('HalfPageTurnState turns left half near stave end and right half approaching stave middle', () {
    // 3 staves (0, 1, 2)
    var state = const HalfPageTurnState.single(0);
    expect(state.isSplit, isFalse);

    // Playing across stave 0 (left and middle) stays unsplit on stave 0
    state = state.advance(eventStaveIndex: 0, fracX: 0.15, totalStaves: 3);
    expect(state, const HalfPageTurnState.single(0));
    state = state.advance(eventStaveIndex: 0, fracX: 0.55, totalStaves: 3);
    expect(state, const HalfPageTurnState.single(0));

    // Approaching end of stave 0 -> LEFT half turns to stave 1, RIGHT half stays on stave 0
    state = state.advance(eventStaveIndex: 0, fracX: 0.75, totalStaves: 3);
    expect(state, const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0));
    expect(state.isSplit, isTrue);

    // Finishing end of stave 0 stays split (L=1, R=0)
    state = state.advance(eventStaveIndex: 0, fracX: 0.90, totalStaves: 3);
    expect(state, const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0));

    // Entering start of stave 1 (left half) keeps split (L=1, R=0)
    state = state.advance(eventStaveIndex: 1, fracX: 0.12, totalStaves: 3);
    expect(state, const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0));
    state = state.advance(eventStaveIndex: 1, fracX: 0.28, totalStaves: 3);
    expect(state, const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0));

    // Approaching middle of stave 1 -> RIGHT half turns to stave 1 (unsplit on stave 1)
    state = state.advance(eventStaveIndex: 1, fracX: 0.38, totalStaves: 3);
    expect(state, const HalfPageTurnState.single(1));
    expect(state.isSplit, isFalse);

    // Approaching end of stave 1 -> LEFT half turns to stave 2
    state = state.advance(eventStaveIndex: 1, fracX: 0.78, totalStaves: 3);
    expect(state, const HalfPageTurnState(leftStaveIndex: 2, rightStaveIndex: 1));

    // Approaching middle of stave 2 -> RIGHT half turns to stave 2
    state = state.advance(eventStaveIndex: 2, fracX: 0.42, totalStaves: 3);
    expect(state, const HalfPageTurnState.single(2));

    // Near end of the last stave (2 of 3) must NOT advance past the end
    state = state.advance(eventStaveIndex: 2, fracX: 0.92, totalStaves: 3, remainingEventsOnStave: 0);
    expect(state, const HalfPageTurnState.single(2));

    // Backtracking to the left half of stave 0 while split (L=1, R=0) cleanly unsplits back to 0
    const split01 = HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0);
    expect(
      split01.advance(eventStaveIndex: 0, fracX: 0.20, totalStaves: 3),
      const HalfPageTurnState.single(0),
    );
  });

  testWidgets(
      'Half-Page Turn shows in vertical scroll without Mic Follow, hides in Page Flip/Horizontal, auto-enables Stave-Snap, and Page Flip toggle replaces Vertical Scroll',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();

    const path =
        'assets/starter_scores/Bach Minuet in G major, BWV Anh. 114.cmusic';

    tester.view.physicalSize = const Size(400, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // 1. Even when Mic Follow is OFF, Half-Page Turn is visible in vertical scroll mode; Page Flip toggle replaces Vertical Scroll
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: DisplaySettingsSheet(
            settings: settings,
            showReaderControls: true,
            isMicFollowActive: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Half-Page Turn (Landscape)'), findsOneWidget);
    expect(find.text('Vertical Scroll'), findsNothing);
    expect(find.text('Page Flip'), findsOneWidget);
    expect(settings.continuousScroll, isTrue);

    // Turning Page Flip ON switches continuousScroll to false and hides Half-Page Turn; turning it OFF restores both
    await tester.ensureVisible(find.text('Page Flip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Page Flip'));
    await tester.pumpAndSettle();
    expect(settings.continuousScroll, isFalse);
    expect(find.text('Half-Page Turn (Landscape)'), findsNothing);
    await tester.ensureVisible(find.text('Page Flip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Page Flip'));
    await tester.pumpAndSettle();
    expect(settings.continuousScroll, isTrue);
    expect(find.text('Half-Page Turn (Landscape)'), findsOneWidget);

    // 2. Enabling Half-Page Turn auto-turns on Stave-Snap
    expect(settings.staveFocusMode, isFalse);
    expect(settings.halfPageTurn, isFalse);
    await tester.ensureVisible(find.text('Half-Page Turn (Landscape)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Half-Page Turn (Landscape)'));
    await tester.pumpAndSettle();
    expect(settings.halfPageTurn, isTrue);
    expect(settings.staveFocusMode, isTrue);

    // Turning off Stave-Snap must also turn off Half-Page Turn (locked together)
    await settings.setStaveFocusMode(false);
    expect(settings.staveFocusMode, isFalse);
    expect(settings.halfPageTurn, isFalse);
    await settings.setHalfPageTurn(true);
    expect(settings.halfPageTurn, isTrue);
    expect(settings.staveFocusMode, isTrue);

    // 3. Open CmusicReaderScreen in Landscape vertical scroll with Mic Follow OFF -> Half-Page chip is shown, Auto-Fit is hidden
    tester.view.physicalSize = const Size(920, 480);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: CmusicReaderScreen(filePath: path, settings: settings),
      ),
    );
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
      if (find.byType(ContinuousSheetViewport).evaluate().isNotEmpty) break;
    }
    expect(find.byType(ContinuousSheetViewport), findsOneWidget);
    expect(find.text('Half-Page'), findsOneWidget);
    expect(find.text('Auto-Fit'), findsNothing);

    final vertState = tester.state<ContinuousSheetViewportState>(
      find.byType(ContinuousSheetViewport),
    );
    final tl = vertState.widget.timeline;
    expect(tl.length, greaterThanOrEqualTo(2));
    // Start unsplit on stave 0, then feed an event near end of stave 0 -> left half turns to stave 1
    vertState.applyHalfPageForEvent(tl.first, animate: false, resetToSingle: true);
    expect(vertState.halfPageTurnState, const HalfPageTurnState.single(0));

    final endOfStave0 = ScoreBeatEvent(
      index: 0,
      segmentIndex: 0,
      pageIndex: 0,
      segmentFracX: 0.80,
      nativeX: 600,
      midiNotes: const {60},
      pitchClasses: const {0},
      chromaTemplate: Float64List(12),
    );
    vertState.applyHalfPageForEvent(endOfStave0, animate: false);
    await tester.pump();
    expect(
      vertState.halfPageTurnState,
      const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0),
    );
    // Visible event bounds must include events across both split staves
    final splitBounds = vertState.getVisibleEventBounds();
    expect(splitBounds, isNotNull);

    // Approaching middle of stave 1 turns right half to stave 1 (unsplit)
    final midStave1 = ScoreBeatEvent(
      index: tl.length - 1,
      segmentIndex: 1,
      pageIndex: 0,
      segmentFracX: 0.42,
      nativeX: 320,
      midiNotes: const {64},
      pitchClasses: const {4},
      chromaTemplate: Float64List(12),
    );
    vertState.applyHalfPageForEvent(midStave1, animate: false);
    await tester.pump();
    expect(vertState.halfPageTurnState, const HalfPageTurnState.single(1));
  });

  test('HalfPageTurnState.step cycles forward and backward as exact inverses', () {
    var s = const HalfPageTurnState.single(0);
    s = s.step(1, totalStaves: 3);
    expect(s, const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0));
    s = s.step(1, totalStaves: 3);
    expect(s, const HalfPageTurnState.single(1));
    s = s.step(1, totalStaves: 3);
    expect(s, const HalfPageTurnState(leftStaveIndex: 2, rightStaveIndex: 1));
    s = s.step(1, totalStaves: 3);
    expect(s, const HalfPageTurnState.single(2));
    // Clamped at end
    expect(s.step(1, totalStaves: 3), const HalfPageTurnState.single(2));

    // Exact inverse stepping backward
    s = s.step(-1, totalStaves: 3);
    expect(s, const HalfPageTurnState(leftStaveIndex: 2, rightStaveIndex: 1));
    s = s.step(-1, totalStaves: 3);
    expect(s, const HalfPageTurnState.single(1));
    s = s.step(-1, totalStaves: 3);
    expect(s, const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0));
    s = s.step(-1, totalStaves: 3);
    expect(s, const HalfPageTurnState.single(0));
    // Clamped at start
    expect(s.step(-1, totalStaves: 3), const HalfPageTurnState.single(0));
  });

  testWidgets('Manual Half-Page turns work via edge taps, flicks, and keyboard/pedal keys',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();
    await settings.setHalfPageTurn(true);

    const path = 'assets/starter_scores/Bach Minuet in G major, BWV Anh. 114.cmusic';

    tester.view.physicalSize = const Size(920, 480);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: CmusicReaderScreen(filePath: path, settings: settings),
      ),
    );
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
      if (find.byType(ContinuousSheetViewport).evaluate().isNotEmpty) break;
    }
    await tester.pumpAndSettle();

    final vertState = tester.state<ContinuousSheetViewportState>(
      find.byType(ContinuousSheetViewport),
    );

    // 1. Right-edge tap (>84% width) turns left half to stave 1 -> (1, 0)
    await tester.tapAt(const Offset(860, 240));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(
      vertState.halfPageTurnState,
      const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0),
    );

    // 2. Second right-edge tap turns right half to stave 1 -> (1, 1)
    await tester.tapAt(const Offset(860, 240));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(vertState.halfPageTurnState, const HalfPageTurnState.single(1));

    // 3. Left-edge tap (<16% width) steps back -> (1, 0)
    await tester.tapAt(const Offset(40, 240));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(
      vertState.halfPageTurnState,
      const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0),
    );

    // 4. Upward flick advances half-page -> (1, 1)
    await tester.flingFrom(const Offset(460, 320), const Offset(0, -140), 600);
    await tester.pumpAndSettle();
    expect(vertState.halfPageTurnState, const HalfPageTurnState.single(1));

    // 5. Downward flick steps back -> (1, 0)
    await tester.flingFrom(const Offset(460, 160), const Offset(0, 140), 600);
    await tester.pumpAndSettle();
    expect(
      vertState.halfPageTurnState,
      const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0),
    );

    // 6. Bluetooth pedal / keyboard keys (PageDown / ArrowRight -> +1, PageUp / ArrowUp -> -1)
    await tester.sendKeyDownEvent(LogicalKeyboardKey.pageDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expect(vertState.halfPageTurnState, const HalfPageTurnState.single(1));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(
      vertState.halfPageTurnState,
      const HalfPageTurnState(leftStaveIndex: 1, rightStaveIndex: 0),
    );
  });

  testWidgets(
      'First-launch LibraryScreen prominently prompts user to select a root directory when only Starter Scores exist',
      (tester) async {
    late Directory starterDir;
    late Directory userDir;
    late AppSettings settings;

    await tester.runAsync(() async {
      final base = await Directory.systemTemp.createTemp('first_launch_root_test_');
      starterDir = Directory('${base.path}/Starter Scores');
      await starterDir.create();
      await File('${starterDir.path}/Starter.cmusic').writeAsBytes([1, 2, 3]);
      userDir = Directory('${base.path}/My Sheet Music');
      await userDir.create();

      SharedPreferences.setMockInitialValues({});
      settings = AppSettings();
      await settings.load();
      await settings.addRootDirectory(starterDir.path, userSelected: false);
    });

    try {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: LibraryScreen(settings: settings),
        ),
      );
      await pumpUntilFound(tester, find.text('Starter'));

      expect(settings.hasSelectedUserRootDirectory, isFalse);
      expect(find.text('Select Your Root Directory'), findsOneWidget);
      expect(find.text('Select Root Directory'), findsOneWidget);

      // Once user selects a root directory, the first-launch banner disappears cleanly
      await tester.runAsync(() => settings.addRootDirectory(userDir.path));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(settings.hasSelectedUserRootDirectory, isTrue);
      expect(find.text('Select Your Root Directory'), findsNothing);
    } finally {
      await tester.runAsync(() => starterDir.parent.delete(recursive: true));
    }
  });

  testWidgets('Dragging playhead cursor scrubs position in Horizontal and Vertical viewports',
      (tester) async {
    final seg = StaveStripSegment(
      globalIndex: 0,
      pageIndex: 0,
      rowIndex: 0,
      rowsOnPage: 1,
      leftX: 0,
      rightX: 1000,
      coreTopY: 100,
      coreBottomY: 300,
      cropTopY: 80,
      cropBottomY: 320,
      pageWidth: 1000,
      pageHeight: 1400,
    );
    final timeline = List<ScoreBeatEvent>.generate(
      5,
      (i) => ScoreBeatEvent(
        index: i,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: 0.1 + i * 0.2,
        nativeX: 100.0 + i * 200.0,
        midiNotes: {60 + i},
        pitchClasses: {(i) % 12},
        chromaTemplate: Float64List(12),
      ),
    );

    // 1. HorizontalStaveStripViewport cursor drag
    int hActive = 0;
    final hSynced = <int>[];
    final imgVer = ValueNotifier<int>(0);
    addTearDown(imgVer.dispose);

    tester.view.physicalSize = const Size(800, 300);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => HorizontalStaveStripViewport(
            segments: [seg],
            timeline: timeline,
            activeEventIndex: hActive,
            showPlayheadCursor: true,
            imageVersion: imgVer,
            imageForPage: (_) => null,
            requestPage: (_) {},
            onCenterTap: () {},
            onInteractionChanged: (_) {},
            onPositionChanged: (_, _) {},
            onManualScrollToEvent: (idx) {
              hSynced.add(idx);
              setState(() => hActive = idx);
            },
          ),
        ),
      ),
    );
    await tester.pump();

    // Segment width = 1000 * (300/240) = 1250; event 0 at fracX=0.1 -> screenX = 125.0.
    // Drag playhead cursor line from x=125 to x=625 (fracX=0.5 -> event 2).
    final gestureH = await tester.startGesture(const Offset(125, 150));
    await tester.pump();
    await gestureH.moveTo(const Offset(625, 150));
    await tester.pump();
    await gestureH.up();
    await tester.pump(const Duration(milliseconds: 60));

    expect(hSynced, isNotEmpty);
    expect(hActive, 2);

    // 2. ContinuousSheetViewport cursor drag
    int vActive = 0;
    final vSynced = <int>[];
    final doc = CmusicDocument(
      formatVersion: 1,
      fileName: 'Test',
      sourcePath: '',
      numPages: 1,
      imageWidths: const [1000],
      imageHeights: const [1400],
      interpretTrebleAsAlto: false,
      interpretBassAsTenor: false,
      letterColorsBgr: const {},
      typeColorsBgr: const {},
      pages: [
        CmusicPage(
          index: 0,
          imageEntry: 'images/page_0.png',
          bwImageEntry: 'bw/page_0.png',
          width: 1000,
          height: 1400,
          notes: const [],
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => ContinuousSheetViewport(
            document: doc,
            mode: ReaderMode.view,
            autoCenter: false,
            staveFocusMode: false,
            activeFocusArea: null,
            selectedPageIndex: null,
            selectedFeature: null,
            segments: [seg],
            timeline: timeline,
            activeEventIndex: vActive,
            showPlayheadCursor: true,
            imageVersion: imgVer,
            imageForPage: (_) => null,
            requestPage: (_) {},
            onCenterTap: () {},
            onStaveEdgeStep: (_) {},
            onScrollSettled: () {},
            onEditTap: (_, _, _, _) {},
            onAddBoxDrawn: (_, _, _) {},
            onInteractionChanged: (_) {},
            onPageChanged: (_) {},
            onManualScrollToEvent: (idx) {
              vSynced.add(idx);
              setState(() => vActive = idx);
            },
          ),
        ),
      ),
    );
    await tester.pump();

    // Page width 1000 maps to viewport width 800 -> event 0 nativeX=100 -> screenX=80,
    // stave y=100..300 -> screenY=80..240. Drag right to x=560 (nativeX=700 -> event 3).
    final gestureV = await tester.startGesture(const Offset(80, 140));
    await tester.pump();
    await gestureV.moveTo(const Offset(560, 140));
    await tester.pump();
    await gestureV.up();
    await tester.pump(const Duration(milliseconds: 60));

    expect(vSynced, isNotEmpty);
    expect(vActive, 3);
  });

  testWidgets(
      'HorizontalStaveStripViewport releases interaction lock when scrollToEvent interrupts a fling',
      (tester) async {
    final segments = [
      StaveStripSegment(
        globalIndex: 0,
        pageIndex: 0,
        rowIndex: 0,
        rowsOnPage: 1,
        leftX: 0,
        rightX: 1000,
        coreTopY: 100,
        coreBottomY: 300,
        cropTopY: 80,
        cropBottomY: 320,
        pageWidth: 1000,
        pageHeight: 1400,
      ),
      StaveStripSegment(
        globalIndex: 1,
        pageIndex: 1,
        rowIndex: 0,
        rowsOnPage: 1,
        leftX: 0,
        rightX: 1000,
        coreTopY: 100,
        coreBottomY: 300,
        cropTopY: 80,
        cropBottomY: 320,
        pageWidth: 1000,
        pageHeight: 1400,
      ),
    ];
    final timeline = [
      ScoreBeatEvent(
        index: 0,
        segmentIndex: 0,
        pageIndex: 0,
        segmentFracX: 0.85,
        nativeX: 850,
        midiNotes: const {60},
        pitchClasses: const {0},
        chromaTemplate: Float64List(12),
      ),
      ScoreBeatEvent(
        index: 1,
        segmentIndex: 1,
        pageIndex: 1,
        segmentFracX: 0.10,
        nativeX: 100,
        midiNotes: const {62},
        pitchClasses: const {2},
        chromaTemplate: Float64List(12),
      ),
    ];

    final imgVer = ValueNotifier<int>(0);
    addTearDown(imgVer.dispose);
    bool interactionActive = false;
    final key = GlobalKey<HorizontalStaveStripViewportState>();

    tester.view.physicalSize = const Size(800, 300);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: HorizontalStaveStripViewport(
          key: key,
          segments: segments,
          timeline: timeline,
          activeEventIndex: 0,
          imageVersion: imgVer,
          imageForPage: (_) => null,
          requestPage: (_) {},
          onCenterTap: () {},
          onInteractionChanged: (active) => interactionActive = active,
          onPositionChanged: (_, _) {},
          onManualScrollToEvent: (_) {},
        ),
      ),
    );
    await tester.pump();

    // Start a fast horizontal fling (leaves _flingController animating with interactionActive=true).
    await tester.fling(find.byType(HorizontalStaveStripViewport), const Offset(-200, 0), 1200);
    await tester.pump(const Duration(milliseconds: 30));
    expect(interactionActive, isTrue);

    // Interrupt the fling via Mic Follow auto-scroll moving onto page 1:
    // interactionActive MUST become false immediately so GPU color baking for page 1 is never stalled!
    key.currentState!.scrollToEvent(timeline[1], animate: true);
    expect(interactionActive, isFalse);

    await tester.pumpAndSettle();
    expect(interactionActive, isFalse);
  });
}

class _FakeAudioSyncService extends AudioSyncService {
  bool isPlayingNow;

  _FakeAudioSyncService({required this.isPlayingNow})
      : super(onScrollFrame: (_, _) {});

  @override
  AudioSyncState get state => isPlayingNow ? AudioSyncState.playing : AudioSyncState.paused;

  @override
  bool get isPlaying => isPlayingNow;

  @override
  String get audioName => 'Bach Minuet in G.mp3';

  @override
  int get durationMs => 120000;

  @override
  int get positionMs => 30000;
}
