import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cmusic_models.dart';
import '../models/color_schemes.dart';
import '../models/practice_section.dart';
import '../models/reader_mode.dart';
import '../rendering/sheet_painter.dart';
import '../rendering/stave_focus_framing.dart';
import '../rendering/stave_strip_framing.dart';
import '../services/audio_sync_service.dart';
import '../services/cmusic_archive_service.dart';
import '../services/library_service.dart';
import '../services/music_follow_service.dart';
import '../services/settings_service.dart';
import '../services/undo_manager.dart';
import '../widgets/add_mode_bar.dart';
import '../widgets/continuous_sheet_viewport.dart';
import '../widgets/display_settings_sheet.dart';
import '../widgets/edit_inspector.dart';
import '../widgets/horizontal_sheet_page.dart';
import '../widgets/horizontal_stave_strip_viewport.dart';
import '../widgets/mic_follow_diagnostic_sheet.dart';
import '../widgets/practice_section_sheet.dart';
import '../widgets/reader_overlay_bars.dart';
import '../widgets/score_switcher_sheet.dart';
import '../widgets/video_export_dialog.dart';
import 'pdf_reader_screen.dart';

export '../models/reader_mode.dart';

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
  bool _hideBottomOverlayBar = false;
  bool _fullScreen = false;

  // Stave Focus, Horizontal Stave Strip & Audio Control state
  List<StaveFocusArea> _staveAreas = const [];
  int _currentStaveIndex = 0;
  List<StaveStripSegment> _stripSegments = const [];
  List<ScoreBeatEvent> _scoreTimeline = const [];
  int _currentStripIndex = 0;
  double _lastStripPadding = 0.35;
  bool _lastHorizontalStripEnabled = false;
  bool _lastContinuousScrollEnabled = true;
  (int pageIndex, double nativeY)? _pendingVerticalAnchor;
  StripPosition? _pendingHorizontalPosition;
  StripPosition? _lastHorizontalPosition;
  PracticeSection? _activePracticeSection;
  int _sectionLoopCount = 0;
  bool _pickingSectionStart = false;
  bool _pickingSectionEnd = false;
  StripPosition? _draftSectionStart;
  late final MusicFollowService _musicFollowService;
  late final AudioSyncService _audioSyncService;
  String? _lastShownMusicFollowError;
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
  final GlobalKey<ContinuousSheetViewportState> _verticalViewportKey = GlobalKey();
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
    _lastContinuousScrollEnabled = widget.settings.continuousScroll;
    _musicFollowService = MusicFollowService(
      onEventTracked: _handleMusicEventTracked,
      onLoopWrapped: _handleMusicLoopWrapped,
      limitRecoveryToVisibleProvider: () => widget.settings.limitRecoveryToScreen,
      visibleBoundsProvider: () => widget.settings.horizontalStaveStrip
          ? _stripViewportKey.currentState?.getVisibleEventBounds()
          : _verticalViewportKey.currentState?.getVisibleEventBounds(),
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
    _musicFollowService.removeListener(_onMusicFollowChanged);
    _musicFollowService.dispose();
    _audioSyncService.removeListener(_onAudioSyncChanged);
    _audioSyncService.dispose();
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

  void _onMusicFollowChanged() {
    if (!mounted) return;
    if (_musicFollowService.state == MusicFollowState.error &&
        _musicFollowService.statusMessage.isNotEmpty &&
        _musicFollowService.statusMessage != _lastShownMusicFollowError) {
      _lastShownMusicFollowError = _musicFollowService.statusMessage;
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(_musicFollowService.statusMessage),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } else if (_musicFollowService.state != MusicFollowState.error) {
      _lastShownMusicFollowError = null;
    }
    setState(() {});
    _imageVersion.value++;
  }

  void _onAudioSyncChanged() {
    if (mounted) {
      setState(() {});
      _imageVersion.value++;
    }
  }

  void _handleAudioScrollFrame(double fractionalEventIndex, int discreteEventIndex) {
    if (!mounted || !widget.settings.horizontalStaveStrip) return;
    final smoothPos = _audioSyncService.currentPlayheadPosition;
    if (smoothPos != null) {
      _stripViewportKey.currentState?.scrollToPosition(smoothPos, animate: false);
      final segIdx =
          smoothPos.segmentIndex.clamp(0, math.max(0, _stripSegments.length - 1)).toInt();
      if (_stripSegments.isNotEmpty) {
        final pageIdx = _stripSegments[segIdx].pageIndex;
        if (segIdx != _currentStripIndex || pageIdx != _currentPage) {
          setState(() {
            _currentStripIndex = segIdx;
            _currentPage = pageIdx;
          });
          _preloadAround(pageIdx, bakeNow: true);
        }
      }
      _imageVersion.value++;
      return;
    }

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

  bool _isLandscape(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return size.width > size.height;
  }

  bool _isLandscapeVerticalScroll(BuildContext context) {
    return !widget.settings.horizontalStaveStrip &&
        widget.settings.continuousScroll &&
        _mode == ReaderMode.view &&
        _isLandscape(context);
  }

  int _closestStripSegmentForVerticalPoint(int pageIndex, double nativeY) {
    if (_stripSegments.isEmpty) return 0;
    int bestOnPage = -1;
    double bestDist = double.infinity;
    for (var i = 0; i < _stripSegments.length; i++) {
      final seg = _stripSegments[i];
      if (seg.pageIndex != pageIndex) continue;
      final centerY = (seg.coreTopY + seg.coreBottomY) * 0.5;
      final d = (centerY - nativeY).abs();
      if (d < bestDist) {
        bestDist = d;
        bestOnPage = i;
      }
    }
    if (bestOnPage >= 0) return bestOnPage;
    final firstAtOrAfter = _stripSegments.indexWhere((s) => s.pageIndex >= pageIndex);
    return firstAtOrAfter >= 0 ? firstAtOrAfter : _stripSegments.length - 1;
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
      if (!stripNow) {
        // Horizontal -> Vertical: capture exact stave & position before unmounting strip!
        final activeEv = _musicFollowService.isActive ? _musicFollowService.currentEvent : null;
        final pos = activeEv != null
            ? StripPosition(segmentIndex: activeEv.segmentIndex, fracX: activeEv.segmentFracX)
            : (_stripViewportKey.currentState?.getCurrentPlayheadPosition() ??
                StripPosition(segmentIndex: _currentStripIndex, fracX: 0.0));
        _lastHorizontalPosition = pos;
        if (_stripSegments.isNotEmpty) {
          final safeSegIdx = pos.segmentIndex.clamp(0, _stripSegments.length - 1);
          final seg = _stripSegments[safeSegIdx];
          final nativeY = (seg.coreTopY + seg.coreBottomY) * 0.5;
          _currentStripIndex = safeSegIdx;
          _currentPage = seg.pageIndex;
          _pendingVerticalAnchor = (seg.pageIndex, nativeY);
          if (_staveAreas.isNotEmpty) {
            _currentStaveIndex =
                StaveFocusFraming.findClosestIndex(_staveAreas, seg.pageIndex, nativeY);
          }
          _preloadAround(seg.pageIndex, bakeNow: true);
          if (!widget.settings.continuousScroll) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted || !_pageController.hasClients) return;
              final spread = _isTwoPageSpread(context);
              final targetSlot = spread ? seg.pageIndex ~/ 2 : seg.pageIndex;
              _pageController.jumpToPage(targetSlot);
            });
          }
        }
        // Keep Mic Follow running seamlessly if switching into landscape vertical continuous scroll.
        final allowVerticalFollow =
            mounted && widget.settings.continuousScroll && _isLandscape(context);
        if (_musicFollowService.isActive && !allowVerticalFollow) {
          unawaited(_musicFollowService.stop());
        }
        if (_pickingSectionStart || _pickingSectionEnd) {
          _pickingSectionStart = false;
          _pickingSectionEnd = false;
          _draftSectionStart = null;
        }
      } else if (_stripSegments.isNotEmpty) {
        // Vertical -> Horizontal: preserve exact stave (and mid-stave X if unchanged)!
        final activeEv = _musicFollowService.isActive ? _musicFollowService.currentEvent : null;
        StripPosition targetPos;
        if (activeEv != null) {
          targetPos = StripPosition(
            segmentIndex: activeEv.segmentIndex.clamp(0, _stripSegments.length - 1),
            fracX: activeEv.segmentFracX,
          );
        } else {
          final vertAnchor =
              _verticalViewportKey.currentState?.getCurrentVerticalAnchor(viewportFracY: 0.40);
          final bestSeg = vertAnchor != null
              ? _closestStripSegmentForVerticalPoint(vertAnchor.$1, vertAnchor.$2)
              : () {
                  final idx = _stripSegments.indexWhere((s) => s.pageIndex >= _currentPage);
                  return idx >= 0 ? idx : 0;
                }();
          if (_lastHorizontalPosition != null && _lastHorizontalPosition!.segmentIndex == bestSeg) {
            targetPos = _lastHorizontalPosition!;
          } else {
            targetPos = StripPosition(segmentIndex: bestSeg, fracX: 0.0);
          }
        }
        _currentStripIndex = targetPos.segmentIndex;
        _currentPage = _stripSegments[targetPos.segmentIndex].pageIndex;
        _pendingHorizontalPosition = targetPos;
        _isActivelyScrolling = false;
        _preloadAround(_currentPage, bakeNow: true);
      }
      _isActivelyScrolling = false;
    }

    final contNow = widget.settings.continuousScroll;
    if (contNow != _lastContinuousScrollEnabled) {
      _lastContinuousScrollEnabled = contNow;
      _isActivelyScrolling = false;
      if (!widget.settings.horizontalStaveStrip) {
        if (contNow) {
          _pendingVerticalAnchor = (_currentPage, 0.0);
        } else {
          if (_musicFollowService.isActive) {
            unawaited(_musicFollowService.stop());
          }
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_pageController.hasClients) return;
            final spread = _isTwoPageSpread(context);
            final targetSlot = spread ? _currentPage ~/ 2 : _currentPage;
            _pageController.jumpToPage(targetSlot);
          });
        }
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
    if (_baseImages.containsKey(pageIndex)) {
      if (widget.settings.colorsEnabled &&
          !_bakedImages.containsKey(pageIndex) &&
          _scrubbingPage == null &&
          !_isActivelyScrolling) {
        unawaited(_drainBakeQueue());
      }
      return;
    }
    if (_decodingPages.contains(pageIndex)) return;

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

  /// Serialize GPU color baking 1 page at a time, prioritizing `_currentPage` and its
  /// neighbors first, then any other decoded visible page, pausing while fingers are
  /// actively scrolling/scrubbing so touch frames stay at 60–120 FPS.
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
        // Also bake any other decoded page (e.g. a page visible further ahead on a wide strip).
        if (target == null) {
          for (final idx in _baseImages.keys) {
            if (idx >= 0 && idx < total && !_bakedImages.containsKey(idx)) {
              target = idx;
              break;
            }
          }
        }
        if (target == null) break;

        final sigAtStart = _bakedSchemeSignature;
        final baseImg = _baseImages[target];
        if (baseImg == null) continue;
        ui.Image? baked;
        try {
          baked = await SheetMusicPainter.bakeColoredPage(
            baseImg,
            session.document.pages[target],
            widget.settings.activeScheme,
          );
        } catch (_) {
          // Skip a transient bake failure without halting baking for remaining pages.
          await Future<void>.delayed(const Duration(milliseconds: 24));
          continue;
        }
        if (!mounted || sigAtStart != _bakedSchemeSignature || !_baseImages.containsKey(target)) {
          baked.dispose();
          continue;
        }
        _bakedImages[target]?.dispose();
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
    final baked = _bakedImages[pageIndex];
    if (baked != null) return baked;
    final base = _baseImages[pageIndex];
    if (base != null &&
        !_bakeQueueRunning &&
        _scrubbingPage == null &&
        !_isActivelyScrolling) {
      scheduleMicrotask(() {
        if (mounted) unawaited(_drainBakeQueue());
      });
    }
    return base;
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
    setState(() {
      _hudVisible = !_hudVisible;
      if (_hudVisible) {
        _hideBottomOverlayBar = false;
      }
    });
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
        isMicFollowActive: _musicFollowService.isActive,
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
    if (_isHalfPageTurnActive(context) && _stripSegments.isNotEmpty) {
      final nextState = _verticalViewportKey.currentState?.stepHalfPage(
        delta,
        animate: true,
        fallbackStaveIndex: _currentStaveIndex,
      );
      if (nextState != null) {
        final primarySegIdx =
            (delta >= 0 ? nextState.leftStaveIndex : nextState.rightStaveIndex)
                .clamp(0, _stripSegments.length - 1);
        final leftPage = _stripSegments[nextState.leftStaveIndex].pageIndex;
        final rightPage = _stripSegments[nextState.rightStaveIndex].pageIndex;
        final primaryPage = _stripSegments[primarySegIdx].pageIndex;
        setState(() {
          _currentStripIndex = primarySegIdx;
          _currentStaveIndex = primarySegIdx.clamp(0, math.max(0, _staveAreas.length - 1));
          _currentPage = primaryPage;
        });
        _preloadAround(primaryPage, bakeNow: true);
        if (leftPage != primaryPage) unawaited(_ensureBaseDecoded(leftPage));
        if (rightPage != primaryPage) unawaited(_ensureBaseDecoded(rightPage));
        if (_musicFollowService.isActive && _scoreTimeline.isNotEmpty) {
          final curEv = _musicFollowService.currentEvent;
          final onVisibleHalf = curEv != null &&
              (curEv.segmentIndex == nextState.leftStaveIndex ||
                  curEv.segmentIndex == nextState.rightStaveIndex);
          if (!onVisibleHalf) {
            final firstOnTarget = _scoreTimeline.indexWhere((e) => e.segmentIndex == primarySegIdx);
            if (firstOnTarget >= 0) {
              _musicFollowService.syncToEventIndex(firstOnTarget);
            }
          }
        }
        _imageVersion.value++;
        return;
      }
    }
    if (_staveAreas.isEmpty) {
      _stepPage(delta);
      return;
    }
    _focusStaveIndex(_currentStaveIndex + delta, animate: true);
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

  bool _isHalfPageTurnActive(BuildContext context) {
    return widget.settings.halfPageTurn &&
        widget.settings.staveFocusMode &&
        !widget.settings.horizontalStaveStrip &&
        widget.settings.continuousScroll &&
        _mode == ReaderMode.view &&
        _isLandscape(context);
  }

  void _handleMusicEventTracked(ScoreBeatEvent event) {
    if (!mounted) return;
    final inStrip = widget.settings.horizontalStaveStrip;
    final inVertical = !inStrip && widget.settings.continuousScroll;
    if (!inStrip && !inVertical) return;

    final movedPosition =
        event.segmentIndex != _currentStripIndex || event.pageIndex != _currentPage;
    if (movedPosition) {
      setState(() {
        _currentStripIndex = event.segmentIndex.clamp(0, math.max(0, _stripSegments.length - 1));
        _currentPage = event.pageIndex;
      });
    }

    // Drive viewport scroll first so any interrupted manual fling releases `_isActivelyScrolling`
    // before `_preloadAround` / `_drainBakeQueue` runs.
    if (inStrip) {
      _stripViewportKey.currentState?.scrollToEvent(event, animate: true);
      if (movedPosition ||
          (widget.settings.colorsEnabled && !_bakedImages.containsKey(event.pageIndex))) {
        _preloadAround(event.pageIndex, bakeNow: true);
      }
      // Proactively decode & bake the next page whenever playing on the last stave of a page.
      final nextSegIdx = event.segmentIndex + 1;
      if (nextSegIdx >= 0 && nextSegIdx < _stripSegments.length) {
        final nextPage = _stripSegments[nextSegIdx].pageIndex;
        if (nextPage != event.pageIndex &&
            (!_baseImages.containsKey(nextPage) ||
                (widget.settings.colorsEnabled && !_bakedImages.containsKey(nextPage)))) {
          unawaited(_ensureBaseDecoded(nextPage));
        }
      }
    } else if (_isHalfPageTurnActive(context)) {
      _verticalViewportKey.currentState?.applyHalfPageForEvent(event, animate: true);
      if (movedPosition) {
        _preloadAround(event.pageIndex, bakeNow: true);
      }
      final halfState = _verticalViewportKey.currentState?.halfPageTurnState;
      if (halfState != null &&
          halfState.leftStaveIndex >= 0 &&
          halfState.leftStaveIndex < _stripSegments.length) {
        final leftPage = _stripSegments[halfState.leftStaveIndex].pageIndex;
        if (leftPage != event.pageIndex) {
          _preloadAround(leftPage, bakeNow: true);
        }
      }
    } else {
      _verticalViewportKey.currentState?.scrollToEvent(event, _stripSegments, animate: true);
      if (movedPosition) {
        _preloadAround(event.pageIndex, bakeNow: true);
      }
    }
    _imageVersion.value++;
  }

  int _findStartEventIndexForCurrentViewport() {
    if (_musicFollowService.isActive) {
      return _musicFollowService.currentEventIndex;
    }
    if (widget.settings.horizontalStaveStrip) {
      return _stripViewportKey.currentState?.findClosestEventAtPlayhead() ?? 0;
    }
    return _verticalViewportKey.currentState?.findClosestEventAtViewport() ?? 0;
  }

  Future<void> _toggleMusicFollow() async {
    if (_musicFollowService.isRecording) {
      await _toggleSightReadRecording();
      return;
    }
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
    if (_audioSyncService.isPlaying) {
      await _audioSyncService.pause();
    }
    if (!mounted) return;
    final stayInVerticalLandscape = _isLandscapeVerticalScroll(context);
    if (!widget.settings.horizontalStaveStrip && !stayInVerticalLandscape) {
      await widget.settings.setHorizontalStaveStrip(true);
    }
    final loopBounds = _resolveActiveLoopBounds();
    var startIdx = _findStartEventIndexForCurrentViewport();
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
      if (widget.settings.horizontalStaveStrip) {
        _stripViewportKey.currentState?.scrollToEvent(_scoreTimeline[startIdx], animate: true);
      } else if (_isHalfPageTurnActive(context)) {
        _verticalViewportKey.currentState?.applyHalfPageForEvent(
          _scoreTimeline[startIdx],
          animate: true,
          resetToSingle: true,
        );
      } else {
        _verticalViewportKey.currentState?.scrollToEvent(
          _scoreTimeline[startIdx],
          _stripSegments,
          animate: true,
          forceCenter: true,
        );
      }
    }
  }

  Future<void> _toggleMidiFollow() async {
    if (_musicFollowService.isRecording) {
      await _toggleSightReadRecording();
      return;
    }
    if (_musicFollowService.isMidiActive) {
      await _musicFollowService.stop();
      return;
    }
    if (!MusicFollowService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('USB & Bluetooth MIDI keyboard follow is available on Android.'),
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
    if (_audioSyncService.isPlaying) {
      await _audioSyncService.pause();
    }
    if (!mounted) return;
    final stayInVerticalLandscape = _isLandscapeVerticalScroll(context);
    if (!widget.settings.horizontalStaveStrip && !stayInVerticalLandscape) {
      await widget.settings.setHorizontalStaveStrip(true);
    }
    final loopBounds = _resolveActiveLoopBounds();
    var startIdx = _findStartEventIndexForCurrentViewport();
    if (loopBounds != null && (startIdx < loopBounds.$1 || startIdx > loopBounds.$2)) {
      startIdx = loopBounds.$1;
    }
    await _musicFollowService.startMidi(
      timeline: _scoreTimeline,
      initialIndex: startIdx,
      loopStartIndex: loopBounds?.$1,
      loopEndIndex: loopBounds?.$2,
    );
    if (mounted && _musicFollowService.isMidiActive && startIdx < _scoreTimeline.length) {
      if (widget.settings.horizontalStaveStrip) {
        _stripViewportKey.currentState?.scrollToEvent(_scoreTimeline[startIdx], animate: true);
      } else if (_isHalfPageTurnActive(context)) {
        _verticalViewportKey.currentState?.applyHalfPageForEvent(
          _scoreTimeline[startIdx],
          animate: true,
          resetToSingle: true,
        );
      } else {
        _verticalViewportKey.currentState?.scrollToEvent(
          _scoreTimeline[startIdx],
          _stripSegments,
          animate: true,
          forceCenter: true,
        );
      }
      final devices = _musicFollowService.connectedMidiDevices;
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            devices.isEmpty
                ? 'MIDI Follow active — connect a USB or Bluetooth MIDI keyboard to play.'
                : 'MIDI Follow connected: ${devices.join(", ")}',
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _openSightReadVideoFromRecording(SightReadingRecording recording) async {
    final doc = _session?.document;
    if (!widget.settings.horizontalStaveStrip) {
      await widget.settings.setHorizontalStaveStrip(true);
    }
    final displayName = '${doc?.fileName ?? 'Score'} (Sight-Read)';
    final loaded = await _audioSyncService.loadRecordedSession(
      recording: recording,
      displayName: displayName,
      timeline: _scoreTimeline,
      activeSection: _activePracticeSection,
    );
    if (!mounted || !loaded) return;
    final initialPos = _audioSyncService.currentPlayheadPosition;
    if (initialPos != null) {
      _stripViewportKey.currentState?.scrollToPosition(initialPos, animate: false);
    }
    await _openVideoExportSheet(title: 'Save Sight-Reading Recording');
  }

  Future<void> _toggleSightReadRecording() async {
    final doc = _session?.document;
    if (_musicFollowService.isRecording) {
      final recording = await _musicFollowService.stopRecording();
      if (!mounted) return;
      if (recording == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Recording was too short to save.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      final loopBounds = _resolveActiveLoopBounds();
      final isLand = _isLandscape(context);
      final modeLabel = widget.settings.horizontalStaveStrip
          ? 'horizontal_scroll'
          : (isLand ? 'vertical_scroll_landscape' : 'vertical_scroll');
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => MicFollowDiagnosticSheet(
          recording: recording,
          scoreFileName: doc?.fileName ?? 'Score',
          readerMode: modeLabel,
          orientation: isLand ? 'landscape' : 'portrait',
          limitRecoveryToScreen: widget.settings.limitRecoveryToScreen,
          loopStartIndex: loopBounds?.$1,
          loopEndIndex: loopBounds?.$2,
          timeline: _scoreTimeline,
          canExportVideo: _stripSegments.isNotEmpty,
          onExportVideo: () => unawaited(_openSightReadVideoFromRecording(recording)),
        ),
      );
      return;
    }

    if (!MusicFollowService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Mic Follow recording is available on Android.'),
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
            content: Text('No labeled notes found in this score to record.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    if (_audioSyncService.hasAudio) {
      await _audioSyncService.unload();
    }
    if (!mounted) return;
    final stayInVerticalLandscape = _isLandscapeVerticalScroll(context);
    if (!widget.settings.horizontalStaveStrip && !stayInVerticalLandscape) {
      await widget.settings.setHorizontalStaveStrip(true);
    }

    final loopBounds = _resolveActiveLoopBounds();
    var startIdx = _findStartEventIndexForCurrentViewport();
    if (loopBounds != null && (startIdx < loopBounds.$1 || startIdx > loopBounds.$2)) {
      startIdx = loopBounds.$1;
    }
    final tempDir = await getTemporaryDirectory();
    final wavPath = p.join(
      tempDir.path,
      'cmusic_sightread_${DateTime.now().millisecondsSinceEpoch}.wav',
    );
    final started = await _musicFollowService.startRecording(
      timeline: _scoreTimeline,
      outputWavPath: wavPath,
      initialIndex: startIdx,
      loopStartIndex: loopBounds?.$1,
      loopEndIndex: loopBounds?.$2,
    );
    if (mounted && started) {
      setState(() => _hideBottomOverlayBar = false);
      if (startIdx < _scoreTimeline.length) {
        if (widget.settings.horizontalStaveStrip) {
          _stripViewportKey.currentState?.scrollToEvent(_scoreTimeline[startIdx], animate: true);
        } else if (_isHalfPageTurnActive(context)) {
          _verticalViewportKey.currentState?.applyHalfPageForEvent(
            _scoreTimeline[startIdx],
            animate: true,
            resetToSingle: true,
          );
        } else {
          _verticalViewportKey.currentState?.scrollToEvent(
            _scoreTimeline[startIdx],
            _stripSegments,
            animate: true,
            forceCenter: true,
          );
        }
      }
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
    if (!widget.settings.horizontalStaveStrip) {
      await widget.settings.setHorizontalStaveStrip(true);
    }

    setState(() => _hideBottomOverlayBar = false);
    final ok = await _audioSyncService.loadAndAlignAudio(
      audioPath: pickedPath,
      timeline: _scoreTimeline,
      activeSection: _activePracticeSection,
    );
    if (ok && mounted) {
      final initialPos = _audioSyncService.currentPlayheadPosition;
      if (initialPos != null) {
        _stripViewportKey.currentState?.scrollToPosition(initialPos, animate: false);
      } else {
        _stripViewportKey.currentState?.scrollToFractionalEvent(0.0);
      }
    }
  }

  Future<void> _openVideoExportSheet({String? title}) async {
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
      isDismissible: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => VideoExportSheet(
        scoreName: doc.fileName,
        title: title ?? 'Convert to Scrolling Score Video',
        audioService: _audioSyncService,
        activeSection: _activePracticeSection,
        initialShowPlayhead: widget.settings.showPlayheadCursor,
        initialShowBoxes: widget.settings.showPlayedNoteBoxes,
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

  void _handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.pageDown ||
        key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.enter) {
      if (widget.settings.horizontalStaveStrip) {
        _stepStripSegment(1);
      } else if (widget.settings.staveFocusMode) {
        _stepStave(1);
      } else {
        _stepPage(1);
      }
    } else if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowUp ||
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
                                child: SectionPickerBanner(
                                  isPickingStart: _pickingSectionStart,
                                  onUseHere: () {
                                    final pos =
                                        _stripViewportKey.currentState?.getCurrentPlayheadPosition();
                                    if (pos != null) _handleStripPointPicked(pos);
                                  },
                                  onCancel: _cancelCustomSectionPick,
                                ),
                              ),
                            ),
                          ),

                        // Bottom HUD bar (hidden while phone EditInspector is open)
                        if (doc != null) ...[
                          Positioned(
                            bottom: 0,
                            left: 0,
                            right: 0,
                            child: IgnorePointer(
                              ignoring: !showBottomBar &&
                                  !(!_hideBottomOverlayBar &&
                                      _mode == ReaderMode.view &&
                                      (_audioSyncService.hasAudio ||
                                          _musicFollowService.isRecording)),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (_musicFollowService.isRecording &&
                                      _mode == ReaderMode.view &&
                                      !_hideBottomOverlayBar)
                                    SightReadRecordBar(
                                      recordingDurationMs: _musicFollowService.recordingDurationMs,
                                      flaggedErrorCount: _musicFollowService.flaggedErrorCount,
                                      showBoxes: widget.settings.showPlayedNoteBoxes,
                                      showCursor: widget.settings.showPlayheadCursor,
                                      showCursorNotes: widget.settings.showCursorDetectedNotes,
                                      safeAreaBottom: !showBottomBar && !_audioSyncService.hasAudio,
                                      onStopAndSave: () => unawaited(_toggleSightReadRecording()),
                                      onFlagError: () {
                                        HapticFeedback.lightImpact();
                                        _musicFollowService.flagDiagnosticError();
                                      },
                                      onHide: () => setState(() {
                                        _hideBottomOverlayBar = true;
                                        _hudVisible = false;
                                      }),
                                      onToggleBoxes: (v) =>
                                          unawaited(widget.settings.setShowPlayedNoteBoxes(v)),
                                      onToggleCursor: (v) =>
                                          unawaited(widget.settings.setShowPlayheadCursor(v)),
                                      onToggleCursorNotes: (v) =>
                                          unawaited(widget.settings.setShowCursorDetectedNotes(v)),
                                    ),
                                  if (_audioSyncService.hasAudio &&
                                      _mode == ReaderMode.view &&
                                      !_hideBottomOverlayBar)
                                    AudioSyncOverlayBar(
                                      service: _audioSyncService,
                                      showBoxes: widget.settings.showPlayedNoteBoxes,
                                      showCursor: widget.settings.showPlayheadCursor,
                                      safeAreaBottom: !showBottomBar,
                                      onToggleBoxes: (v) =>
                                          unawaited(widget.settings.setShowPlayedNoteBoxes(v)),
                                      onToggleCursor: (v) =>
                                          unawaited(widget.settings.setShowPlayheadCursor(v)),
                                      onTogglePlayPause: () =>
                                          unawaited(_audioSyncService.togglePlayPause()),
                                      onSeek: (ms) => unawaited(_audioSyncService.seekTo(ms)),
                                      onSelectSpeed: (speed) =>
                                          unawaited(_audioSyncService.setPlaybackSpeed(speed)),
                                      onExportVideo: () => unawaited(_openVideoExportSheet()),
                                      onPickAudio: () => unawaited(_pickAndLoadAudio()),
                                      onHide: () => setState(() {
                                        _hideBottomOverlayBar = true;
                                        _hudVisible = false;
                                      }),
                                      onClose: () {
                                        setState(() => _hideBottomOverlayBar = false);
                                        unawaited(_audioSyncService.unload());
                                      },
                                    ),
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
                          if (_hideBottomOverlayBar &&
                              _mode == ReaderMode.view &&
                              (_musicFollowService.isRecording || _audioSyncService.hasAudio))
                            Positioned(
                              right: 8,
                              bottom: 8,
                              child: SafeArea(
                                top: false,
                                left: false,
                                child: Material(
                                  color: Colors.transparent,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(16),
                                    onTap: () => setState(() => _hideBottomOverlayBar = false),
                                    child: Tooltip(
                                      message: 'Show Bottom Bar',
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: const Color(0x66141A22),
                                          borderRadius: BorderRadius.circular(16),
                                          border: Border.all(
                                            color: Colors.white.withValues(alpha: 0.25),
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Container(
                                              width: 6,
                                              height: 6,
                                              decoration: BoxDecoration(
                                                color: _musicFollowService.isRecording
                                                    ? const Color(0xFFFF5252)
                                                    : const Color(0xFF00E5FF),
                                                shape: BoxShape.circle,
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            const Icon(
                                              Icons.keyboard_arrow_up_rounded,
                                              size: 16,
                                              color: Colors.white70,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],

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
        playheadPosition:
            _audioSyncService.hasAudio ? _audioSyncService.currentPlayheadPosition : null,
        showPlayedNoteBoxes: widget.settings.showPlayedNoteBoxes,
        showPlayheadCursor: widget.settings.showPlayheadCursor,
        showCursorDetectedNotes: widget.settings.showCursorDetectedNotes,
        detectedNotesLabel:
            _musicFollowService.isActive ? _musicFollowService.detectedPitchLabel : '',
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
        initialPosition: _pendingHorizontalPosition,
      );
    }

    if (widget.settings.continuousScroll) {
      return ContinuousSheetViewport(
        key: _verticalViewportKey,
        document: doc,
        mode: _mode,
        autoCenter: widget.settings.autoCenterByBarlines,
        staveFocusMode: widget.settings.staveFocusMode && _mode == ReaderMode.view,
        halfPageTurnActive: _isHalfPageTurnActive(context),
        activeFocusArea: _activeFocusArea,
        selectedPageIndex: _selectedPageIndex,
        selectedFeature: _selectedFeature,
        segments: _stripSegments,
        timeline: _scoreTimeline,
        activeEventIndex: (_mode == ReaderMode.view && _musicFollowService.isActive)
            ? _musicFollowService.currentEventIndex
            : null,
        showPlayedNoteBoxes: widget.settings.showPlayedNoteBoxes,
        showPlayheadCursor: widget.settings.showPlayheadCursor,
        showCursorDetectedNotes: widget.settings.showCursorDetectedNotes,
        detectedNotesLabel:
            _musicFollowService.isActive ? _musicFollowService.detectedPitchLabel : '',
        matchedEventIndices: _musicFollowService.matchedEventIndices,
        skippedEventIndices: _musicFollowService.skippedEventIndices,
        initialPageIndex: _pendingVerticalAnchor?.$1,
        initialNativeY: _pendingVerticalAnchor?.$2,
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
        onManualScrollToEvent: (evIdx) {
          _musicFollowService.syncToEventIndex(evIdx);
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
          return HorizontalSheetPage(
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
              child: HorizontalSheetPage(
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
                  ? HorizontalSheetPage(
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

    final midiCount = _musicFollowService.connectedMidiDevices.length;
    final hasTopMenuActive = _musicFollowService.isMidiActive ||
        _musicFollowService.isRecording ||
        _audioSyncService.hasAudio;

    final rightControls = <Widget>[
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
      if (_mode == ReaderMode.view)
        PopupMenuButton<String>(
          tooltip: 'More Options',
          padding: EdgeInsets.zero,
          onSelected: (value) {
            switch (value) {
              case 'midi':
                unawaited(_toggleMidiFollow());
              case 'record':
                unawaited(_toggleSightReadRecording());
              case 'audio':
                unawaited(_pickAndLoadAudio());
              case 'video':
                unawaited(_openVideoExportSheet());
              case 'toggle_bottom_overlay':
                setState(() {
                  _hideBottomOverlayBar = !_hideBottomOverlayBar;
                  if (_hideBottomOverlayBar) {
                    _hudVisible = false;
                  }
                });
            }
          },
          itemBuilder: (context) => [
            PopupMenuItem<String>(
              value: 'midi',
              child: Row(
                children: [
                  Icon(
                    Icons.piano_rounded,
                    size: 18,
                    color: _musicFollowService.isMidiActive
                        ? const Color(0xFF00E5FF)
                        : null,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _musicFollowService.isMidiActive && midiCount > 0
                          ? 'MIDI ($midiCount)'
                          : 'MIDI',
                    ),
                  ),
                  if (_musicFollowService.isMidiActive)
                    const Icon(Icons.check_rounded, size: 16, color: Color(0xFF00E5FF)),
                ],
              ),
            ),
            PopupMenuItem<String>(
              value: 'record',
              child: Row(
                children: [
                  Icon(
                    _musicFollowService.isRecording
                        ? Icons.stop_circle_rounded
                        : Icons.fiber_manual_record_rounded,
                    size: 18,
                    color: _musicFollowService.isRecording
                        ? const Color(0xFFFF5252)
                        : const Color(0xCCFF6B6B),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(_musicFollowService.isRecording ? 'Stop Rec' : 'Record'),
                  ),
                  if (_musicFollowService.isRecording)
                    const Icon(Icons.check_rounded, size: 16, color: Color(0xFFFF5252)),
                ],
              ),
            ),
            PopupMenuItem<String>(
              value: 'audio',
              child: Row(
                children: [
                  Icon(
                    Icons.audiotrack_rounded,
                    size: 18,
                    color: _audioSyncService.hasAudio ? const Color(0xFF00E5FF) : null,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(_audioSyncService.hasAudio ? 'Change Audio' : 'Import Audio'),
                  ),
                  if (_audioSyncService.hasAudio)
                    const Icon(Icons.check_rounded, size: 16, color: Color(0xFF00E5FF)),
                ],
              ),
            ),
            const PopupMenuItem<String>(
              value: 'video',
              child: Row(
                children: [
                  Icon(Icons.videocam_outlined, size: 18),
                  SizedBox(width: 10),
                  Expanded(child: Text('Export Video with Audio')),
                ],
              ),
            ),
            if (_musicFollowService.isRecording || _audioSyncService.hasAudio)
              PopupMenuItem<String>(
                value: 'toggle_bottom_overlay',
                child: Row(
                  children: [
                    Icon(
                      _hideBottomOverlayBar
                          ? Icons.visibility_rounded
                          : Icons.visibility_off_rounded,
                      size: 18,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _hideBottomOverlayBar ? 'Show Bottom Bar' : 'Hide Bottom Bar',
                      ),
                    ),
                  ],
                ),
              ),
          ],
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                const Icon(Icons.more_vert_rounded, color: Colors.white),
                if (hasTopMenuActive)
                  Positioned(
                    top: -1,
                    right: -1,
                    child: Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: _musicFollowService.isRecording
                            ? const Color(0xFFFF5252)
                            : const Color(0xFF00E5FF),
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
          ),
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

  Widget _buildBottomBar(BuildContext context, CmusicDocument doc) {
    final total = doc.pages.length;
    final inStripMode = widget.settings.horizontalStaveStrip &&
        _mode == ReaderMode.view &&
        _stripSegments.isNotEmpty;
    final focusArea = inStripMode ? null : _activeFocusArea;
    final inStaveFocus = focusArea != null;
    final isCompact = MediaQuery.sizeOf(context).width < 1120;
    final safeStripIdx = inStripMode
        ? _currentStripIndex.clamp(0, _stripSegments.length - 1)
        : 0;
    final transparentOverlay = _audioSyncService.isPlaying || _musicFollowService.isRecording;
    final halfPageActive = !inStripMode && _isHalfPageTurnActive(context);
    final halfState = halfPageActive
        ? _verticalViewportKey.currentState?.halfPageTurnState
        : null;
    final canStepHalfPrev = halfState != null
        ? (halfState.leftStaveIndex > 0 || halfState.rightStaveIndex > 0)
        : _currentStaveIndex > 0;
    final canStepHalfNext = halfState != null
        ? (halfState.leftStaveIndex < _stripSegments.length - 1 ||
            halfState.rightStaveIndex < _stripSegments.length - 1)
        : _currentStaveIndex < _staveAreas.length - 1;
    final statusLabel = inStripMode
        ? 'Stave ${safeStripIdx + 1}/${_stripSegments.length} • P${_stripSegments[safeStripIdx].pageIndex + 1}'
        : (halfState != null && halfState.isSplit)
            ? 'Half S${halfState.leftStaveIndex + 1} | S${halfState.rightStaveIndex + 1} • P${_currentPage + 1}'
            : inStaveFocus
                ? 'Row ${focusArea.rowIndex + 1}/${focusArea.rowsOnPage} • P${focusArea.pageIndex + 1}'
                : 'Page ${_currentPage + 1} of $total';

    Widget buildStatusLabel({bool ellipsize = false}) {
      final text = Text(
        statusLabel,
        maxLines: ellipsize ? 1 : null,
        overflow: ellipsize ? TextOverflow.ellipsis : null,
        style: const TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.w500,
          fontSize: 12,
        ),
      );
      if (!transparentOverlay) return text;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: const Color(0x80141A22),
          borderRadius: BorderRadius.circular(12),
        ),
        child: text,
      );
    }

    final navBtnStyle = transparentOverlay
        ? IconButton.styleFrom(backgroundColor: const Color(0x78141A22))
        : null;

    final prevBtn = IconButton(
      tooltip: inStripMode
          ? 'Previous Stave'
          : halfPageActive
              ? 'Previous Half-Page'
              : inStaveFocus
                  ? 'Previous Grand Staff'
                  : 'Previous Page',
      style: navBtnStyle,
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.chevron_left_rounded, color: Colors.white),
      onPressed: inStripMode
          ? (safeStripIdx > 0 ? () => _stepStripSegment(-1) : null)
          : inStaveFocus
              ? (canStepHalfPrev ? () => _stepStave(-1) : null)
              : (_currentPage > 0 ? () => _stepPage(-1) : null),
    );

    final nextBtn = IconButton(
      tooltip: inStripMode
          ? 'Next Stave'
          : halfPageActive
              ? 'Next Half-Page'
              : inStaveFocus
                  ? 'Next Grand Staff'
                  : 'Next Page',
      style: navBtnStyle,
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.chevron_right_rounded, color: Colors.white),
      onPressed: inStripMode
          ? (safeStripIdx < _stripSegments.length - 1 ? () => _stepStripSegment(1) : null)
          : inStaveFocus
              ? (canStepHalfNext ? () => _stepStave(1) : null)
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
      selected: _musicFollowService.isMicActive && !_musicFollowService.isRecording,
      onSelected: (_) => unawaited(_toggleMusicFollow()),
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.graphic_eq_rounded,
        size: 15,
        color: (_musicFollowService.isMicActive && !_musicFollowService.isRecording)
            ? const Color(0xFF00E5FF)
            : Colors.white60,
      ),
    );

    final recordChip = FilterChip(
      label: Text(
        _musicFollowService.isRecording ? 'Stop Rec' : 'Record',
        style: const TextStyle(fontSize: 11),
      ),
      selected: _musicFollowService.isRecording,
      onSelected: (_) => unawaited(_toggleSightReadRecording()),
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        _musicFollowService.isRecording
            ? Icons.stop_circle_rounded
            : Icons.fiber_manual_record_rounded,
        size: 15,
        color: _musicFollowService.isRecording
            ? const Color(0xFFFF5252)
            : const Color(0xCCFF6B6B),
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

    final cursorChip = FilterChip(
      label: const Text('Cursor', style: TextStyle(fontSize: 11)),
      selected: widget.settings.showPlayheadCursor,
      onSelected: widget.settings.setShowPlayheadCursor,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.align_horizontal_center_rounded,
        size: 15,
        color: widget.settings.showPlayheadCursor
            ? const Color(0xFF00E5FF)
            : Colors.white60,
      ),
    );

    final cursorNotesChip = FilterChip(
      label: const Text('Cursor Notes', style: TextStyle(fontSize: 11)),
      selected: widget.settings.showCursorDetectedNotes,
      onSelected: widget.settings.setShowCursorDetectedNotes,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.music_note_rounded,
        size: 15,
        color: widget.settings.showCursorDetectedNotes
            ? const Color(0xFF00E5FF)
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

    final halfPageChip = FilterChip(
      label: const Text('Half-Page', style: TextStyle(fontSize: 11)),
      selected: widget.settings.halfPageTurn,
      onSelected: widget.settings.setHalfPageTurn,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.vertical_split_rounded,
        size: 15,
        color: widget.settings.halfPageTurn
            ? const Color(0xFF00E5FF)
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

    final allowVerticalLandscapeMicFollow = !inStripMode &&
        widget.settings.continuousScroll &&
        _mode == ReaderMode.view &&
        _isLandscape(context);

    final modeChips = inStripMode
        ? <Widget>[
            stripChip,
            loopChip,
            micFollowChip,
            if (_musicFollowService.isActive) ...[
              boxesChip,
              cursorChip,
              cursorNotesChip,
            ],
            paddingChip,
          ]
        : <Widget>[
            stripChip,
            if (allowVerticalLandscapeMicFollow || _musicFollowService.isMicActive) micFollowChip,
            recordChip,
            if (allowVerticalLandscapeMicFollow && _musicFollowService.isActive) ...[
              boxesChip,
              cursorChip,
              cursorNotesChip,
            ],
            if (allowVerticalLandscapeMicFollow) halfPageChip,
            staveSnapChip,
          ];

    Widget barBody = Padding(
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
                        child: buildStatusLabel(),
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
                buildStatusLabel(),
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
    );

    if (transparentOverlay) {
      barBody = SliderTheme(
        data: SliderTheme.of(context).copyWith(
          activeTrackColor: const Color(0xFF00E5FF),
          inactiveTrackColor: const Color(0x55141A22),
          thumbColor: const Color(0xFF00E5FF),
        ),
        child: ChipTheme(
          data: ChipTheme.of(context).copyWith(
            backgroundColor: const Color(0x80141A22),
            selectedColor: const Color(0x991C3B47),
          ),
          child: barBody,
        ),
      );
    }

    return Container(
      decoration: transparentOverlay
          ? const BoxDecoration(color: Colors.transparent)
          : BoxDecoration(
              color: const Color(0xE6181B20),
              border: Border(
                top: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
              ),
            ),
      child: SafeArea(
        top: false,
        child: barBody,
      ),
    );
  }
}

