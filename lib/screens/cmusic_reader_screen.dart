import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cmusic_models.dart';
import '../models/color_schemes.dart';
import '../models/practice_section.dart';
import '../rendering/barline_framing.dart';
import '../rendering/sheet_painter.dart';
import '../rendering/stave_focus_framing.dart';
import '../rendering/stave_strip_framing.dart';
import '../services/audio_sync_service.dart';
import '../services/cmusic_archive_service.dart';
import '../services/library_service.dart';
import '../services/music_follow_service.dart';
import '../services/settings_service.dart';
import '../services/undo_manager.dart';
import '../services/voice_command_service.dart';
import '../widgets/add_mode_bar.dart';
import '../widgets/display_settings_sheet.dart';
import '../widgets/edit_inspector.dart';
import '../widgets/horizontal_stave_strip_viewport.dart';
import '../widgets/practice_section_sheet.dart';
import '../widgets/score_switcher_sheet.dart';
import '../widgets/video_export_dialog.dart';
import 'pdf_reader_screen.dart';

enum ReaderMode { view, edit, add }

/// Full-featured `.cmusic` sheet music reader & editor:
/// - View Mode: 120 FPS pre-baked GPU vertical scroll, focal-point pinch-zoom, Auto-Center, Full-Screen.
/// - Edit Mode: tap-to-select notes & accidentals, responsive inspector (A–G, note shading, ±1px border, D-pad center), Undo/Redo.
/// - Add Mode: minimal drag-to-draw boxes with 3× finger-offset magnifier loupe.
/// - Lossless Save: rewrites only `annotations.json` in the `.cmusic` ZIP atomically.
class CmusicReaderScreen extends StatefulWidget {
  final String filePath;
  final AppSettings settings;
  final List<String>? siblingPaths;

  const CmusicReaderScreen({
    super.key,
    required this.filePath,
    required this.settings,
    this.siblingPaths,
  });

  @override
  State<CmusicReaderScreen> createState() => _CmusicReaderScreenState();
}

class _CmusicReaderScreenState extends State<CmusicReaderScreen> {
  CmusicArchiveSession? _session;
  String? _loadError;
  bool _loading = true;
  bool _saving = false;

  ReaderMode _mode = ReaderMode.view;
  int _currentPage = 0;
  int? _scrubbingPage;
  bool _isActivelyScrolling = false;
  bool _hudVisible = true;
  bool _fullScreen = false;

  // Stave Focus, Horizontal Stave Strip & Audio Control state
  List<StaveFocusArea> _staveAreas = const [];
  int _currentStaveIndex = 0;
  List<StaveStripSegment> _stripSegments = const [];
  List<ScoreBeatEvent> _scoreTimeline = const [];
  int _currentStripIndex = 0;
  double _lastStripPadding = 0.35;
  bool _lastHorizontalStripEnabled = false;
  PracticeSection? _activePracticeSection;
  int _sectionLoopCount = 0;
  bool _pickingSectionStart = false;
  bool _pickingSectionEnd = false;
  StripPosition? _draftSectionStart;
  late final VoiceCommandService _voiceService;
  late final MusicFollowService _musicFollowService;
  late final AudioSyncService _audioSyncService;
  String? _voiceBannerText;
  Timer? _voiceBannerTimer;
  bool _lastStaveFocusEnabled = false;
  List<String> _siblingPaths = const [];

  // Edit & Add state
  final CmusicUndoManager _undoManager = CmusicUndoManager();
  int? _selectedPageIndex;
  CmusicFeature? _selectedFeature;
  bool _inspectorOnLeft = false;
  AddCategory _addCategory = AddCategory.note;
  String _addNoteType = 'quarter';
  String _addAccidentalType = 'sharp';

  late final PageController _pageController;
  final GlobalKey<_ContinuousSheetViewportState> _verticalViewportKey = GlobalKey();
  final GlobalKey<HorizontalStaveStripViewportState> _stripViewportKey = GlobalKey();
  final FocusNode _keyboardFocusNode = FocusNode();

  // Notifier bumped whenever a page finishes decoding/baking or selection changes
  // so CustomPaint repaints directly without rebuilding the entire reader widget tree.
  final ValueNotifier<int> _imageVersion = ValueNotifier<int>(0);

  // Raw decoded page PNGs (used for Colors Off and as input to GPU color baker).
  final Map<int, ui.Image> _baseImages = {};
  final Set<int> _decodingPages = {};

  // Pre-baked colored GPU page images (1 textured quad per frame -> zero scroll lag).
  final Map<int, ui.Image> _bakedImages = {};
  bool _bakeQueueRunning = false;
  String _bakedSchemeSignature = '';

  @override
  void initState() {
    super.initState();
    _pageController = PageController(initialPage: 0);
    _bakedSchemeSignature = _computeSchemeSignature();
    _lastStaveFocusEnabled = widget.settings.staveFocusMode;
    _lastStripPadding = widget.settings.staveVerticalPadding;
    _lastHorizontalStripEnabled = widget.settings.horizontalStaveStrip;
    _voiceService = VoiceCommandService(onCommand: _handleVoiceCommand)
      ..addListener(_onVoiceServiceChanged);
    _musicFollowService = MusicFollowService(
      onEventTracked: _handleMusicEventTracked,
      onLoopWrapped: _handleMusicLoopWrapped,
      limitRecoveryToVisibleProvider: () => widget.settings.limitRecoveryToScreen,
      visibleBoundsProvider: () => _stripViewportKey.currentState?.getVisibleEventBounds(),
    )..addListener(_onMusicFollowChanged);
    _audioSyncService = AudioSyncService(
      onScrollFrame: _handleAudioScrollFrame,
      onLoopWrapped: () {
        if (mounted) setState(() => _sectionLoopCount++);
      },
    )..addListener(_onAudioSyncChanged);
    widget.settings.addListener(_onSettingsChanged);
    _initSiblingScores();
    _openDocument();
  }

  void _initSiblingScores() {
    final provided = widget.siblingPaths;
    if (provided != null && provided.isNotEmpty) {
      _siblingPaths = List<String>.unmodifiable(provided);
      return;
    }
    unawaited(_loadDirectorySiblings());
  }

  Future<void> _loadDirectorySiblings() async {
    final dirPath = p.dirname(widget.filePath);
    if (dirPath.isEmpty || dirPath == '.') return;
    final items = await LibraryService.listDirectory(dirPath);
    final files = items
        .where((e) => e.type != LibraryItemType.folder)
        .map((e) => e.path)
        .toList();
    if (mounted && files.isNotEmpty) {
      setState(() => _siblingPaths = List<String>.unmodifiable(files));
    }
  }

  @override
  void dispose() {
    widget.settings.removeListener(_onSettingsChanged);
    _voiceService.removeListener(_onVoiceServiceChanged);
    _voiceService.dispose();
    _musicFollowService.removeListener(_onMusicFollowChanged);
    _musicFollowService.dispose();
    _audioSyncService.removeListener(_onAudioSyncChanged);
    _audioSyncService.dispose();
    _voiceBannerTimer?.cancel();
    _restoreSystemUi();
    _pageController.dispose();
    _keyboardFocusNode.dispose();
    _imageVersion.dispose();
    for (final img in _bakedImages.values) {
      img.dispose();
    }
    _bakedImages.clear();
    for (final img in _baseImages.values) {
      img.dispose();
    }
    _baseImages.clear();
    super.dispose();
  }

  String _computeSchemeSignature() {
    final scheme = widget.settings.activeScheme;
    final parts = kNoteLetters.map((l) => scheme.colorForLetter(l).toARGB32().toRadixString(16));
    return '${scheme.id}:${parts.join(",")}';
  }

  void _onVoiceServiceChanged() {
    if (mounted) setState(() {});
  }

  void _onMusicFollowChanged() {
    if (mounted) {
      setState(() {});
      _imageVersion.value++;
    }
  }

  void _onAudioSyncChanged() {
    if (mounted) {
      setState(() {});
      _imageVersion.value++;
    }
  }

  void _handleAudioScrollFrame(double fractionalEventIndex, int discreteEventIndex) {
    if (!mounted || !widget.settings.horizontalStaveStrip) return;
    _stripViewportKey.currentState?.scrollToFractionalEvent(fractionalEventIndex);
    if (discreteEventIndex >= 0 && discreteEventIndex < _scoreTimeline.length) {
      final ev = _scoreTimeline[discreteEventIndex];
      if (ev.segmentIndex != _currentStripIndex || ev.pageIndex != _currentPage) {
        setState(() {
          _currentStripIndex = ev.segmentIndex.clamp(0, math.max(0, _stripSegments.length - 1));
          _currentPage = ev.pageIndex;
        });
        _preloadAround(ev.pageIndex, bakeNow: true);
      }
    }
    _imageVersion.value++;
  }

  void _rebuildStaveStrip(CmusicDocument doc) {
    final segments = StaveStripFraming.extractAll(
      doc,
      verticalPaddingFraction: widget.settings.staveVerticalPadding,
    );
    final timeline = StaveStripFraming.buildScoreTimeline(doc, segments);
    _stripSegments = segments;
    _scoreTimeline = timeline;
    if (_stripSegments.isNotEmpty) {
      _currentStripIndex = _currentStripIndex.clamp(0, _stripSegments.length - 1);
    } else {
      _currentStripIndex = 0;
    }
    if (_activePracticeSection != null && _stripSegments.isNotEmpty) {
      _activePracticeSection =
          _activePracticeSection!.normalizedForSegments(_stripSegments.length);
    } else if (_stripSegments.isEmpty) {
      _activePracticeSection = null;
    }
    final loopBounds = _resolveActiveLoopBounds();
    if (_musicFollowService.isActive) {
      final keepIdx = _musicFollowService.currentEventIndex;
      _musicFollowService.updateTimeline(
        timeline,
        initialIndex: keepIdx,
        loopStartIndex: loopBounds?.$1,
        loopEndIndex: loopBounds?.$2,
      );
    } else {
      _musicFollowService.setLoopBounds(loopBounds?.$1, loopBounds?.$2);
    }
  }

