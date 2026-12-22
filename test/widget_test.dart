import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cheatmusic_reader/models/cmusic_models.dart';
import 'package:cheatmusic_reader/models/color_schemes.dart';
import 'package:cheatmusic_reader/models/practice_section.dart';
import 'package:cheatmusic_reader/rendering/barline_framing.dart';
import 'package:cheatmusic_reader/rendering/sheet_painter.dart';
import 'package:cheatmusic_reader/rendering/stave_focus_framing.dart';
import 'package:cheatmusic_reader/rendering/stave_strip_framing.dart';
import 'package:cheatmusic_reader/screens/cmusic_reader_screen.dart';
import 'package:cheatmusic_reader/screens/library_screen.dart';
import 'package:cheatmusic_reader/services/audio_sync_service.dart';
import 'package:cheatmusic_reader/services/cmusic_archive_service.dart';
import 'package:cheatmusic_reader/services/external_link_service.dart';
import 'package:cheatmusic_reader/services/library_service.dart';
import 'package:cheatmusic_reader/services/music_follow_service.dart';
import 'package:cheatmusic_reader/services/settings_service.dart';
import 'package:cheatmusic_reader/services/undo_manager.dart';
import 'package:cheatmusic_reader/services/voice_command_service.dart';
import 'package:cheatmusic_reader/widgets/add_mode_bar.dart';
import 'package:cheatmusic_reader/widgets/display_settings_sheet.dart';
import 'package:cheatmusic_reader/widgets/edit_inspector.dart';
import 'package:flutter_test/flutter_test.dart';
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

  test('VoiceCommandService parses Vosk partial/final JSON and ignores [unk]', () {
    expect(
      VoiceCommandService.parseCommandFromVoskJson('{"partial": "next"}'),
      VoiceCommand.next,
    );
    expect(
      VoiceCommandService.parseCommandFromVoskJson('{"text": "[unk] next"}'),
      VoiceCommand.next,
    );
    expect(
      VoiceCommandService.parseCommandFromVoskJson('{"partial": "back"}'),
      VoiceCommand.previous,
    );
    expect(
      VoiceCommandService.parseCommandFromVoskJson('{"text": "previous"}'),
      VoiceCommand.previous,
    );
    expect(
      VoiceCommandService.parseCommandFromVoskJson('{"partial": "[unk]"}'),
      isNull,
    );
  });

  test('VoiceCommandService does not double-fire across partial updates and delayed final result', () {
    final fired = <VoiceCommand>[];
    final svc = VoiceCommandService(
      onCommand: fired.add,
      cooldown: const Duration(milliseconds: 1200),
    );
    final t0 = DateTime(2026, 1, 1, 12, 0, 0);

    // Partial triggers once
    svc.handleVoskPayload('{"partial": "next"}', isFinal: false, nowOverride: t0, bypassListeningCheck: true);
    // Same utterance still lingering past cooldown (e.g. piano audio adds [unk]) -> must NOT re-fire
    svc.handleVoskPayload(
      '{"partial": "next [unk]"}',
      isFinal: false,
      nowOverride: t0.add(const Duration(seconds: 2)),
      bypassListeningCheck: true,
    );
    // Final result arrives even later -> must NOT re-fire
    svc.handleVoskPayload(
      '{"text": "next [unk]"}',
      isFinal: true,
      nowOverride: t0.add(const Duration(seconds: 3)),
      bypassListeningCheck: true,
    );
    expect(fired, [VoiceCommand.next]);

    // After final result ended the utterance, a genuinely new command fires once
    svc.handleVoskPayload(
      '{"partial": "back"}',
      isFinal: false,
      nowOverride: t0.add(const Duration(seconds: 4)),
      bypassListeningCheck: true,
    );
    expect(fired, [VoiceCommand.next, VoiceCommand.previous]);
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

      // No preview images rendered in file browser
      expect(find.byType(Image), findsNothing);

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

      // Open Library Folders bottom sheet and verify zero overflow & no ellipsis
      await tester.tap(find.byTooltip('Library Folders'));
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

      // Toggle Horizontal Scroll mode on
      await tester.tap(find.text('Horizontal Scroll'));
      await tester.pumpAndSettle();

      expect(find.text('Stave 1/2 • P1'), findsOneWidget);
      expect(find.text('Loop'), findsOneWidget);
      expect(find.text('Mic Follow'), findsOneWidget);
      expect(find.text('Audio'), findsOneWidget);
      expect(find.text('Video'), findsOneWidget);
      expect(find.text('Boxes'), findsOneWidget);
      expect(find.text('Pad 35%'), findsOneWidget);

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

  testWidgets('Patreon and Custom Conversion links render in Library & Display Settings without overflow',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = AppSettings();
    await settings.load();

    expect(
      ExternalLinkService.patreonUrl,
      'https://patreon.com/CheatMusic?utm_medium=unknown&utm_source=join_link&utm_campaign=creatorshare_creator&utm_content=copyLink',
    );
    expect(
      ExternalLinkService.customConversionUrl,
      'https://cheatmusic.org/products/custom-conversion',
    );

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

    expect(find.text('Support CheatMusic on Patreon'), findsOneWidget);
    expect(find.text('Request a Custom Conversion'), findsOneWidget);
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

  testWidgets('DisplaySettingsSheet shows Limit Stuck Recovery to Screen checkbox in Horizontal Scroll',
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
    expect(find.text('Limit Stuck Recovery to Screen'), findsOneWidget);
    expect(settings.limitRecoveryToScreen, isFalse);

    await tester.ensureVisible(find.text('Limit Stuck Recovery to Screen'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Limit Stuck Recovery to Screen'));
    await tester.pumpAndSettle();
    expect(settings.limitRecoveryToScreen, isTrue);
  });
}