  void _onSettingsChanged() {
    final newSig = _computeSchemeSignature();
    if (newSig != _bakedSchemeSignature) {
      _bakedSchemeSignature = newSig;
      for (final img in _bakedImages.values) {
        img.dispose();
      }
      _bakedImages.clear();
      _preloadAround(_currentPage);
    } else if (widget.settings.colorsEnabled) {
      _preloadAround(_currentPage);
    }

    final doc = _session?.document;
    final padNow = widget.settings.staveVerticalPadding;
    if ((padNow - _lastStripPadding).abs() > 0.001) {
      _lastStripPadding = padNow;
      if (doc != null) {
        _rebuildStaveStrip(doc);
      }
    }

    final stripNow = widget.settings.horizontalStaveStrip;
    if (stripNow != _lastHorizontalStripEnabled) {
      _lastHorizontalStripEnabled = stripNow;
      if (!stripNow && _musicFollowService.isActive) {
        unawaited(_musicFollowService.stop());
      }
      if (!stripNow && (_pickingSectionStart || _pickingSectionEnd)) {
        _pickingSectionStart = false;
        _pickingSectionEnd = false;
        _draftSectionStart = null;
      } else if (stripNow && _stripSegments.isNotEmpty) {
        final targetSeg = _stripSegments.indexWhere((s) => s.pageIndex >= _currentPage);
        final idx = targetSeg >= 0 ? targetSeg : 0;
        _currentStripIndex = idx;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _stripViewportKey.currentState?.jumpToSegment(idx, animate: false);
        });
      }
    }

    final staveNow = widget.settings.staveFocusMode;
    if (staveNow != _lastStaveFocusEnabled) {
      _lastStaveFocusEnabled = staveNow;
      if (staveNow && _staveAreas.isNotEmpty) {
        final target = _verticalViewportKey.currentState?.findClosestStaveIndex(_staveAreas) ??
            StaveFocusFraming.findClosestIndex(_staveAreas, _currentPage, 0);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusStaveIndex(target, animate: true);
        });
      }
    }
    _imageVersion.value++;
  }

  Future<void> _openDocument() async {
    try {
      final session = await CmusicArchiveSession.open(widget.filePath);
      if (!mounted) return;
      await widget.settings.recordRecentFile(widget.filePath);
      final areas = StaveFocusFraming.extractAll(session.document);
      _rebuildStaveStrip(session.document);
      setState(() {
        _session = session;
        _staveAreas = areas;
        _currentStaveIndex = 0;
        _currentStripIndex = 0;
        _loading = false;
      });
      _preloadAround(0);
      if (widget.settings.staveFocusMode && areas.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusStaveIndex(0, animate: false);
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _ensureBaseDecoded(int pageIndex) async {
    final session = _session;
    if (session == null) return;
    if (pageIndex < 0 || pageIndex >= session.document.pages.length) return;
    if (_baseImages.containsKey(pageIndex) || _decodingPages.contains(pageIndex)) return;

    _decodingPages.add(pageIndex);
    try {
      final bytes = session.readPageImageBytes(pageIndex);
      if (bytes == null) return;
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      codec.dispose();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      _baseImages[pageIndex] = frame.image;
      _imageVersion.value++;
      if (!widget.settings.continuousScroll && mounted) setState(() {});
    } catch (_) {
      return;
    } finally {
      _decodingPages.remove(pageIndex);
    }
    if (widget.settings.colorsEnabled && _scrubbingPage == null && !_isActivelyScrolling) {
      unawaited(_drainBakeQueue());
    }
  }

  /// Immediately re-bake a single edited page so changes appear live in ~4 ms.
  Future<void> _rebakePageNow(int pageIndex) async {
    final session = _session;
    if (session == null) return;
    _bakedImages.remove(pageIndex)?.dispose();
    _imageVersion.value++;
    if (!widget.settings.colorsEnabled) {
      if (mounted) setState(() {});
      return;
    }
    final baseImg = _baseImages[pageIndex];
    if (baseImg == null) {
      unawaited(_ensureBaseDecoded(pageIndex));
      return;
    }
    final sigAtStart = _bakedSchemeSignature;
    try {
      final baked = await SheetMusicPainter.bakeColoredPage(
        baseImg,
        session.document.pages[pageIndex],
        widget.settings.activeScheme,
      );
      if (!mounted || sigAtStart != _bakedSchemeSignature || !_baseImages.containsKey(pageIndex)) {
        baked.dispose();
        return;
      }
      _bakedImages[pageIndex]?.dispose();
      _bakedImages[pageIndex] = baked;
      _imageVersion.value++;
      if (!widget.settings.continuousScroll && mounted) setState(() {});
    } catch (_) {}
  }

  /// Serialize GPU color baking 1 page at a time, prioritizing `_currentPage` first,
  /// pausing while fingers are scrolling/scrubbing so touch frames stay at 60-120 FPS.
  Future<void> _drainBakeQueue() async {
    if (_bakeQueueRunning) return;
    _bakeQueueRunning = true;
    try {
      while (mounted &&
          widget.settings.colorsEnabled &&
          _scrubbingPage == null &&
          !_isActivelyScrolling) {
        final session = _session;
        if (session == null) break;
        final total = session.document.pages.length;

        int? target;
        for (final delta in const [0, 1, -1, 2, -2]) {
          final idx = _currentPage + delta;
          if (idx >= 0 &&
              idx < total &&
              _baseImages.containsKey(idx) &&
              !_bakedImages.containsKey(idx)) {
            target = idx;
            break;
          }
        }
        if (target == null) break;

        final sigAtStart = _bakedSchemeSignature;
        final baseImg = _baseImages[target]!;
        final baked = await SheetMusicPainter.bakeColoredPage(
          baseImg,
          session.document.pages[target],
          widget.settings.activeScheme,
        );
        if (!mounted || sigAtStart != _bakedSchemeSignature || !_baseImages.containsKey(target)) {
          baked.dispose();
          continue;
        }
        _bakedImages[target] = baked;
        _imageVersion.value++;
        if (!widget.settings.continuousScroll && mounted) setState(() {});
        await Future<void>.delayed(const Duration(milliseconds: 24));
      }
    } finally {
      _bakeQueueRunning = false;
    }
  }

  ui.Image? _displayImageForPage(int pageIndex) {
    if (!widget.settings.colorsEnabled) {
      return _baseImages[pageIndex];
    }
    return _bakedImages[pageIndex] ?? _baseImages[pageIndex];
  }

  void _preloadAround(int centerPage, {bool bakeNow = true}) {
    final total = _session?.document.pages.length ?? 0;
    if (total == 0) return;

    final keep = <int>{};
    for (final d in const [0, 1, -1, 2, -2]) {
      final idx = centerPage + d;
      if (idx >= 0 && idx < total) {
        keep.add(idx);
        unawaited(_ensureBaseDecoded(idx));
      }
    }

    for (final k in _bakedImages.keys.where((k) => !keep.contains(k)).toList()) {
      _bakedImages.remove(k)?.dispose();
    }
    for (final k in _baseImages.keys.where((k) => !keep.contains(k)).toList()) {
      _baseImages.remove(k)?.dispose();
    }

    if (bakeNow && widget.settings.colorsEnabled && _scrubbingPage == null) {
      unawaited(_drainBakeQueue());
    }
  }

  void _setFullScreen(bool enabled) {
    setState(() {
      _fullScreen = enabled;
      if (enabled && _mode == ReaderMode.view) _hudVisible = false;
    });
    if (enabled) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      _restoreSystemUi();
    }
  }

  void _restoreSystemUi() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  void _toggleHud() {
    if (_mode != ReaderMode.view) return;
    setState(() => _hudVisible = !_hudVisible);
  }

  bool _isTwoPageSpread(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return !widget.settings.continuousScroll &&
        widget.settings.twoPageSpreadOnTablet &&
        size.width >= 900 &&
        size.width > size.height;
  }

  void _goToPage(int pageIndex, {bool isScrubbing = false}) {
    final total = _session?.document.pages.length ?? 0;
    if (total == 0) return;
    final clamped = pageIndex.clamp(0, total - 1);
    setState(() {
      _currentPage = clamped;
      _scrubbingPage = isScrubbing ? clamped : null;
    });

    if (widget.settings.continuousScroll) {
      _verticalViewportKey.currentState?.jumpToPage(clamped);
    } else if (_pageController.hasClients) {
      final spread = _isTwoPageSpread(context);
      final targetSlot = spread ? clamped ~/ 2 : clamped;
      if (isScrubbing) {
        _pageController.jumpToPage(targetSlot);
      } else {
        _pageController.animateToPage(
          targetSlot,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
    }

    if (!isScrubbing) {
      _preloadAround(clamped, bakeNow: true);
    } else {
      unawaited(_ensureBaseDecoded(clamped));
    }
  }

  void _stepPage(int delta) {
    final spread = _isTwoPageSpread(context);
    final step = spread ? delta * 2 : delta;
    _goToPage(_currentPage + step);
  }

  void _onModeSelected(ReaderMode mode) {
    if (mode == _mode) return;
    if (mode != ReaderMode.view && _musicFollowService.isActive) {
      unawaited(_musicFollowService.stop());
    }
    if (mode != ReaderMode.view && _audioSyncService.isPlaying) {
      unawaited(_audioSyncService.pause());
    }
    final doc = _session?.document;
    if (mode == ReaderMode.view && doc != null) {
      _rebuildStaveStrip(doc);
    }
    setState(() {
      _mode = mode;
      _selectedPageIndex = null;
      _selectedFeature = null;
      if (mode != ReaderMode.view) {
        _hudVisible = true;
      }
    });
    _imageVersion.value++;
  }

  // ── Edit Mode & Add Mode Operations ───────────────────────────────────────

  void _clearSelection() {
    if (_selectedFeature == null) return;
    setState(() {
      _selectedPageIndex = null;
      _selectedFeature = null;
    });
    _imageVersion.value++;
  }

  void _handleCanvasTapInEditMode(int pageIndex, Offset imgPos, double hitPadImg, double screenFracX) {
    final doc = _session?.document;
    if (doc == null || pageIndex < 0 || pageIndex >= doc.pages.length) return;
    final page = doc.pages[pageIndex];

    CmusicFeature? best;
    double bestDistSq = double.infinity;

    void checkList(List<CmusicFeature>? items) {
      if (items == null) return;
      for (final f in items) {
        final expanded = f.rect.inflate(hitPadImg);
        if (!expanded.contains(imgPos)) continue;
        final dx = f.center.x - imgPos.dx;
        final dy = f.center.y - imgPos.dy;
        final d2 = dx * dx + dy * dy;
        if (d2 < bestDistSq) {
          bestDistSq = d2;
          best = f;
        }
      }
    }

    checkList(page.notes);
    checkList(page.accidentals);

    setState(() {
      _selectedPageIndex = best != null ? pageIndex : null;
      _selectedFeature = best;
      if (best != null) {
        _inspectorOnLeft = screenFracX >= 0.5;
      }
    });
    _imageVersion.value++;
  }

  void _mutateSelected(String label, void Function(CmusicPage page, CmusicFeature feature) fn) {
    final doc = _session?.document;
    final pageIdx = _selectedPageIndex;
    final feat = _selectedFeature;
    if (doc == null || pageIdx == null || feat == null) return;

    _undoManager.pushSnapshot(doc, pageIdx, label);
    fn(doc.pages[pageIdx], feat);
    setState(() {});
    unawaited(_rebakePageNow(pageIdx));
  }

  void _onSetLetter(String letter) {
    _mutateSelected('Set letter', (_, f) {
      f.letter = letter;
    });
  }

  void _onSetAccidental(String accidental) {
    _mutateSelected('Set accidental', (_, f) {
      f.accidental = accidental;
    });
  }

  void _onNudgeBorder({
    double dLeft = 0,
    double dTop = 0,
    double dRight = 0,
    double dBottom = 0,
  }) {
    _mutateSelected('Adjust border', (page, f) {
      final maxW = page.width > 0 ? page.width.toDouble() - 1 : 10000.0;
      final maxH = page.height > 0 ? page.height.toDouble() - 1 : 10000.0;
      final newL = (f.topleft.x + dLeft).clamp(0.0, f.bottomright.x - 2);
      final newT = (f.topleft.y + dTop).clamp(0.0, f.bottomright.y - 2);
      final newR = (f.bottomright.x + dRight).clamp(newL + 2, maxW);
      final newB = (f.bottomright.y + dBottom).clamp(newT + 2, maxH);
      f.topleft.x = newL;
      f.topleft.y = newT;
      f.bottomright.x = newR;
      f.bottomright.y = newB;
    });
  }

  void _onNudgeCenter({double dx = 0, double dy = 0}) {
    _mutateSelected('Move center', (page, f) {
      final maxW = page.width > 0 ? page.width.toDouble() - 1 : 10000.0;
      final maxH = page.height > 0 ? page.height.toDouble() - 1 : 10000.0;
      f.center.x = (f.center.x + dx).clamp(0.0, maxW);
      f.center.y = (f.center.y + dy).clamp(0.0, maxH);
    });
  }

  void _onResetCenter() {
    _mutateSelected('Reset center', (_, f) {
      f.resetCenter();
    });
  }

  void _onDeleteSelected() {
    final doc = _session?.document;
    final pageIdx = _selectedPageIndex;
    final feat = _selectedFeature;
    if (doc == null || pageIdx == null || feat == null) return;

    _undoManager.pushSnapshot(doc, pageIdx, 'Delete feature');
    final page = doc.pages[pageIdx];
    if (feat is CmusicNote) {
      page.notes?.remove(feat);
    } else {
      page.accidentals?.remove(feat);
    }
    setState(() {
      _selectedPageIndex = null;
      _selectedFeature = null;
    });
    unawaited(_rebakePageNow(pageIdx));
  }

  void _onAddBoxDrawn(int pageIndex, Rect imgRect, double screenFracX) {
    final doc = _session?.document;
    if (doc == null || pageIndex < 0 || pageIndex >= doc.pages.length) return;
    if (imgRect.width < 4 || imgRect.height < 4) return;

    _undoManager.pushSnapshot(doc, pageIndex, 'Add feature');
    final oldPage = doc.pages[pageIndex];
    final tl = CmusicPoint(imgRect.left.roundToDouble(), imgRect.top.roundToDouble());
    final br = CmusicPoint(imgRect.right.roundToDouble(), imgRect.bottom.roundToDouble());
    final center = CmusicPoint(
      ((tl.x + br.x) / 2).roundToDouble(),
      ((tl.y + br.y) / 2).roundToDouble(),
    );

    CmusicFeature created;
    if (_addCategory == AddCategory.note) {
      final note = CmusicNote(
        topleft: tl,
        bottomright: br,
        center: center,
        noteType: _addNoteType,
        autoExtended: true,
      );
      final notes = oldPage.notes ?? <CmusicNote>[];
      notes.add(note);
      if (oldPage.notes == null) {
        doc.pages[pageIndex] = CmusicPage(
          index: oldPage.index,
          imageEntry: oldPage.imageEntry,
          bwImageEntry: oldPage.bwImageEntry,
          width: oldPage.width,
          height: oldPage.height,
          staffLines: oldPage.staffLines,
          trebleClefs: oldPage.trebleClefs,
          bassClefs: oldPage.bassClefs,
          barlines: oldPage.barlines,
          accidentals: oldPage.accidentals,
          notes: notes,
          regions: oldPage.regions,
        );
      }
      created = note;
    } else {
      final acc = CmusicFeature(
        topleft: tl,
        bottomright: br,
        center: center,
        type: _addAccidentalType,
      );
      final accs = oldPage.accidentals ?? <CmusicFeature>[];
      accs.add(acc);
      if (oldPage.accidentals == null) {
        doc.pages[pageIndex] = CmusicPage(
          index: oldPage.index,
          imageEntry: oldPage.imageEntry,
          bwImageEntry: oldPage.bwImageEntry,
          width: oldPage.width,
          height: oldPage.height,
          staffLines: oldPage.staffLines,
          trebleClefs: oldPage.trebleClefs,
          bassClefs: oldPage.bassClefs,
          barlines: oldPage.barlines,
          accidentals: accs,
          notes: oldPage.notes,
          regions: oldPage.regions,
        );
      }
      created = acc;
    }

    setState(() {
      _selectedPageIndex = pageIndex;
      _selectedFeature = created;
      _inspectorOnLeft = screenFracX >= 0.5;
    });
    unawaited(_rebakePageNow(pageIndex));
  }

  void _undo() {
    final doc = _session?.document;
    if (doc == null || !_undoManager.canUndo) return;
    final pageIdx = _undoManager.undo(doc);
    if (pageIdx == null) return;
    setState(() {
      _selectedPageIndex = null;
      _selectedFeature = null;
    });
    unawaited(_rebakePageNow(pageIdx));
  }

  void _redo() {
    final doc = _session?.document;
    if (doc == null || !_undoManager.canRedo) return;
    final pageIdx = _undoManager.redo(doc);
    if (pageIdx == null) return;
    setState(() {
      _selectedPageIndex = null;
      _selectedFeature = null;
    });
    unawaited(_rebakePageNow(pageIdx));
  }

  Future<bool> _saveDocument() async {
    final session = _session;
    if (session == null || _saving) return false;
    setState(() => _saving = true);
    try {
      await session.save();
      _undoManager.markSaved();
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Saved ${session.document.fileName}.cmusic'),
            duration: const Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return true;
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Save failed: $e'),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return false;
    }
  }

  Future<bool> _confirmCanLeave() async {
    if (!_undoManager.isDirty) return true;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unsaved Changes'),
        content: const Text('Save your edits to this .cmusic file before leaving?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('cancel'),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('discard'),
            child: const Text('Discard', style: TextStyle(color: Color(0xFFFF6B6B))),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('save'),
            child: const Text('Save & Continue'),
          ),
        ],
      ),
    );
    if (choice == 'discard') return true;
    if (choice == 'save') return await _saveDocument();
    return false;
  }

  Future<void> _confirmAndExit() async {
    final ok = await _confirmCanLeave();
    if (ok && mounted) {
      Navigator.of(context).pop();
    }
  }

  void _openScoreSwitcher() {
    if (_siblingPaths.length <= 1) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => ScoreSwitcherSheet(
        scorePaths: _siblingPaths,
        currentPath: widget.filePath,
        onSelectPath: (path) => unawaited(_switchToScore(path)),
      ),
    );
  }

  Future<void> _switchToScore(String path) async {
    if (p.equals(path, widget.filePath)) return;
    final ok = await _confirmCanLeave();
    if (!ok || !mounted) return;
    final ext = p.extension(path).toLowerCase();
    final Widget nextScreen = ext == '.pdf'
        ? PdfReaderScreen(
            filePath: path,
            settings: widget.settings,
            siblingPaths: _siblingPaths,
          )
        : CmusicReaderScreen(
            filePath: path,
            settings: widget.settings,
            siblingPaths: _siblingPaths,
          );
    Navigator.of(context).pushReplacement(
      PageRouteBuilder<void>(
        pageBuilder: (_, _, _) => nextScreen,
        transitionDuration: const Duration(milliseconds: 160),
        transitionsBuilder: (_, animation, _, child) =>
            FadeTransition(opacity: animation, child: child),
      ),
    );
  }

  void _openDisplaySettings() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => DisplaySettingsSheet(
        settings: widget.settings,
        showReaderControls: true,
      ),
    );
  }

  StaveFocusArea? get _activeFocusArea {
    if (!widget.settings.staveFocusMode || _mode != ReaderMode.view || _staveAreas.isEmpty) {
      return null;
    }
    return _staveAreas[_currentStaveIndex.clamp(0, _staveAreas.length - 1)];
  }

  void _focusStaveIndex(int index, {bool animate = true}) {
    if (_staveAreas.isEmpty) return;
    final clamped = index.clamp(0, _staveAreas.length - 1);
    final area = _staveAreas[clamped];
    setState(() {
      _currentStaveIndex = clamped;
      _currentPage = area.pageIndex;
    });
    _preloadAround(area.pageIndex, bakeNow: true);
    _verticalViewportKey.currentState?.focusStaveArea(area, animate: animate);
    _imageVersion.value++;
  }

  void _stepStave(int delta) {
    if (_staveAreas.isEmpty) {
      _stepPage(delta);
      return;
    }
    _focusStaveIndex(_currentStaveIndex + delta, animate: true);
  }

  void _handleVoiceCommand(VoiceCommand cmd) {
    if (!mounted) return;
    final isNext = cmd == VoiceCommand.next;
    _voiceBannerTimer?.cancel();
    setState(() => _voiceBannerText = isNext ? 'Next →' : '← Back');
    _voiceBannerTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _voiceBannerText = null);
    });

    if (widget.settings.horizontalStaveStrip && _stripSegments.isNotEmpty) {
      _stepStripSegment(isNext ? 1 : -1);
    } else if (widget.settings.staveFocusMode && _staveAreas.isNotEmpty) {
      _stepStave(isNext ? 1 : -1);
    } else {
      _stepPage(isNext ? 1 : -1);
    }
  }

  void _jumpToStripSegment(int index, {bool animate = true}) {
    if (_stripSegments.isEmpty) return;
    final clamped = index.clamp(0, _stripSegments.length - 1);
    final seg = _stripSegments[clamped];
    setState(() {
      _currentStripIndex = clamped;
      _currentPage = seg.pageIndex;
    });
    _preloadAround(seg.pageIndex, bakeNow: true);
    _stripViewportKey.currentState?.jumpToSegment(clamped, animate: animate);
    if (_scoreTimeline.isNotEmpty) {
      final firstEv = _scoreTimeline.indexWhere((e) => e.segmentIndex >= clamped);
      if (firstEv >= 0) {
        _musicFollowService.syncToEventIndex(firstEv);
      }
    }
  }

  void _stepStripSegment(int delta) {
    if (_stripSegments.isEmpty) return;
    final sec = _activePracticeSection;
    if (sec != null && !_pickingSectionStart && !_pickingSectionEnd) {
      final minSeg = sec.start.segmentIndex.clamp(0, _stripSegments.length - 1);
      final maxSeg = sec.end.segmentIndex.clamp(0, _stripSegments.length - 1);
      final next = _currentStripIndex + delta;
      if (delta > 0 && next > maxSeg) {
        _handleManualSectionLoopWrapped();
        _stripViewportKey.currentState?.scrollToPosition(sec.start, animate: true);
        return;
      }
      if (delta < 0 && next < minSeg) {
        _jumpToStripSegment(maxSeg, animate: true);
        return;
      }
    }
    _jumpToStripSegment(_currentStripIndex + delta, animate: true);
  }

  (int, int)? _resolveActiveLoopBounds() {
    final sec = _activePracticeSection;
    if (sec == null || _scoreTimeline.isEmpty) return null;
    return sec.resolveTimelineBounds(_scoreTimeline);
  }

  void _applyPracticeSection(PracticeSection? section) {
    final normalized = (section != null && _stripSegments.isNotEmpty)
        ? section.normalizedForSegments(_stripSegments.length)
        : null;
    setState(() {
      _activePracticeSection = normalized;
      _sectionLoopCount = 0;
      _pickingSectionStart = false;
      _pickingSectionEnd = false;
      _draftSectionStart = null;
    });
    final loopBounds = _resolveActiveLoopBounds();
    _musicFollowService.setLoopBounds(loopBounds?.$1, loopBounds?.$2);
    _audioSyncService.setPracticeSectionLoop(normalized, _scoreTimeline);
    if (normalized != null) {
      _stripViewportKey.currentState?.scrollToPosition(normalized.start, animate: true);
      if (loopBounds != null) {
        _musicFollowService.syncToEventIndex(loopBounds.$1);
      }
    }
    _imageVersion.value++;
  }

  void _openPracticeSectionSheet() {
    if (_stripSegments.isEmpty) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => PracticeSectionSheet(
        settings: widget.settings,
        filePath: widget.filePath,
        segments: _stripSegments,
        currentPage: _currentPage,
        currentStripIndex: _currentStripIndex,
        activeSection: _activePracticeSection,
        loopCount: _sectionLoopCount,
        onSelectSection: _applyPracticeSection,
        onStartCustomPick: _beginCustomSectionPick,
      ),
    );
  }

  void _beginCustomSectionPick() {
    setState(() {
      _pickingSectionStart = true;
      _pickingSectionEnd = false;
      _draftSectionStart = null;
    });
    _imageVersion.value++;
  }

  void _cancelCustomSectionPick() {
    setState(() {
      _pickingSectionStart = false;
      _pickingSectionEnd = false;
      _draftSectionStart = null;
    });
    _imageVersion.value++;
  }

  void _handleStripPointPicked(StripPosition pos) {
    if (_pickingSectionStart) {
      setState(() {
        _draftSectionStart = pos;
        _pickingSectionStart = false;
        _pickingSectionEnd = true;
      });
      _imageVersion.value++;
      return;
    }
    if (_pickingSectionEnd && _draftSectionStart != null) {
      final start = _draftSectionStart!;
      setState(() {
        _pickingSectionEnd = false;
      });
      unawaited(_promptSaveCustomSection(start, pos));
    }
  }

  Future<void> _promptSaveCustomSection(StripPosition a, StripPosition b) async {
    final existingCount = widget.settings.savedPracticeSectionsFor(widget.filePath).length;
    final draft = PracticeSection.custom(
      id: 'sec_${DateTime.now().microsecondsSinceEpoch}',
      name: 'Section ${existingCount + 1}',
      a: a,
      b: b,
      segmentCount: _stripSegments.length,
    );
    final controller = TextEditingController(text: draft.name);
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Save Practice Section'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              draft.describeRange(_stripSegments),
              style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Section Name',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => Navigator.of(ctx).pop('save'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('cancel'),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('once'),
            child: const Text('Loop Once'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('save'),
            child: const Text('Save & Loop'),
          ),
        ],
      ),
    );
    final enteredName = controller.text.trim();
    controller.dispose();

    if (!mounted || action == null || action == 'cancel') {
      setState(() => _draftSectionStart = null);
      _imageVersion.value++;
      return;
    }
    final finalized = draft.copyWith(
      name: enteredName.isNotEmpty ? enteredName : draft.name,
    );
    if (action == 'save') {
      await widget.settings.savePracticeSection(widget.filePath, finalized);
    }
    if (mounted) {
      _applyPracticeSection(finalized);
    }
  }

  void _handleManualSectionLoopWrapped() {
    if (!mounted) return;
    setState(() => _sectionLoopCount++);
    final bounds = _resolveActiveLoopBounds();
    if (bounds != null) {
      _musicFollowService.syncToEventIndex(bounds.$1);
    }
  }

  void _handleMusicLoopWrapped(ScoreBeatEvent startEvent) {
    if (!mounted) return;
    setState(() => _sectionLoopCount++);
  }

  void _handleMusicEventTracked(ScoreBeatEvent event) {
    if (!mounted || !widget.settings.horizontalStaveStrip) return;
    if (event.segmentIndex != _currentStripIndex || event.pageIndex != _currentPage) {
      setState(() {
        _currentStripIndex = event.segmentIndex.clamp(0, math.max(0, _stripSegments.length - 1));
        _currentPage = event.pageIndex;
      });
      _preloadAround(event.pageIndex, bakeNow: true);
    }
    _stripViewportKey.currentState?.scrollToEvent(event, animate: true);
    _imageVersion.value++;
  }

  Future<void> _toggleMusicFollow() async {
    if (_musicFollowService.isActive) {
      await _musicFollowService.stop();
      return;
    }
    if (!MusicFollowService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Live microphone music auto-scroll is available on Android.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (_scoreTimeline.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No labeled notes found in this score to follow.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    // Stop Vosk voice commands or audio playback if running so they don't compete.
    if (_voiceService.isActive) {
      await _voiceService.stop();
    }
    if (_audioSyncService.isPlaying) {
      await _audioSyncService.pause();
    }
    if (!widget.settings.horizontalStaveStrip) {
      await widget.settings.setHorizontalStaveStrip(true);
    }
    final loopBounds = _resolveActiveLoopBounds();
    var startIdx = _stripViewportKey.currentState?.findClosestEventAtPlayhead() ?? 0;
    if (loopBounds != null && (startIdx < loopBounds.$1 || startIdx > loopBounds.$2)) {
      startIdx = loopBounds.$1;
    }
    await _musicFollowService.start(
      timeline: _scoreTimeline,
      initialIndex: startIdx,
      loopStartIndex: loopBounds?.$1,
      loopEndIndex: loopBounds?.$2,
    );
    if (mounted && _musicFollowService.isActive && startIdx < _scoreTimeline.length) {
      _stripViewportKey.currentState?.scrollToEvent(_scoreTimeline[startIdx], animate: true);
    }
  }

  Future<void> _pickAndLoadAudio() async {
    if (!AudioSyncService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Audio file sync & video export is available on Android.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    final pickedPath = await AudioSyncService.pickAudioFile();
    if (pickedPath == null || !mounted) return;

    if (_musicFollowService.isActive) {
      await _musicFollowService.stop();
    }
    if (_voiceService.isActive) {
      await _voiceService.stop();
    }
    if (!widget.settings.horizontalStaveStrip) {
      await widget.settings.setHorizontalStaveStrip(true);
    }

    final ok = await _audioSyncService.loadAndAlignAudio(
      audioPath: pickedPath,
      timeline: _scoreTimeline,
      activeSection: _activePracticeSection,
    );
    if (ok && mounted) {
      _stripViewportKey.currentState?.scrollToFractionalEvent(0.0);
    }
  }

  Future<void> _openVideoExportSheet() async {
    final doc = _session?.document;
    if (doc == null || _stripSegments.isEmpty) return;
    if (!_audioSyncService.hasAudio) {
      await _pickAndLoadAudio();
      if (!mounted || !_audioSyncService.hasAudio) return;
    }
    if (_audioSyncService.isPlaying) {
      await _audioSyncService.pause();
    }
    if (!mounted) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => VideoExportSheet(
        scoreName: doc.fileName,
        audioService: _audioSyncService,
        activeSection: _activePracticeSection,
        onStartExport: ({
          required int width,
          required int height,
          required bool showPlayhead,
          required bool showPlayedNoteBoxes,
          required bool exportSectionOnly,
          required void Function(VideoExportProgress) onProgress,
        }) =>
            _exportScrollingScoreVideo(
          doc: doc,
          width: width,
          height: height,
          showPlayhead: showPlayhead,
          showPlayedNoteBoxes: showPlayedNoteBoxes,
          exportSectionOnly: exportSectionOnly,
          onProgress: onProgress,
        ),
      ),
    );
  }

  /// Bake all needed score pages (using current color scheme) to temp PNGs and run native MP4 export.
  Future<VideoExportResult> _exportScrollingScoreVideo({
    required CmusicDocument doc,
    required int width,
    required int height,
    required bool showPlayhead,
    required bool showPlayedNoteBoxes,
    required bool exportSectionOnly,
    required void Function(VideoExportProgress) onProgress,
  }) async {
    final session = _session;
    if (session == null) {
      throw StateError('Score is not loaded.');
    }

    final tempRoot = await getTemporaryDirectory();
    final pagesDir = Directory(
      p.join(tempRoot.path, 'cmusic_vid_pages_${DateTime.now().millisecondsSinceEpoch}'),
    );
    await pagesDir.create(recursive: true);

    try {
      final neededPages = _stripSegments.map((s) => s.pageIndex).toSet().toList()..sort();
      final pagePaths = <int, String>{};
      final colorsOn = widget.settings.colorsEnabled;
      final scheme = widget.settings.activeScheme;

      for (var i = 0; i < neededPages.length; i++) {
        final pageIdx = neededPages[i];
        onProgress(
          VideoExportProgress(
            progress: 0.02 * ((i + 1) / math.max(1, neededPages.length)),
            stage: 'Preparing page ${i + 1} of ${neededPages.length}...',
          ),
        );
        final rawBytes = session.readPageImageBytes(pageIdx);
        if (rawBytes == null) continue;

        final outFile = File(p.join(pagesDir.path, 'page_$pageIdx.png'));
        if (!colorsOn) {
          await outFile.writeAsBytes(rawBytes);
          pagePaths[pageIdx] = outFile.path;
        } else {
          final cachedBaked = _bakedImages[pageIdx];
          ui.Image? tempBase;
          ui.Image? tempBaked;
          try {
            ui.Image targetImg;
            if (cachedBaked != null) {
              targetImg = cachedBaked;
            } else {
              final codec = await ui.instantiateImageCodec(rawBytes);
              final frame = await codec.getNextFrame();
              codec.dispose();
              tempBase = frame.image;
              tempBaked = await SheetMusicPainter.bakeColoredPage(
                tempBase,
                doc.pages[pageIdx],
                scheme,
              );
              targetImg = tempBaked;
            }
            final byteData = await targetImg.toByteData(format: ui.ImageByteFormat.png);
            if (byteData != null) {
              await outFile.writeAsBytes(byteData.buffer.asUint8List());
              pagePaths[pageIdx] = outFile.path;
            }
          } finally {
            tempBaked?.dispose();
            tempBase?.dispose();
          }
        }
      }

      return await _audioSyncService.exportScrollingVideo(
        scoreName: doc.fileName,
        segments: _stripSegments,
        timeline: _scoreTimeline,
        pageImagePaths: pagePaths,
        width: width,
        height: height,
        showPlayhead: showPlayhead,
        showPlayedNoteBoxes: showPlayedNoteBoxes,
        sectionOnly: exportSectionOnly ? _activePracticeSection : null,
        onProgress: onProgress,
      );
    } finally {
      try {
        if (await pagesDir.exists()) {
          await pagesDir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  void _openStavePaddingSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => ListenableBuilder(
        listenable: widget.settings,
        builder: (ctx, _) {
          final theme = Theme.of(ctx);
          final pct = (widget.settings.staveVerticalPadding * 100).round();
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 22),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 12),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Stave Top & Bottom Padding',
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Text(
                        '$pct%',
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: theme.colorScheme.primary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Increase padding to keep high or low ledger-line notes visible above and below each stave.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Slider(
                    value: widget.settings.staveVerticalPadding,
                    min: 0.0,
                    max: 1.0,
                    divisions: 20,
                    label: '$pct%',
                    onChanged: widget.settings.setStaveVerticalPadding,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _toggleVoiceControl() async {
    if (_voiceService.isActive) {
      await _voiceService.stop();
      return;
    }
    if (_musicFollowService.isActive) {
      await _musicFollowService.stop();
    }
    if (!VoiceCommandService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Offline Vosk voice control is available on Android & iOS.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    final cached = await VoiceCommandService.isModelCached();
    if (!cached && mounted) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Download Offline Voice Model'),
          content: const Text(
            'CheatMusic uses an offline Vosk English speech model (~40 MB) to listen for '
            '"next" and "back" hands-free.\n\n'
            'It downloads once and works 100% offline afterwards.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Download & Start'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }

    // Automatically turn on Stave Focus Mode if in landscape phone orientation so "next"
    // advances smoothly grand-staff by grand-staff.
    if (mounted) {
      final sz = MediaQuery.sizeOf(context);
      if (sz.width > sz.height &&
          sz.shortestSide < 600 &&
          !widget.settings.staveFocusMode &&
          !widget.settings.horizontalStaveStrip) {
        await widget.settings.setStaveFocusMode(true);
      }
    }
    await _voiceService.start();
  }

  void _handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.pageDown ||
        key == LogicalKeyboardKey.space) {
      if (widget.settings.horizontalStaveStrip) {
        _stepStripSegment(1);
      } else if (widget.settings.staveFocusMode) {
        _stepStave(1);
      } else {
        _stepPage(1);
      }
    } else if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.pageUp) {
      if (widget.settings.horizontalStaveStrip) {
        _stepStripSegment(-1);
      } else if (widget.settings.staveFocusMode) {
        _stepStave(-1);
      } else {
        _stepPage(-1);
      }
    } else if (key == LogicalKeyboardKey.escape) {
      if (_selectedFeature != null) {
        _clearSelection();
      } else if (_fullScreen) {
        _setFullScreen(false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_undoManager.isDirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          unawaited(_confirmAndExit());
        }
      },
      child: ListenableBuilder(
        listenable: widget.settings,
        builder: (context, _) {
          final doc = _session?.document;
          final size = MediaQuery.sizeOf(context);
          final useSideRail = size.width >= 720;
          final showInspector = _selectedFeature != null && _mode != ReaderMode.view;
          final showTopBar = _hudVisible || _mode != ReaderMode.view;
          final showBottomBar = _hudVisible && !showInspector;

          return KeyboardListener(
            focusNode: _keyboardFocusNode,
            autofocus: true,
            onKeyEvent: _handleKeyEvent,
            child: Scaffold(
              backgroundColor: const Color(0xFF14161A),
              body: Column(
                children: [
                  if (doc != null && _mode != ReaderMode.view) ...[
                    _buildTopBar(context, doc),
                    if (_mode == ReaderMode.add)
                      AddModeBar(
                        category: _addCategory,
                        noteType: _addNoteType,
                        accidentalType: _addAccidentalType,
                        onCategoryChanged: (c) => setState(() => _addCategory = c),
                        onNoteTypeChanged: (t) => setState(() => _addNoteType = t),
                        onAccidentalTypeChanged: (t) => setState(() => _addAccidentalType = t),
                      ),
                  ],
                  Expanded(
                    child: Stack(
                      children: [
                        if (_loading)
                          const Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CircularProgressIndicator(),
                                SizedBox(height: 16),
                                Text('Opening score...',
                                    style: TextStyle(color: Colors.white70)),
                              ],
                            ),
                          )
                        else if (_loadError != null || doc == null)
                          _buildErrorState(context)
                        else
                          _buildReaderCanvas(context, doc),

                        // Overlay top HUD in View Mode (floats over sheet)
                        if (doc != null && _mode == ReaderMode.view)
                          Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            child: IgnorePointer(
                              ignoring: !showTopBar,
                              child: AnimatedSlide(
                                duration: const Duration(milliseconds: 200),
                                curve: Curves.easeOut,
                                offset: showTopBar ? Offset.zero : const Offset(0, -1.05),
                                child: _buildTopBar(context, doc),
                              ),
                            ),
                          ),

                        // Floating Section Start/End Picker banner
                        if (doc != null && (_pickingSectionStart || _pickingSectionEnd))
                          Positioned(
                            top: (showTopBar && _mode == ReaderMode.view)
                                ? (size.width < 760 ? 112 : 72)
                                : 12,
                            left: 12,
                            right: 12,
                            child: SafeArea(
                              child: Center(
                                child: _buildSectionPickerBanner(context),
                              ),
                            ),
                          ),

                        // Floating Voice Control or Music Follow status pill (visible even in Full Screen)
                        if (doc != null &&
                            (_voiceService.isActive ||
                                _voiceService.state == VoiceServiceState.error ||
                                _musicFollowService.isActive ||
                                _musicFollowService.state == MusicFollowState.error))
                          Positioned(
                            top: (showTopBar && _mode == ReaderMode.view)
                                ? (size.width < 760 ? 112 : 72)
                                : 12,
                            left: 12,
                            right: (showInspector && useSideRail && !_inspectorOnLeft) ? 312 : 12,
                            child: SafeArea(
                              child: Align(
                                alignment: Alignment.topRight,
                                child: (_musicFollowService.isActive ||
                                        _musicFollowService.state == MusicFollowState.error)
                                    ? _buildMusicFollowPill(context)
                                    : _buildVoicePill(context),
                              ),
                            ),
                          ),

                        // Bottom HUD bar (hidden while phone EditInspector is open)
                        if (doc != null)
                          Positioned(
                            bottom: 0,
                            left: 0,
                            right: 0,
                            child: IgnorePointer(
                              ignoring: !showBottomBar && !_audioSyncService.hasAudio,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_audioSyncService.hasAudio && _mode == ReaderMode.view)
                                    _buildAudioSyncBar(context),
                                  IgnorePointer(
                                    ignoring: !showBottomBar,
                                    child: AnimatedSlide(
                                      duration: const Duration(milliseconds: 200),
                                      curve: Curves.easeOut,
                                      offset: showBottomBar ? Offset.zero : const Offset(0, 1.05),
                                      child: showBottomBar
                                          ? _buildBottomBar(context, doc)
                                          : const SizedBox.shrink(),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),

                        // Floating EditInspector: overlays opposite edge on wide screens
                        // (left side if editing on right, right side if editing on left)
                        // or bottom edge on narrow screens so the sheet NEVER shifts!
                        if (showInspector && !useSideRail)
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: 0,
                            child: _buildInspector(isSideRail: false),
                          ),
                        if (showInspector && useSideRail)
                          Positioned(
                            top: 0,
                            left: _inspectorOnLeft ? 0 : null,
                            right: _inspectorOnLeft ? null : 0,
                            bottom: 0,
                            child: _buildInspector(isSideRail: true),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildInspector({required bool isSideRail}) {
    return EditInspector(
      feature: _selectedFeature!,
      colorScheme: widget.settings.activeScheme,
      isSideRail: isSideRail,
      dockOnLeft: _inspectorOnLeft,
      onSetLetter: _onSetLetter,
      onSetAccidental: _onSetAccidental,
      onNudgeBorder: _onNudgeBorder,
      onNudgeCenter: _onNudgeCenter,
      onResetCenter: _onResetCenter,
      onDelete: _onDeleteSelected,
      onClose: _clearSelection,
    );
  }

  Widget _buildErrorState(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, color: Colors.redAccent, size: 48),
            const SizedBox(height: 12),
            Text(
              'Could not open .cmusic file',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(color: Colors.white),
            ),
            const SizedBox(height: 8),
            Text(
              _loadError ?? 'Unknown error',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white60),
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Back to Library'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReaderCanvas(BuildContext context, CmusicDocument doc) {
    final total = doc.pages.length;
    if (total == 0) {
      return const Center(
        child: Text('No pages found in this score.', style: TextStyle(color: Colors.white70)),
      );
    }

    if (widget.settings.horizontalStaveStrip &&
        _mode == ReaderMode.view &&
        _stripSegments.isNotEmpty) {
      return HorizontalStaveStripViewport(
        key: _stripViewportKey,
        segments: _stripSegments,
        timeline: _scoreTimeline,
        activeEventIndex: _audioSyncService.hasAudio
            ? _audioSyncService.currentEventIndex
            : (_musicFollowService.isActive ? _musicFollowService.currentEventIndex : null),
        showPlayedNoteBoxes: widget.settings.showPlayedNoteBoxes,
        matchedEventIndices: _audioSyncService.hasAudio
            ? _audioSyncService.playedEventIndices
            : _musicFollowService.matchedEventIndices,
        skippedEventIndices:
            _audioSyncService.hasAudio ? const {} : _musicFollowService.skippedEventIndices,
        activeSection: _activePracticeSection,
        pickingStartAnchor: _pickingSectionEnd ? _draftSectionStart : null,
        isPickingPoint: _pickingSectionStart || _pickingSectionEnd,
        onStripPointPicked: _handleStripPointPicked,
        onSectionLoopWrapped: _handleManualSectionLoopWrapped,
        imageVersion: _imageVersion,
        imageForPage: _displayImageForPage,
        requestPage: (idx) => unawaited(_ensureBaseDecoded(idx)),
        onCenterTap: _toggleHud,
        onInteractionChanged: (active) {
          _isActivelyScrolling = active;
          if (!active && widget.settings.colorsEnabled && _scrubbingPage == null) {
            unawaited(_drainBakeQueue());
          }
        },
        onPositionChanged: (segIndex, pageIndex) {
          if (segIndex != _currentStripIndex || pageIndex != _currentPage) {
            setState(() {
              _currentStripIndex = segIndex;
              _currentPage = pageIndex;
            });
            _preloadAround(pageIndex, bakeNow: !_isActivelyScrolling);
          }
        },
        onManualScrollToEvent: (evIdx) {
          _musicFollowService.syncToEventIndex(evIdx);
        },
      );
    }

    if (widget.settings.continuousScroll) {
      return _ContinuousSheetViewport(
        key: _verticalViewportKey,
        document: doc,
        mode: _mode,
        autoCenter: widget.settings.autoCenterByBarlines,
        staveFocusMode: widget.settings.staveFocusMode && _mode == ReaderMode.view,
        activeFocusArea: _activeFocusArea,
        selectedPageIndex: _selectedPageIndex,
        selectedFeature: _selectedFeature,
        imageVersion: _imageVersion,
        imageForPage: _displayImageForPage,
        requestPage: (idx) => unawaited(_ensureBaseDecoded(idx)),
        onCenterTap: _toggleHud,
        onStaveEdgeStep: _stepStave,
        onScrollSettled: () {
          if (widget.settings.staveFocusMode &&
              _mode == ReaderMode.view &&
              _staveAreas.isNotEmpty &&
              _scrubbingPage == null) {
            final closest = _verticalViewportKey.currentState?.findClosestStaveIndex(_staveAreas);
            if (closest != null) {
              _focusStaveIndex(closest, animate: true);
            }
          }
        },
        onEditTap: _handleCanvasTapInEditMode,
        onAddBoxDrawn: _onAddBoxDrawn,
        onInteractionChanged: (active) {
          _isActivelyScrolling = active;
          if (!active && widget.settings.colorsEnabled && _scrubbingPage == null) {
            unawaited(_drainBakeQueue());
          }
        },
        onPageChanged: (newPage) {
          if (_scrubbingPage != null) return;
          if (newPage != _currentPage) {
            setState(() => _currentPage = newPage);
            _preloadAround(newPage, bakeNow: !_isActivelyScrolling);
          }
        },
      );
    }

    final spread = _isTwoPageSpread(context);
    final slotCount = spread ? (total + 1) ~/ 2 : total;

    return PageView.builder(
      controller: _pageController,
      physics: _mode == ReaderMode.add
          ? const NeverScrollableScrollPhysics()
          : const PageScrollPhysics(),
      itemCount: slotCount,
      onPageChanged: (slot) {
        final newPage = spread ? slot * 2 : slot;
        setState(() => _currentPage = newPage.clamp(0, total - 1));
        _preloadAround(_currentPage);
      },
      itemBuilder: (context, slot) {
        if (!spread) {
          unawaited(_ensureBaseDecoded(slot));
          return _HorizontalSheetPage(
            key: ValueKey('page_$slot'),
            pageIndex: slot,
            pageData: doc.pages[slot],
            image: _displayImageForPage(slot),
            mode: _mode,
            autoCenter: widget.settings.autoCenterByBarlines,
            selectedFeature: _selectedPageIndex == slot ? _selectedFeature : null,
            onCenterTap: _toggleHud,
            onLeftEdgeTap: () => _stepPage(-1),
            onRightEdgeTap: () => _stepPage(1),
            onEditTap: _handleCanvasTapInEditMode,
            onAddBoxDrawn: _onAddBoxDrawn,
          );
        }
        final leftIdx = slot * 2;
        final rightIdx = leftIdx + 1;
        unawaited(_ensureBaseDecoded(leftIdx));
        if (rightIdx < total) unawaited(_ensureBaseDecoded(rightIdx));

        return Row(
          children: [
            Expanded(
              child: _HorizontalSheetPage(
                key: ValueKey('spread_l_$leftIdx'),
                pageIndex: leftIdx,
                pageData: doc.pages[leftIdx],
                image: _displayImageForPage(leftIdx),
                mode: _mode,
                autoCenter: widget.settings.autoCenterByBarlines,
                selectedFeature: _selectedPageIndex == leftIdx ? _selectedFeature : null,
                onCenterTap: _toggleHud,
                onLeftEdgeTap: () => _stepPage(-1),
                onRightEdgeTap: () => _stepPage(1),
                onEditTap: _handleCanvasTapInEditMode,
                onAddBoxDrawn: _onAddBoxDrawn,
              ),
            ),
            Container(width: 2, color: Colors.black54),
            Expanded(
              child: rightIdx < total
                  ? _HorizontalSheetPage(
                      key: ValueKey('spread_r_$rightIdx'),
                      pageIndex: rightIdx,
                      pageData: doc.pages[rightIdx],
                      image: _displayImageForPage(rightIdx),
                      mode: _mode,
                      autoCenter: widget.settings.autoCenterByBarlines,
                      selectedFeature:
                          _selectedPageIndex == rightIdx ? _selectedFeature : null,
                      onCenterTap: _toggleHud,
                      onLeftEdgeTap: () => _stepPage(-1),
                      onRightEdgeTap: () => _stepPage(1),
                      onEditTap: _handleCanvasTapInEditMode,
                      onAddBoxDrawn: _onAddBoxDrawn,
                    )
                  : const SizedBox.expand(),
            ),
          ],
        );
      },
    );
  }

  Widget _buildTopBar(BuildContext context, CmusicDocument doc) {
    final width = MediaQuery.sizeOf(context).width;
    final isCompact = width < 760;
    final showEditActions = _mode != ReaderMode.view || _undoManager.isDirty;

    final modeSwitcher = SegmentedButton<ReaderMode>(
      showSelectedIcon: false,
      style: ButtonStyle(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: isCompact ? 8 : 12),
        ),
      ),
      segments: const [
        ButtonSegment(value: ReaderMode.view, label: Text('View', style: TextStyle(fontSize: 12))),
        ButtonSegment(value: ReaderMode.edit, label: Text('Edit', style: TextStyle(fontSize: 12))),
        ButtonSegment(value: ReaderMode.add, label: Text('Add', style: TextStyle(fontSize: 12))),
      ],
      selected: {_mode},
      onSelectionChanged: (set) => _onModeSelected(set.first),
    );

    final editActionButtons = <Widget>[
      IconButton(
        tooltip: 'Undo',
        visualDensity: VisualDensity.compact,
        icon: Icon(
          Icons.undo_rounded,
          color: _undoManager.canUndo ? Colors.white : Colors.white24,
        ),
        onPressed: _undoManager.canUndo ? _undo : null,
      ),
      IconButton(
        tooltip: 'Redo',
        visualDensity: VisualDensity.compact,
        icon: Icon(
          Icons.redo_rounded,
          color: _undoManager.canRedo ? Colors.white : Colors.white24,
        ),
        onPressed: _undoManager.canRedo ? _redo : null,
      ),
      Stack(
        clipBehavior: Clip.none,
        children: [
          IconButton(
            tooltip: 'Save .cmusic',
            visualDensity: VisualDensity.compact,
            icon: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(
                    Icons.save_rounded,
                    color: _undoManager.isDirty
                        ? const Color(0xFFFFB74D)
                        : Colors.white70,
                  ),
            onPressed: _saving ? null : _saveDocument,
          ),
          if (_undoManager.isDirty && !_saving)
            const Positioned(
              top: 8,
              right: 8,
              child: SizedBox(
                width: 7,
                height: 7,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(0xFFFFB74D),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ),
        ],
      ),
    ];

    final canSwitchScore = _siblingPaths.length > 1;
    final titleBlock = Expanded(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: canSwitchScore ? _openScoreSwitcher : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        doc.fileName,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                          height: 1.25,
                        ),
                      ),
                    ),
                    if (canSwitchScore) ...[
                      const SizedBox(width: 2),
                      const Icon(
                        Icons.arrow_drop_down_rounded,
                        color: Colors.white70,
                        size: 18,
                      ),
                    ],
                  ],
                ),
                Text(
                  '${doc.pages.length} page${doc.pages.length == 1 ? '' : 's'}'
                  '${_undoManager.isDirty ? ' • Unsaved' : ''}',
                  style: TextStyle(
                    color: _undoManager.isDirty
                        ? const Color(0xFFFFB74D)
                        : Colors.white.withValues(alpha: 0.6),
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final rightControls = <Widget>[
      if (_mode == ReaderMode.view)
        IconButton(
          tooltip: _audioSyncService.hasAudio
              ? 'Change Audio File'
              : 'Sync Audio File & Export Video',
          visualDensity: VisualDensity.compact,
          icon: Icon(
            Icons.audiotrack_rounded,
            color: _audioSyncService.hasAudio
                ? const Color(0xFF00E5FF)
                : Colors.white,
          ),
          onPressed: _pickAndLoadAudio,
        ),
      if (_mode == ReaderMode.view)
        IconButton(
          tooltip: _voiceService.isActive
              ? 'Stop Voice Control'
              : 'Voice Control ("next" / "back")',
          visualDensity: VisualDensity.compact,
          icon: Icon(
            _voiceService.isListening
                ? Icons.mic_rounded
                : _voiceService.isActive
                    ? Icons.mic_off_rounded
                    : Icons.mic_none_rounded,
            color: _voiceService.isListening
                ? const Color(0xFF00E676)
                : _voiceService.isActive
                    ? const Color(0xFFFFB74D)
                    : Colors.white,
          ),
          onPressed: _toggleVoiceControl,
        ),
      IconButton(
        tooltip: 'Display & Color Scheme',
        visualDensity: VisualDensity.compact,
        icon: const Icon(Icons.tune_rounded, color: Colors.white),
        onPressed: _openDisplaySettings,
      ),
      IconButton(
        tooltip: _fullScreen ? 'Exit Full Screen' : 'Full Screen',
        visualDensity: VisualDensity.compact,
        icon: Icon(
          _fullScreen
              ? Icons.fullscreen_exit_rounded
              : Icons.fullscreen_rounded,
          color: Colors.white,
        ),
        onPressed: () => _setFullScreen(!_fullScreen),
      ),
    ];

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xEB181B20),
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: isCompact
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        IconButton(
                          tooltip: 'Back to Library',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                          onPressed: _confirmAndExit,
                        ),
                        titleBlock,
                        ...rightControls,
                      ],
                    ),
                    const SizedBox(height: 2),
                    LayoutBuilder(
                      builder: (context, constraints) {
                        return SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(minWidth: constraints.maxWidth),
                            child: Row(
                              mainAxisAlignment: showEditActions
                                  ? MainAxisAlignment.spaceBetween
                                  : MainAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(left: 6),
                                  child: modeSwitcher,
                                ),
                                if (showEditActions) ...[
                                  const SizedBox(width: 8),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: editActionButtons,
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                )
              : Row(
                  children: [
                    IconButton(
                      tooltip: 'Back to Library',
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                      onPressed: _confirmAndExit,
                    ),
                    titleBlock,
                    const SizedBox(width: 4),
                    modeSwitcher,
                    if (showEditActions) ...editActionButtons,
                    ...rightControls,
                  ],
                ),
        ),
      ),
    );
  }

  Widget _buildVoicePill(BuildContext context) {
    final st = _voiceService.state;
    final flash = _voiceBannerText;

    Color bg = const Color(0xE0181B20);
    Color accent = const Color(0xFF00E676);
    String label;
    Widget leading;

    if (flash != null) {
      bg = const Color(0xEB00C853);
      accent = Colors.black;
      label = flash;
      leading = const Icon(Icons.bolt_rounded, size: 16, color: Colors.black);
    } else if (st == VoiceServiceState.downloadingModel ||
        st == VoiceServiceState.loadingModel) {
      accent = const Color(0xFF40C4FF);
      label = _voiceService.statusMessage;
      leading = const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF40C4FF)),
      );
    } else if (st == VoiceServiceState.listening) {
      label = 'Say "next" / "back"';
      leading = const Icon(Icons.mic_rounded, size: 16, color: Color(0xFF00E676));
    } else if (st == VoiceServiceState.paused) {
      accent = const Color(0xFFFFB74D);
      label = 'Voice paused (tap to resume)';
      leading = const Icon(Icons.mic_off_rounded, size: 16, color: Color(0xFFFFB74D));
    } else {
      accent = const Color(0xFFFF6B6B);
      label = _voiceService.statusMessage.isNotEmpty
          ? _voiceService.statusMessage
          : 'Voice error';
      leading = const Icon(Icons.error_outline_rounded, size: 16, color: Color(0xFFFF6B6B));
    }

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(20),
      elevation: 4,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () {
          if (st == VoiceServiceState.listening || st == VoiceServiceState.paused) {
            unawaited(_voiceService.togglePause());
          } else if (st == VoiceServiceState.error) {
            unawaited(_voiceService.stop());
          }
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: accent.withValues(alpha: 0.45)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              leading,
              const SizedBox(width: 7),
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 220),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: flash != null ? Colors.black : Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              if (st == VoiceServiceState.listening || st == VoiceServiceState.paused) ...[
                const SizedBox(width: 4),
                GestureDetector(
                  onTap: () => unawaited(_voiceService.stop()),
                  child: const Icon(Icons.close_rounded, size: 15, color: Colors.white60),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  String _formatAudioTime(int ms) {
    final totalSec = (ms / 1000).floor().clamp(0, 359999);
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  Widget _buildAudioSyncBar(BuildContext context) {
    final svc = _audioSyncService;
    final analyzing = svc.isAnalyzing;
    final isErr = svc.state == AudioSyncState.error;
    final dur = math.max(1, svc.durationMs);
    final pos = svc.positionMs.clamp(0, dur);

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xF0151A22),
        border: Border(
          top: BorderSide(color: const Color(0xFF00E5FF).withValues(alpha: 0.35)),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(10, 6, 8, 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              if (analyzing)
                const Padding(
                  padding: EdgeInsets.all(8),
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF00E5FF)),
                  ),
                )
              else
                IconButton(
                  tooltip: svc.isPlaying ? 'Pause Audio' : 'Play Synced Audio',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    svc.isPlaying ? Icons.pause_circle_filled_rounded : Icons.play_circle_filled_rounded,
                    color: isErr ? const Color(0xFFFF6B6B) : const Color(0xFF00E5FF),
                    size: 28,
                  ),
                  onPressed: isErr ? null : () => unawaited(svc.togglePlayPause()),
                ),
              const SizedBox(width: 4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      svc.audioName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      analyzing || isErr
                          ? svc.statusMessage
                          : '${_formatAudioTime(pos)} / ${_formatAudioTime(svc.durationMs)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: isErr ? const Color(0xFFFF6B6B) : Colors.white70,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              if (!analyzing && !isErr)
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                  onPressed: _openVideoExportSheet,
                  icon: const Icon(Icons.videocam_rounded, size: 16),
                  label: const Text('Video', style: TextStyle(fontSize: 11.5)),
                ),
              IconButton(
                tooltip: 'Select Different Audio File',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.folder_open_rounded, size: 18, color: Colors.white70),
                onPressed: analyzing ? null : _pickAndLoadAudio,
              ),
              IconButton(
                tooltip: 'Close Audio Sync',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close_rounded, size: 18, color: Colors.white70),
                onPressed: () => unawaited(svc.unload()),
              ),
            ],
          ),
          if (!analyzing && !isErr && svc.durationMs > 0)
            SizedBox(
              height: 24,
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 2.5,
                  thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                  overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                ),
                child: Slider(
                  value: pos.toDouble(),
                  min: 0,
                  max: dur.toDouble(),
                  onChanged: (v) => unawaited(svc.seekTo(v.round())),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSectionPickerBanner(BuildContext context) {
    final isStart = _pickingSectionStart;
    final accent = isStart ? const Color(0xFF00E676) : const Color(0xFFFFB74D);
    return Material(
      color: const Color(0xEB181B20),
      borderRadius: BorderRadius.circular(14),
      elevation: 6,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: accent.withValues(alpha: 0.7)),
        ),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.center,
          children: [
            Icon(
              isStart ? Icons.first_page_rounded : Icons.last_page_rounded,
              size: 18,
              color: accent,
            ),
            Text(
              isStart
                  ? 'Step 1/2: Tap score for Loop START'
                  : 'Step 2/2: Tap score for Loop END',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: accent,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              onPressed: () {
                final pos = _stripViewportKey.currentState?.getCurrentPlayheadPosition();
                if (pos != null) _handleStripPointPicked(pos);
              },
              child: const Text('Use Here', style: TextStyle(fontSize: 12)),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: Colors.white70,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              onPressed: _cancelCustomSectionPick,
              child: const Text('Cancel', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMusicFollowPill(BuildContext context) {
    final isErr = _musicFollowService.state == MusicFollowState.error;
    final pitch = _musicFollowService.detectedPitchLabel;
    final accent = isErr ? const Color(0xFFFF6B6B) : const Color(0xFF00E5FF);
    final label = isErr
        ? (_musicFollowService.statusMessage.isNotEmpty
            ? _musicFollowService.statusMessage
            : 'Mic follow error')
        : (pitch.isNotEmpty ? 'Following • ♪ $pitch' : 'Listening for music...');

    return Material(
      color: const Color(0xE0181B20),
      borderRadius: BorderRadius.circular(20),
      elevation: 4,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => unawaited(_musicFollowService.stop()),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: accent.withValues(alpha: 0.5)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isErr ? Icons.error_outline_rounded : Icons.graphic_eq_rounded,
                size: 16,
                color: accent,
              ),
              const SizedBox(width: 7),
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 220),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              const Icon(Icons.close_rounded, size: 15, color: Colors.white60),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar(BuildContext context, CmusicDocument doc) {
    final total = doc.pages.length;
    final inStripMode = widget.settings.horizontalStaveStrip &&
        _mode == ReaderMode.view &&
        _stripSegments.isNotEmpty;
    final focusArea = inStripMode ? null : _activeFocusArea;
    final inStaveFocus = focusArea != null;
    final isCompact = MediaQuery.sizeOf(context).width < (inStripMode ? 900 : 680);
    final safeStripIdx = inStripMode
        ? _currentStripIndex.clamp(0, _stripSegments.length - 1)
        : 0;
    final statusLabel = inStripMode
        ? 'Stave ${safeStripIdx + 1}/${_stripSegments.length} • P${_stripSegments[safeStripIdx].pageIndex + 1}'
        : inStaveFocus
            ? 'Row ${focusArea.rowIndex + 1}/${focusArea.rowsOnPage} • P${focusArea.pageIndex + 1}'
            : 'Page ${_currentPage + 1} of $total';

    final prevBtn = IconButton(
      tooltip: inStripMode
          ? 'Previous Stave'
          : inStaveFocus
              ? 'Previous Grand Staff'
              : 'Previous Page',
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.chevron_left_rounded, color: Colors.white),
      onPressed: inStripMode
          ? (safeStripIdx > 0 ? () => _stepStripSegment(-1) : null)
          : inStaveFocus
              ? (_currentStaveIndex > 0 ? () => _stepStave(-1) : null)
              : (_currentPage > 0 ? () => _stepPage(-1) : null),
    );

    final nextBtn = IconButton(
      tooltip: inStripMode
          ? 'Next Stave'
          : inStaveFocus
              ? 'Next Grand Staff'
              : 'Next Page',
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.chevron_right_rounded, color: Colors.white),
      onPressed: inStripMode
          ? (safeStripIdx < _stripSegments.length - 1 ? () => _stepStripSegment(1) : null)
          : inStaveFocus
              ? (_currentStaveIndex < _staveAreas.length - 1 ? () => _stepStave(1) : null)
              : (_currentPage < total - 1 ? () => _stepPage(1) : null),
    );

    final sliderWidget = inStripMode
        ? (_stripSegments.length > 1
            ? Slider(
                value: safeStripIdx
                    .toDouble()
                    .clamp(0, (_stripSegments.length - 1).toDouble()),
                min: 0,
                max: (_stripSegments.length - 1).toDouble(),
                divisions: _stripSegments.length - 1,
                label:
                    'Stave ${safeStripIdx + 1} (P${_stripSegments[safeStripIdx].pageIndex + 1})',
                onChanged: (val) => _jumpToStripSegment(val.round(), animate: false),
              )
            : const SizedBox.shrink())
        : inStaveFocus
            ? (_staveAreas.length > 1
                ? Slider(
                    value: _currentStaveIndex
                        .toDouble()
                        .clamp(0, (_staveAreas.length - 1).toDouble()),
                    min: 0,
                    max: (_staveAreas.length - 1).toDouble(),
                    divisions: _staveAreas.length - 1,
                    label: 'Row ${focusArea.rowIndex + 1} (P${focusArea.pageIndex + 1})',
                    onChanged: (val) => _focusStaveIndex(val.round(), animate: false),
                  )
                : const SizedBox.shrink())
            : (total > 1
                ? Slider(
                    value: (_scrubbingPage ?? _currentPage)
                        .toDouble()
                        .clamp(0, (total - 1).toDouble()),
                    min: 0,
                    max: (total - 1).toDouble(),
                    divisions: total - 1,
                    label: '${(_scrubbingPage ?? _currentPage) + 1}',
                    onChangeStart: (val) {
                      setState(() => _scrubbingPage = val.round());
                    },
                    onChanged: (val) => _goToPage(val.round(), isScrubbing: true),
                    onChangeEnd: (val) => _goToPage(val.round(), isScrubbing: false),
                  )
                : const SizedBox.shrink());

    final stripChip = FilterChip(
      label: const Text('Horizontal Scroll', style: TextStyle(fontSize: 11)),
      selected: widget.settings.horizontalStaveStrip,
      onSelected: widget.settings.setHorizontalStaveStrip,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.view_carousel_outlined,
        size: 15,
        color: widget.settings.horizontalStaveStrip
            ? Theme.of(context).colorScheme.primary
            : Colors.white60,
      ),
    );

    final micFollowChip = FilterChip(
      label: const Text('Mic Follow', style: TextStyle(fontSize: 11)),
      selected: _musicFollowService.isActive,
      onSelected: (_) => unawaited(_toggleMusicFollow()),
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.graphic_eq_rounded,
        size: 15,
        color: _musicFollowService.isActive
            ? const Color(0xFF00E5FF)
            : Colors.white60,
      ),
    );

    final paddingChip = ActionChip(
      label: Text(
        'Pad ${(widget.settings.staveVerticalPadding * 100).round()}%',
        style: const TextStyle(fontSize: 11),
      ),
      onPressed: _openStavePaddingSheet,
      visualDensity: VisualDensity.compact,
      avatar: const Icon(Icons.height_rounded, size: 15, color: Colors.white70),
    );

    final boxesChip = FilterChip(
      label: const Text('Boxes', style: TextStyle(fontSize: 11)),
      selected: widget.settings.showPlayedNoteBoxes,
      onSelected: widget.settings.setShowPlayedNoteBoxes,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.check_box_outline_blank_rounded,
        size: 15,
        color: widget.settings.showPlayedNoteBoxes
            ? const Color(0xFF00E676)
            : Colors.white60,
      ),
    );

    final staveSnapChip = FilterChip(
      label: const Text('Stave-Snap', style: TextStyle(fontSize: 11)),
      selected: widget.settings.staveFocusMode,
      onSelected: widget.settings.setStaveFocusMode,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.view_agenda_outlined,
        size: 15,
        color: widget.settings.staveFocusMode
            ? Theme.of(context).colorScheme.primary
            : Colors.white60,
      ),
    );

    final autoFitChip = FilterChip(
      label: const Text('Auto-Fit', style: TextStyle(fontSize: 11)),
      selected: widget.settings.autoCenterByBarlines,
      onSelected: widget.settings.setAutoCenterByBarlines,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.center_focus_strong_rounded,
        size: 15,
        color: widget.settings.autoCenterByBarlines
            ? Theme.of(context).colorScheme.primary
            : Colors.white60,
      ),
    );

    final activeLoop = _activePracticeSection;
    final loopChip = FilterChip(
      label: Text(
        activeLoop == null
            ? 'Loop'
            : 'Loop: ${activeLoop.name}${_sectionLoopCount > 0 ? ' (${_sectionLoopCount + 1})' : ''}',
        style: const TextStyle(fontSize: 11),
      ),
      selected: activeLoop != null,
      onSelected: (_) => _openPracticeSectionSheet(),
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        activeLoop != null ? Icons.repeat_on_rounded : Icons.repeat_rounded,
        size: 15,
        color: activeLoop != null ? const Color(0xFF00E676) : Colors.white60,
      ),
    );

    final audioChip = ActionChip(
      label: Text(
        _audioSyncService.hasAudio ? 'Change Audio' : 'Audio',
        style: const TextStyle(fontSize: 11),
      ),
      onPressed: _pickAndLoadAudio,
      visualDensity: VisualDensity.compact,
      avatar: Icon(
        Icons.audiotrack_rounded,
        size: 15,
        color: _audioSyncService.hasAudio ? const Color(0xFF00E5FF) : Colors.white70,
      ),
    );

    final videoChip = ActionChip(
      label: const Text('Video', style: TextStyle(fontSize: 11)),
      onPressed: _openVideoExportSheet,
      visualDensity: VisualDensity.compact,
      avatar: const Icon(Icons.videocam_outlined, size: 15, color: Colors.white70),
    );

    final modeChips = inStripMode
        ? <Widget>[stripChip, loopChip, micFollowChip, audioChip, videoChip, boxesChip, paddingChip]
        : <Widget>[stripChip, staveSnapChip, autoFitChip];

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xE6181B20),
        border: Border(
          top: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: isCompact
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        prevBtn,
                        Expanded(child: sliderWidget),
                        nextBtn,
                      ],
                    ),
                    SizedBox(
                      width: double.infinity,
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: Text(
                              statusLabel,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.w500,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: modeChips,
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : Row(
                  children: [
                    prevBtn,
                    Text(
                      statusLabel,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w500,
                        fontSize: 12,
                      ),
                    ),
                    Expanded(child: sliderWidget),
                    nextBtn,
                    const SizedBox(width: 4),
                    Flexible(
                      flex: 0,
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: modeChips,
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

/// Lightweight camera + live Add-Mode drag overlay notifier driving
/// [_ContinuousSheetCanvasPainter] directly with ZERO setState during scroll/zoom/draw.
class _ViewportCamera extends ChangeNotifier {
  double zoom = 1.0;
  double scrollY = 0.0;
  double panX = 0.0;

  // Live Add-Mode drag-box state (in native page image coordinates).
  int? drawPageIndex;
  Offset? drawStartImg;
  Offset? drawEndImg;
  Offset? drawFingerScreen;

  void update({required double zoom, required double scrollY, required double panX}) {
    if (this.zoom == zoom && this.scrollY == scrollY && this.panX == panX) return;
    this.zoom = zoom;
    this.scrollY = scrollY;
    this.panX = panX;
    notifyListeners();
  }

  void updateDraw({
    required int? pageIndex,
    required Offset? startImg,
    required Offset? endImg,
    required Offset? fingerScreen,
  }) {
    drawPageIndex = pageIndex;
    drawStartImg = startImg;
    drawEndImg = endImg;
    drawFingerScreen = fingerScreen;
    notifyListeners();
  }

  void clearDraw() {
    if (drawPageIndex == null) return;
    drawPageIndex = null;
    drawStartImg = null;
    drawEndImg = null;
    drawFingerScreen = null;
    notifyListeners();
  }
}

/// Unified 120 FPS vertical scroll + pinch-to-zoom + Edit/Add + Stave Focus canvas viewport.
class _ContinuousSheetViewport extends StatefulWidget {
  final CmusicDocument document;
  final ReaderMode mode;
  final bool autoCenter;
  final bool staveFocusMode;
  final StaveFocusArea? activeFocusArea;
  final int? selectedPageIndex;
  final CmusicFeature? selectedFeature;
  final ValueListenable<int> imageVersion;
  final ui.Image? Function(int pageIndex) imageForPage;
  final void Function(int pageIndex) requestPage;
  final VoidCallback onCenterTap;
  final ValueChanged<int> onStaveEdgeStep;
  final VoidCallback onScrollSettled;
  final void Function(int pageIndex, Offset imgPos, double hitPadImg, double screenFracX) onEditTap;
  final void Function(int pageIndex, Rect imgRect, double screenFracX) onAddBoxDrawn;
  final ValueChanged<bool> onInteractionChanged;
  final ValueChanged<int> onPageChanged;

  const _ContinuousSheetViewport({
    super.key,
    required this.document,
    required this.mode,
    required this.autoCenter,
    required this.staveFocusMode,
    required this.activeFocusArea,
    required this.selectedPageIndex,
    required this.selectedFeature,
    required this.imageVersion,
    required this.imageForPage,
    required this.requestPage,
    required this.onCenterTap,
    required this.onStaveEdgeStep,
    required this.onScrollSettled,
    required this.onEditTap,
    required this.onAddBoxDrawn,
    required this.onInteractionChanged,
    required this.onPageChanged,
  });

  @override
  State<_ContinuousSheetViewport> createState() => _ContinuousSheetViewportState();
}

class _ContinuousSheetViewportState extends State<_ContinuousSheetViewport>
    with TickerProviderStateMixin {
  static const double _pageGap = 10.0;
  static const double _minZoom = 1.0;
  static const double _maxZoom = 5.0;

  final _ViewportCamera _camera = _ViewportCamera();

  double _gestureStartZoom = 1.0;
  double _gestureDocAnchorX = 0.0;
  double _gestureDocAnchorY = 0.0;
  bool _wasPinching = false;
  bool _isDrawingBox = false;
  bool _pendingScrollSnap = false;
  Offset? _doubleTapPos;

  late List<MusicHorizontalBounds> _cachedBounds;
  late List<double> _nativeWidths;
  late List<double> _nativeHeights;

  Size _layoutViewport = Size.zero;
  bool? _layoutAutoCenter;
  List<Rect> _normCropRects = [];
  List<double> _baseHeights = [];
  List<double> _baseTops = [];
  double _baseTotalHeight = 0.0;
  int _reportedPage = 0;

  late final AnimationController _flingController;
  AnimationController? _zoomAnimController;

  @override
  void initState() {
    super.initState();
    _initDocumentBounds();
    _flingController = AnimationController.unbounded(vsync: this)
      ..addListener(_onFlingTick)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed || status == AnimationStatus.dismissed) {
          widget.onInteractionChanged(false);
          if (_pendingScrollSnap) {
            _pendingScrollSnap = false;
            widget.onScrollSettled();
          }
        }
      });
  }

  @override
  void didUpdateWidget(covariant _ContinuousSheetViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.document != widget.document) {
      _initDocumentBounds();
      _layoutViewport = Size.zero;
    }
    if (oldWidget.autoCenter != widget.autoCenter) {
      _layoutAutoCenter = null;
    }
    if (oldWidget.mode != widget.mode && _isDrawingBox) {
      _isDrawingBox = false;
      _camera.clearDraw();
    }
  }

  @override
  void dispose() {
    _flingController.dispose();
    _zoomAnimController?.dispose();
    _camera.dispose();
    super.dispose();
  }

  void _initDocumentBounds() {
    final pages = widget.document.pages;
    _nativeWidths = List<double>.filled(pages.length, 1654.0);
    _nativeHeights = List<double>.filled(pages.length, 2339.0);
    _cachedBounds = List<MusicHorizontalBounds>.generate(pages.length, (i) {
      final page = pages[i];
      final w = page.width > 0 ? page.width.toDouble() : 1654.0;
      final h = page.height > 0 ? page.height.toDouble() : 2339.0;
      _nativeWidths[i] = w;
      _nativeHeights[i] = h;
      return MusicHorizontalBounds.fromPage(page, imageWidth: w, imageHeight: h);
    });
  }

  void _stopAnimations() {
    if (_flingController.isAnimating) _flingController.stop();
    if (_zoomAnimController?.isAnimating == true) _zoomAnimController!.stop();
  }

  void _onFlingTick() {
    final z = _camera.zoom;
    final maxY = _maxScrollY(z);
    final nextY = _flingController.value.clamp(0.0, maxY);
    _camera.update(zoom: z, scrollY: nextY, panX: _camera.panX);
    _updateVisiblePageReport();
    if ((_flingController.value <= 0 && nextY == 0) ||
        (_flingController.value >= maxY && nextY == maxY)) {
      _flingController.stop();
      widget.onInteractionChanged(false);
      if (_pendingScrollSnap) {
        _pendingScrollSnap = false;
        widget.onScrollSettled();
      }
    }
  }

  void _ensureLayout(Size viewport) {
    if (_layoutViewport == viewport && _layoutAutoCenter == widget.autoCenter) {
      return;
    }

    // Preserve exact document anchor (page + vertical fraction) across resizes/rotations.
    int? anchorPage;
    double anchorFracY = 0.0;
    if (_baseTops.isNotEmpty && _layoutViewport.height > 0) {
      final centerDocY = (_camera.scrollY + _layoutViewport.height * 0.5) / _camera.zoom;
      int p = 0;
      for (var i = 0; i < _baseTops.length; i++) {
        if (_baseTops[i] <= centerDocY) {
          p = i;
        } else {
          break;
        }
      }
      anchorPage = p;
      anchorFracY = ((centerDocY - _baseTops[p]) / math.max(1.0, _baseHeights[p])).clamp(0.0, 1.0);
    }

    _layoutViewport = viewport;
    _layoutAutoCenter = widget.autoCenter;

    final n = _cachedBounds.length;
    final vw = math.max(1.0, viewport.width);
    _normCropRects = List<Rect>.filled(n, const Rect.fromLTWH(0, 0, 1, 1));
    _baseHeights = List<double>.filled(n, 0.0);
    _baseTops = List<double>.filled(n, 0.0);

    double y = 0.0;
    for (var i = 0; i < n; i++) {
      final w = _nativeWidths[i];
      final h = _nativeHeights[i];
      final bounds = _cachedBounds[i];
      double cropW = w;
      if (widget.autoCenter && bounds.isTight) {
        _normCropRects[i] = Rect.fromLTRB(bounds.left / w, 0.0, bounds.right / w, 1.0);
        cropW = bounds.contentWidth;
      } else {
        _normCropRects[i] = const Rect.fromLTWH(0.0, 0.0, 1.0, 1.0);
      }
      final pageH = vw * (h / math.max(1.0, cropW));
      _baseTops[i] = y;
      _baseHeights[i] = pageH;
      y += pageH + _pageGap;
    }
    _baseTotalHeight = math.max(0.0, y - (n > 0 ? _pageGap : 0.0));

    final z = _camera.zoom;
    double nextScrollY = _camera.scrollY;
    if (anchorPage != null && anchorPage < _baseTops.length) {
      final newCenterDocY = _baseTops[anchorPage] + anchorFracY * _baseHeights[anchorPage];
      nextScrollY = newCenterDocY * z - viewport.height * 0.5;
    }
    _camera.update(
      zoom: z,
      scrollY: nextScrollY.clamp(0.0, _maxScrollY(z)),
      panX: _camera.panX.clamp(0.0, _maxPanX(z)),
    );
  }

  double _maxPanX(double zoom) => math.max(0.0, _layoutViewport.width * (zoom - 1.0));

  double _maxScrollY(double zoom) =>
      math.max(0.0, _baseTotalHeight * zoom - _layoutViewport.height);

  /// Map a screen-local position to `(pageIndex, nativeImagePos, imgPxPerScreenPx)`.
  (int, Offset, double)? _screenToPage(Offset screenPos) {
    if (_baseTops.isEmpty || _layoutViewport.isEmpty) return null;
    final z = _camera.zoom;
    final scaledW = _layoutViewport.width * z;
    final docY = (_camera.scrollY + screenPos.dy) / z;

    for (var i = 0; i < _baseTops.length; i++) {
      final top = _baseTops[i];
      final h = _baseHeights[i];
      if (docY >= top && docY <= top + h) {
        final norm = _normCropRects[i];
        final nativeW = _nativeWidths[i];
        final nativeH = _nativeHeights[i];
        final fracX = ((screenPos.dx + _camera.panX) / scaledW).clamp(0.0, 1.0);
        final fracY = ((docY - top) / math.max(1.0, h)).clamp(0.0, 1.0);
        final imgX = (norm.left + fracX * norm.width) * nativeW;
        final imgY = (norm.top + fracY * norm.height) * nativeH;
        final imgPxPerScreenPx = (norm.width * nativeW) / math.max(1.0, scaledW);
        return (i, Offset(imgX, imgY), imgPxPerScreenPx);
      }
    }
    return null;
  }

  /// Convert a screen position clamped onto a specific [pageIndex] (used while dragging a box).
  Offset _screenToSpecificPage(int pageIndex, Offset screenPos) {
    final z = _camera.zoom;
    final scaledW = _layoutViewport.width * z;
    final top = _baseTops[pageIndex];
    final h = _baseHeights[pageIndex];
    final norm = _normCropRects[pageIndex];
    final nativeW = _nativeWidths[pageIndex];
    final nativeH = _nativeHeights[pageIndex];
    final docY = (_camera.scrollY + screenPos.dy) / z;
    final fracX = ((screenPos.dx + _camera.panX) / scaledW).clamp(0.0, 1.0);
    final fracY = ((docY - top) / math.max(1.0, h)).clamp(0.0, 1.0);
    return Offset(
      ((norm.left + fracX * norm.width) * nativeW).clamp(0.0, nativeW - 1),
      ((norm.top + fracY * norm.height) * nativeH).clamp(0.0, nativeH - 1),
    );
  }

  void jumpToPage(int pageIndex) {
    if (_baseTops.isEmpty) return;
    _pendingScrollSnap = false;
    _stopAnimations();
    final idx = pageIndex.clamp(0, _baseTops.length - 1);
    final z = _camera.zoom;
    final targetY = (_baseTops[idx] * z).clamp(0.0, _maxScrollY(z));
    _reportedPage = idx;
    _camera.update(zoom: z, scrollY: targetY, panX: _camera.panX);
  }

  /// Find the [StaveFocusArea] closest to the current vertical center of the viewport.
  int findClosestStaveIndex(List<StaveFocusArea> areas) {
    if (areas.isEmpty || _baseTops.isEmpty) return 0;
    final centerDocY = (_camera.scrollY + _layoutViewport.height / 2.0) / _camera.zoom;
    int pageIdx = 0;
    for (var i = 0; i < _baseTops.length; i++) {
      if (_baseTops[i] <= centerDocY) {
        pageIdx = i;
      } else {
        break;
      }
    }
    final fracY = ((centerDocY - _baseTops[pageIdx]) / math.max(1.0, _baseHeights[pageIdx]))
        .clamp(0.0, 1.0);
    final nativeY = fracY * _nativeHeights[pageIdx];
    return StaveFocusFraming.findClosestIndex(areas, pageIdx, nativeY);
  }

  /// Smoothly center the viewport vertically on [area.centerY] (using barline row centers).
  void focusStaveArea(StaveFocusArea area, {bool animate = true}) {
    if (_baseTops.isEmpty || _layoutViewport.isEmpty) return;
    final pIdx = area.pageIndex.clamp(0, _baseTops.length - 1);
    _pendingScrollSnap = false;
    _stopAnimations();

    // Reset horizontal pan and zoom cleanly to 1.0 so the auto-centered grand staff fills width.
    const targetZoom = 1.0;
    const targetPanX = 0.0;
    final fracY = (area.centerY / math.max(1.0, _nativeHeights[pIdx])).clamp(0.0, 1.0);
    final docCenterY = _baseTops[pIdx] + fracY * _baseHeights[pIdx];
    final targetScrollY =
        (docCenterY * targetZoom - _layoutViewport.height / 2.0).clamp(0.0, _maxScrollY(targetZoom));

    _reportedPage = pIdx;
    if (!animate) {
      _camera.update(zoom: targetZoom, scrollY: targetScrollY, panX: targetPanX);
      return;
    }

    final startZoom = _camera.zoom;
    final startScrollY = _camera.scrollY;
    final startPanX = _camera.panX;
    _zoomAnimController?.dispose();
    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 160),
    );
    final curve = CurvedAnimation(parent: _zoomAnimController!, curve: Curves.easeOutCubic);
    curve.addListener(() {
      final t = curve.value;
      _camera.update(
        zoom: ui.lerpDouble(startZoom, targetZoom, t)!,
        scrollY: ui.lerpDouble(startScrollY, targetScrollY, t)!,
        panX: ui.lerpDouble(startPanX, targetPanX, t)!,
      );
    });
    _zoomAnimController!.forward();
  }

  void _updateVisiblePageReport() {
    if (_baseTops.isEmpty) return;
    final probeDocY = (_camera.scrollY + _layoutViewport.height * 0.35) / _camera.zoom;
    int lo = 0;
    int hi = _baseTops.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (_baseTops[mid] <= probeDocY) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    if (lo != _reportedPage) {
      _reportedPage = lo;
      widget.onPageChanged(lo);
    }
  }

  void _onTapUp(TapUpDetails details) {
    if (widget.mode == ReaderMode.view) {
      if (widget.staveFocusMode && _layoutViewport.width > 0) {
        final x = details.localPosition.dx;
        if (x < _layoutViewport.width * 0.16) {
          widget.onStaveEdgeStep(-1);
          return;
        }
        if (x > _layoutViewport.width * 0.84) {
          widget.onStaveEdgeStep(1);
          return;
        }
      }
      widget.onCenterTap();
      return;
    }
    // In Edit or Add mode, tapping selects an existing note/accidental (or deselects empty space).
    final hit = _screenToPage(details.localPosition);
    if (hit != null) {
      final (pageIdx, imgPos, imgPxPerScreenPx) = hit;
      final hitPadImg = math.max(8.0, 18.0 * imgPxPerScreenPx);
      final screenFracX = (details.localPosition.dx / math.max(1.0, _layoutViewport.width)).clamp(0.0, 1.0);
      widget.onEditTap(pageIdx, imgPos, hitPadImg, screenFracX);
    }
  }

  void _onScaleStart(ScaleStartDetails details) {
    _stopAnimations();
    widget.onInteractionChanged(true);

    // In Add Mode, 1-finger drag draws a new bounding box; 2 fingers pan/zoom!
    if (widget.mode == ReaderMode.add && details.pointerCount == 1) {
      final hit = _screenToPage(details.localFocalPoint);
      if (hit != null) {
        final (pageIdx, imgPos, _) = hit;
        _isDrawingBox = true;
        _wasPinching = false;
        _camera.updateDraw(
          pageIndex: pageIdx,
          startImg: imgPos,
          endImg: imgPos,
          fingerScreen: details.localFocalPoint,
        );
        return;
      }
    }

    _isDrawingBox = false;
    _camera.clearDraw();
    _gestureStartZoom = _camera.zoom;
    _wasPinching = details.pointerCount >= 2;
    _pendingScrollSnap = !_wasPinching && widget.staveFocusMode;
    _gestureDocAnchorX = (_camera.panX + details.localFocalPoint.dx) / _camera.zoom;
    _gestureDocAnchorY = (_camera.scrollY + details.localFocalPoint.dy) / _camera.zoom;
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    // If a 2nd finger lands while drawing, cancel the box and switch to pinch-zoom seamlessly.
    if (_isDrawingBox && details.pointerCount >= 2) {
      _isDrawingBox = false;
      _camera.clearDraw();
      _gestureStartZoom = _camera.zoom;
      _wasPinching = true;
      _gestureDocAnchorX = (_camera.panX + details.localFocalPoint.dx) / _camera.zoom;
      _gestureDocAnchorY = (_camera.scrollY + details.localFocalPoint.dy) / _camera.zoom;
      return;
    }

    if (_isDrawingBox && _camera.drawPageIndex != null) {
      final endImg = _screenToSpecificPage(_camera.drawPageIndex!, details.localFocalPoint);
      _camera.updateDraw(
        pageIndex: _camera.drawPageIndex,
        startImg: _camera.drawStartImg,
        endImg: endImg,
        fingerScreen: details.localFocalPoint,
      );
      return;
    }

    if (details.pointerCount >= 2) {
      _wasPinching = true;
      _pendingScrollSnap = false;
    }
    final nextZoom = (_gestureStartZoom * details.scale).clamp(_minZoom, _maxZoom);
    final nextPanX =
        (_gestureDocAnchorX * nextZoom - details.localFocalPoint.dx).clamp(0.0, _maxPanX(nextZoom));
    final nextScrollY =
        (_gestureDocAnchorY * nextZoom - details.localFocalPoint.dy).clamp(0.0, _maxScrollY(nextZoom));

    _camera.update(zoom: nextZoom, scrollY: nextScrollY, panX: nextPanX);
    _updateVisiblePageReport();
  }

  void _onScaleEnd(ScaleEndDetails details) {
    if (_isDrawingBox) {
      _isDrawingBox = false;
      final pIdx = _camera.drawPageIndex;
      final s = _camera.drawStartImg;
      final e = _camera.drawEndImg;
      final finger = _camera.drawFingerScreen;
      _camera.clearDraw();
      widget.onInteractionChanged(false);
      if (pIdx != null && s != null && e != null) {
        final rect = Rect.fromPoints(s, e);
        if (rect.width >= 4 && rect.height >= 4) {
          final fracX = finger != null
              ? (finger.dx / math.max(1.0, _layoutViewport.width)).clamp(0.0, 1.0)
              : 0.5;
          widget.onAddBoxDrawn(pIdx, rect, fracX);
        }
      }
      return;
    }

    if (_wasPinching) {
      _wasPinching = false;
      _pendingScrollSnap = false;
      widget.onInteractionChanged(false);
      return;
    }
    final vy = details.velocity.pixelsPerSecond.dy;
    if (widget.staveFocusMode) {
      // In Stave-Snap mode: no scroll inertia — snap immediately on finger lift.
      // A quick flick steps directly to the next/previous stave; a slow drag snaps to closest.
      _pendingScrollSnap = false;
      widget.onInteractionChanged(false);
      if (vy < -280) {
        widget.onStaveEdgeStep(1);
      } else if (vy > 280) {
        widget.onStaveEdgeStep(-1);
      } else {
        widget.onScrollSettled();
      }
      return;
    }

    if (vy.abs() > 100) {
      final sim = FrictionSimulation(0.06, _camera.scrollY, -vy);
      _flingController.animateWith(sim);
    } else {
      widget.onInteractionChanged(false);
      if (_pendingScrollSnap) {
        _pendingScrollSnap = false;
        widget.onScrollSettled();
      }
    }
  }

  void _onDoubleTap() {
    if (widget.mode == ReaderMode.add) return;
    _stopAnimations();
    final tap = _doubleTapPos ?? Offset(_layoutViewport.width / 2, _layoutViewport.height / 2);
    final startZoom = _camera.zoom;
    final startPanX = _camera.panX;
    final startScrollY = _camera.scrollY;
    final docX = (startPanX + tap.dx) / startZoom;
    final docY = (startScrollY + tap.dy) / startZoom;

    final targetZoom = startZoom > 1.25 ? 1.0 : 2.2;
    final targetPanX = (docX * targetZoom - tap.dx).clamp(0.0, _maxPanX(targetZoom));
    final targetScrollY = (docY * targetZoom - tap.dy).clamp(0.0, _maxScrollY(targetZoom));

    _zoomAnimController?.dispose();
    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    );
    final curve = CurvedAnimation(parent: _zoomAnimController!, curve: Curves.easeOutCubic);
    curve.addListener(() {
      final t = curve.value;
      _camera.update(
        zoom: ui.lerpDouble(startZoom, targetZoom, t)!,
        scrollY: ui.lerpDouble(startScrollY, targetScrollY, t)!,
        panX: ui.lerpDouble(startPanX, targetPanX, t)!,
      );
      _updateVisiblePageReport();
    });
    _zoomAnimController!.forward();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.biggest;
        if (viewport.isEmpty) return const SizedBox.shrink();
        _ensureLayout(viewport);

        return Listener(
          onPointerSignal: (event) {
            if (event is PointerScrollEvent) {
              _stopAnimations();
              final z = _camera.zoom;
              final nextY = (_camera.scrollY + event.scrollDelta.dy).clamp(0.0, _maxScrollY(z));
              _camera.update(zoom: z, scrollY: nextY, panX: _camera.panX);
              _updateVisiblePageReport();
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: _onTapUp,
            onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
            onDoubleTap: _onDoubleTap,
            onScaleStart: _onScaleStart,
            onScaleUpdate: _onScaleUpdate,
            onScaleEnd: _onScaleEnd,
            child: ClipRect(
              child: CustomPaint(
                size: viewport,
                isComplex: true,
                willChange: true,
                painter: _ContinuousSheetCanvasPainter(
                  camera: _camera,
                  imageVersion: widget.imageVersion,
                  baseTops: _baseTops,
                  baseHeights: _baseHeights,
                  normCropRects: _normCropRects,
                  nativeWidths: _nativeWidths,
                  nativeHeights: _nativeHeights,
                  activeFocusArea: widget.activeFocusArea,
                  selectedPageIndex: widget.selectedPageIndex,
                  selectedFeature: widget.selectedFeature,
                  imageForPage: widget.imageForPage,
                  requestPage: widget.requestPage,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Direct GPU canvas painter drawing visible pre-baked pages, Edit Mode selection box/crosshair,
/// Add Mode live drag box, and the 3× finger-offset circular magnifier loupe at 60–120 FPS.
class _ContinuousSheetCanvasPainter extends CustomPainter {
  final _ViewportCamera camera;
  final ValueListenable<int> imageVersion;
  final List<double> baseTops;
  final List<double> baseHeights;
  final List<Rect> normCropRects;
  final List<double> nativeWidths;
  final List<double> nativeHeights;
  final StaveFocusArea? activeFocusArea;
  final int? selectedPageIndex;
  final CmusicFeature? selectedFeature;
  final ui.Image? Function(int pageIndex) imageForPage;
  final void Function(int pageIndex) requestPage;

  static final Paint _imgPaint = Paint()..filterQuality = FilterQuality.low;
  static final Paint _loupeImgPaint = Paint()..filterQuality = FilterQuality.medium;
  static final Paint _placeholderPaint = Paint()..color = const Color(0xFF1F2329);

  _ContinuousSheetCanvasPainter({
    required this.camera,
    required this.imageVersion,
    required this.baseTops,
    required this.baseHeights,
    required this.normCropRects,
    required this.nativeWidths,
    required this.nativeHeights,
    required this.activeFocusArea,
    required this.selectedPageIndex,
    required this.selectedFeature,
    required this.imageForPage,
    required this.requestPage,
  }) : super(repaint: Listenable.merge([camera, imageVersion]));

  /// Map a native page-image point to viewport screen coordinates.
  Offset _pageToScreen(int i, Offset imgPt, Size viewport) {
    final z = camera.zoom;
    final scaledW = viewport.width * z;
    final norm = normCropRects[i];
    final nw = nativeWidths[i];
    final nh = nativeHeights[i];
    final fx = ((imgPt.dx / nw) - norm.left) / math.max(1e-6, norm.width);
    final fy = ((imgPt.dy / nh) - norm.top) / math.max(1e-6, norm.height);
    final sx = fx * scaledW - camera.panX;
    final sy = (baseTops[i] + fy * baseHeights[i]) * z - camera.scrollY;
    return Offset(sx, sy);
  }

  Rect _pageRectToScreen(int i, Rect r, Size viewport) {
    final tl = _pageToScreen(i, r.topLeft, viewport);
    final br = _pageToScreen(i, r.bottomRight, viewport);
    return Rect.fromPoints(tl, br);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final n = baseTops.length;
    if (n == 0 || size.isEmpty) return;

    final zoom = camera.zoom;
    final scrollY = camera.scrollY;
    final panX = camera.panX;
    final scaledWidth = size.width * zoom;

    final minDocY = scrollY / zoom;
    int lo = 0;
    int hi = n - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (baseTops[mid] + baseHeights[mid] < minDocY) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }

    for (var i = lo; i < n; i++) {
      final top = baseTops[i] * zoom - scrollY;
      if (top > size.height) break;
      final height = baseHeights[i] * zoom;
      if (top + height < 0) continue;

      final dst = Rect.fromLTWH(-panX, top, scaledWidth, height);
      final img = imageForPage(i);
      if (img == null) {
        canvas.drawRect(dst, _placeholderPaint);
        requestPage(i);
      } else {
        final norm = normCropRects[i];
        final iw = img.width.toDouble();
        final ih = img.height.toDouble();
        final src = Rect.fromLTRB(norm.left * iw, norm.top * ih, norm.right * iw, norm.bottom * ih);
        canvas.drawImageRect(img, src, dst, _imgPaint);
      }

      // Draw Edit Mode selection highlight & center crosshair
      if (selectedPageIndex == i && selectedFeature != null) {
        final feat = selectedFeature!;
        final screenRect = _pageRectToScreen(i, feat.rect, size);
        final centerPt = _pageToScreen(i, feat.center.toOffset(), size);

        final fillPaint = Paint()..color = const Color(0x2200E5FF);
        final borderPaint = Paint()
          ..color = const Color(0xFF00E5FF)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.2;
        canvas.drawRect(screenRect, fillPaint);
        canvas.drawRect(screenRect.inflate(1.5), borderPaint);

        final crossPaint = Paint()
          ..color = const Color(0xFFFF4081)
          ..strokeWidth = 2.0;
        const arm = 8.0;
        canvas.drawLine(
          Offset(centerPt.dx - arm, centerPt.dy),
          Offset(centerPt.dx + arm, centerPt.dy),
          crossPaint,
        );
        canvas.drawLine(
          Offset(centerPt.dx, centerPt.dy - arm),
          Offset(centerPt.dx, centerPt.dy + arm),
          crossPaint,
        );
      }

      // Draw Add Mode live bounding box
      if (camera.drawPageIndex == i &&
          camera.drawStartImg != null &&
          camera.drawEndImg != null) {
        final dragRect = _pageRectToScreen(
          i,
          Rect.fromPoints(camera.drawStartImg!, camera.drawEndImg!),
          size,
        );
        canvas.drawRect(dragRect, Paint()..color = const Color(0x2800E676));
        canvas.drawRect(
          dragRect,
          Paint()
            ..color = const Color(0xFF00E676)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.2,
        );
      }
    }

    // Draw 3x finger-offset circular magnifier loupe while dragging in Add Mode
    if (camera.drawPageIndex != null &&
        camera.drawStartImg != null &&
        camera.drawEndImg != null &&
        camera.drawFingerScreen != null) {
      _paintMagnifierLoupe(
        canvas,
        size,
        camera.drawPageIndex!,
        camera.drawStartImg!,
        camera.drawEndImg!,
        camera.drawFingerScreen!,
      );
    }
  }

  void _paintMagnifierLoupe(
    Canvas canvas,
    Size viewport,
    int pageIndex,
    Offset startImg,
    Offset endImg,
    Offset fingerScreen,
  ) {
    final img = imageForPage(pageIndex);
    if (img == null) return;

    const radius = 62.0;
    const loupeZoom = 3.0;

    // Float 95px above the fingertip; if too close to top edge, place below/beside finger.
    double cx = fingerScreen.dx.clamp(radius + 10, viewport.width - radius - 10);
    double cy = fingerScreen.dy - 95.0;
    if (cy < radius + 10) {
      cy = (fingerScreen.dy + 95.0).clamp(radius + 10, viewport.height - radius - 10);
    }
    final loupeCenter = Offset(cx, cy);
    final loupeRect = Rect.fromCircle(center: loupeCenter, radius: radius);

    // Map native image coordinates to actual decoded/baked image pixel space.
    final sx = img.width / math.max(1.0, nativeWidths[pageIndex]);
    final sy = img.height / math.max(1.0, nativeHeights[pageIndex]);
    final imgPxPerScreenPx =
        (normCropRects[pageIndex].width * nativeWidths[pageIndex]) /
        math.max(1.0, viewport.width * camera.zoom);
    final halfSrcNative = (radius / loupeZoom) * imgPxPerScreenPx;

    final srcNative = Rect.fromCenter(
      center: endImg,
      width: halfSrcNative * 2,
      height: halfSrcNative * 2,
    );
    final srcImg = Rect.fromLTRB(
      srcNative.left * sx,
      srcNative.top * sy,
      srcNative.right * sx,
      srcNative.bottom * sy,
    );

    // Shadow behind loupe
    canvas.drawCircle(
      loupeCenter.translate(0, 3),
      radius,
      Paint()
        ..color = Colors.black54
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );

    canvas.save();
    canvas.clipPath(Path()..addOval(loupeRect));
    canvas.drawRect(loupeRect, Paint()..color = Colors.white);
    canvas.drawImageRect(img, srcImg, loupeRect, _loupeImgPaint);

    // Draw live drag box inside the magnified loupe
    final scaleToLoupe = (radius * 2) / math.max(1e-6, srcNative.width);
    final boxNative = Rect.fromPoints(startImg, endImg);
    final boxInLoupe = Rect.fromLTRB(
      loupeRect.left + (boxNative.left - srcNative.left) * scaleToLoupe,
      loupeRect.top + (boxNative.top - srcNative.top) * scaleToLoupe,
      loupeRect.left + (boxNative.right - srcNative.left) * scaleToLoupe,
      loupeRect.top + (boxNative.bottom - srcNative.top) * scaleToLoupe,
    );
    canvas.drawRect(boxInLoupe, Paint()..color = const Color(0x2800E676));
    canvas.drawRect(
      boxInLoupe,
      Paint()
        ..color = const Color(0xFF00E676)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0,
    );

    // Center crosshair at exact active corner
    final crossPaint = Paint()
      ..color = const Color(0xFFFF4081)
      ..strokeWidth = 1.5;
    canvas.drawLine(
      Offset(loupeCenter.dx - 10, loupeCenter.dy),
      Offset(loupeCenter.dx + 10, loupeCenter.dy),
      crossPaint,
    );
    canvas.drawLine(
      Offset(loupeCenter.dx, loupeCenter.dy - 10),
      Offset(loupeCenter.dx, loupeCenter.dy + 10),
      crossPaint,
    );
    canvas.restore();

    // Crisp rim
    canvas.drawCircle(
      loupeCenter,
      radius,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5,
    );
  }

  @override
  bool shouldRepaint(covariant _ContinuousSheetCanvasPainter oldDelegate) {
    return oldDelegate.baseTops != baseTops ||
        oldDelegate.baseHeights != baseHeights ||
        oldDelegate.normCropRects != normCropRects ||
        oldDelegate.activeFocusArea != activeFocusArea ||
        oldDelegate.selectedPageIndex != selectedPageIndex ||
        oldDelegate.selectedFeature != selectedFeature;
  }
}

/// Interactive single sheet page for Horizontal Page-Flip mode (with Edit/Add support).
class _HorizontalSheetPage extends StatefulWidget {
  final int pageIndex;
  final CmusicPage pageData;
  final ui.Image? image;
  final ReaderMode mode;
  final bool autoCenter;
  final CmusicFeature? selectedFeature;
  final VoidCallback onCenterTap;
  final VoidCallback onLeftEdgeTap;
  final VoidCallback onRightEdgeTap;
  final void Function(int pageIndex, Offset imgPos, double hitPadImg, double screenFracX) onEditTap;
  final void Function(int pageIndex, Rect imgRect, double screenFracX) onAddBoxDrawn;

  const _HorizontalSheetPage({
    super.key,
    required this.pageIndex,
    required this.pageData,
    required this.image,
    required this.mode,
    required this.autoCenter,
    required this.selectedFeature,
    required this.onCenterTap,
    required this.onLeftEdgeTap,
    required this.onRightEdgeTap,
    required this.onEditTap,
    required this.onAddBoxDrawn,
  });

  @override
  State<_HorizontalSheetPage> createState() => _HorizontalSheetPageState();
}

class _HorizontalSheetPageState extends State<_HorizontalSheetPage> {
  final TransformationController _transformController = TransformationController();
  Offset? _doubleTapDownPos;
  Offset? _addStartImg;
  Offset? _addEndImg;

  @override
  void dispose() {
    _transformController.dispose();
    super.dispose();
  }

  Rect _nativeCropRect(ui.Image image) {
    final nativeW = widget.pageData.width > 0 ? widget.pageData.width.toDouble() : image.width.toDouble();
    final nativeH = widget.pageData.height > 0 ? widget.pageData.height.toDouble() : image.height.toDouble();
    if (!widget.autoCenter) return Rect.fromLTWH(0, 0, nativeW, nativeH);
    final bounds = MusicHorizontalBounds.fromPage(
      widget.pageData,
      imageWidth: nativeW,
      imageHeight: nativeH,
    );
    return bounds.isTight
        ? Rect.fromLTRB(bounds.left, 0, bounds.right, nativeH)
        : Rect.fromLTWH(0, 0, nativeW, nativeH);
  }

  (Offset, double)? _viewportToNativeImg(Offset localPos, Size viewport, ui.Image image) {
    final crop = _nativeCropRect(image);
    final scenePt = _transformController.toScene(localPos);
    final fitScale = math.min(viewport.width / crop.width, viewport.height / crop.height);
    final renderedW = crop.width * fitScale;
    final renderedH = crop.height * fitScale;
    final offX = (viewport.width - renderedW) / 2.0;
    final offY = (viewport.height - renderedH) / 2.0;
    final rx = (scenePt.dx - offX) / fitScale;
    final ry = (scenePt.dy - offY) / fitScale;
    if (rx < 0 || ry < 0 || rx > crop.width || ry > crop.height) return null;
    final zoom = _transformController.value.getMaxScaleOnAxis();
    final imgPxPerScreenPx = 1.0 / math.max(1e-4, fitScale * zoom);
    return (Offset(crop.left + rx, crop.top + ry), imgPxPerScreenPx);
  }

  void _handleDoubleTap(Size viewport) {
    if (widget.mode == ReaderMode.add) return;
    final currentScale = _transformController.value.getMaxScaleOnAxis();
    if (currentScale > 1.25) {
      _transformController.value = Matrix4.identity();
      return;
    }
    final tap = _doubleTapDownPos ?? Offset(viewport.width / 2, viewport.height / 2);
    const targetScale = 2.4;
    final tx = (viewport.width / 2 - tap.dx * targetScale)
        .clamp(viewport.width - viewport.width * targetScale, 0.0);
    final ty = (viewport.height / 2 - tap.dy * targetScale)
        .clamp(viewport.height - viewport.height * targetScale, 0.0);
    _transformController.value = Matrix4.identity()
      ..translateByDouble(tx, ty, 0, 1)
      ..scaleByDouble(targetScale, targetScale, 1, 1);
  }

  @override
  Widget build(BuildContext context) {
    final image = widget.image;
    if (image == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    final nativeW = widget.pageData.width > 0 ? widget.pageData.width.toDouble() : image.width.toDouble();
    final nativeH = widget.pageData.height > 0 ? widget.pageData.height.toDouble() : image.height.toDouble();
    final cropNative = _nativeCropRect(image);
    final sx = image.width / nativeW;
    final sy = image.height / nativeH;
    final srcImg = Rect.fromLTRB(
      cropNative.left * sx,
      cropNative.top * sy,
      cropNative.right * sx,
      cropNative.bottom * sy,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.biggest;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onDoubleTapDown: (d) => _doubleTapDownPos = d.localPosition,
          onDoubleTap: () => _handleDoubleTap(viewport),
          onPanStart: widget.mode == ReaderMode.add
              ? (d) {
                  final mapped = _viewportToNativeImg(d.localPosition, viewport, image);
                  if (mapped != null) {
                    setState(() {
                      _addStartImg = mapped.$1;
                      _addEndImg = mapped.$1;
                    });
                  }
                }
              : null,
          onPanUpdate: widget.mode == ReaderMode.add
              ? (d) {
                  final mapped = _viewportToNativeImg(d.localPosition, viewport, image);
                  if (mapped != null && _addStartImg != null) {
                    setState(() => _addEndImg = mapped.$1);
                  }
                }
              : null,
          onPanEnd: widget.mode == ReaderMode.add
              ? (_) {
                  final s = _addStartImg;
                  final e = _addEndImg;
                  setState(() {
                    _addStartImg = null;
                    _addEndImg = null;
                  });
                  if (s != null && e != null) {
                    final r = Rect.fromPoints(s, e);
                    if (r.width >= 4 && r.height >= 4) {
                      final fracX = ((r.center.dx - cropNative.left) / math.max(1.0, cropNative.width))
                          .clamp(0.0, 1.0);
                      widget.onAddBoxDrawn(widget.pageIndex, r, fracX);
                    }
                  }
                }
              : null,
          onTapUp: (details) {
            if (widget.mode != ReaderMode.view) {
              final mapped = _viewportToNativeImg(details.localPosition, viewport, image);
              if (mapped != null) {
                final fracX = (details.localPosition.dx / math.max(1.0, viewport.width)).clamp(0.0, 1.0);
                widget.onEditTap(
                  widget.pageIndex,
                  mapped.$1,
                  math.max(8.0, 18.0 * mapped.$2),
                  fracX,
                );
              }
              return;
            }
            final x = details.localPosition.dx;
            final nearFit = _transformController.value.getMaxScaleOnAxis() <= 1.15;
            if (nearFit && x < viewport.width * 0.14) {
              widget.onLeftEdgeTap();
            } else if (nearFit && x > viewport.width * 0.86) {
              widget.onRightEdgeTap();
            } else {
              widget.onCenterTap();
            }
          },
          child: InteractiveViewer(
            transformationController: _transformController,
            panEnabled: widget.mode != ReaderMode.add,
            minScale: 1.0,
            maxScale: 6.0,
            child: SizedBox(
              width: viewport.width,
              height: viewport.height,
              child: FittedBox(
                fit: BoxFit.contain,
                child: SizedBox(
                  width: cropNative.width,
                  height: cropNative.height,
                  child: CustomPaint(
                    isComplex: true,
                    painter: _HorizontalPageOverlayPainter(
                      image: image,
                      sourceRect: srcImg,
                      cropNative: cropNative,
                      selectedFeature: widget.selectedFeature,
                      addRectNative: (_addStartImg != null && _addEndImg != null)
                          ? Rect.fromPoints(_addStartImg!, _addEndImg!)
                          : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _HorizontalPageOverlayPainter extends CustomPainter {
  final ui.Image image;
  final Rect sourceRect;
  final Rect cropNative;
  final CmusicFeature? selectedFeature;
  final Rect? addRectNative;

  _HorizontalPageOverlayPainter({
    required this.image,
    required this.sourceRect,
    required this.cropNative,
    required this.selectedFeature,
    required this.addRectNative,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || sourceRect.isEmpty) return;
    canvas.drawImageRect(image, sourceRect, Offset.zero & size, Paint()..filterQuality = FilterQuality.low);

    if (selectedFeature != null) {
      final f = selectedFeature!;
      final r = f.rect.shift(Offset(-cropNative.left, -cropNative.top));
      final c = f.center.toOffset() - Offset(cropNative.left, cropNative.top);
      canvas.drawRect(r, Paint()..color = const Color(0x2200E5FF));
      canvas.drawRect(
        r.inflate(2.0),
        Paint()
          ..color = const Color(0xFF00E5FF)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.0,
      );
      final crossPaint = Paint()
        ..color = const Color(0xFFFF4081)
        ..strokeWidth = 2.5;
      canvas.drawLine(Offset(c.dx - 12, c.dy), Offset(c.dx + 12, c.dy), crossPaint);
      canvas.drawLine(Offset(c.dx, c.dy - 12), Offset(c.dx, c.dy + 12), crossPaint);
    }

    if (addRectNative != null) {
      final r = addRectNative!.shift(Offset(-cropNative.left, -cropNative.top));
      canvas.drawRect(r, Paint()..color = const Color(0x2800E676));
      canvas.drawRect(
        r,
        Paint()
          ..color = const Color(0xFF00E676)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3.0,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _HorizontalPageOverlayPainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.sourceRect != sourceRect ||
        oldDelegate.selectedFeature != selectedFeature ||
        oldDelegate.addRectNative != addRectNative;
  }
}
