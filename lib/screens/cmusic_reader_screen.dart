import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/cmusic_models.dart';
import '../models/color_schemes.dart';
import '../models/fingering_annotation.dart';
import '../models/hand_isolation.dart';
import '../models/practice_section.dart';
import '../models/reader_mode.dart';
import '../models/score_last_position.dart';
import '../rendering/fingering_note_snapper.dart';
import '../rendering/sheet_painter.dart';
import '../rendering/stave_focus_framing.dart';
import '../rendering/stave_strip_framing.dart';
import '../services/audio_sync_service.dart';
import '../services/cmusic_archive_service.dart';
import '../services/fingering_store_service.dart';
import '../services/library_service.dart';
import '../services/metronome_service.dart';
import '../services/music_follow_service.dart';
import '../services/score_playback_service.dart';
import '../services/settings_service.dart';
import '../services/undo_manager.dart';
import '../theme/app_colors.dart';
import '../widgets/add_mode_bar.dart';
import '../widgets/continuous_sheet_viewport.dart';
import '../widgets/display_settings_sheet.dart';
import '../widgets/edit_inspector.dart';
import '../widgets/fingering_radial_picker.dart';
import '../widgets/fingering_toolbar.dart';
import '../widgets/horizontal_sheet_page.dart';
import '../widgets/horizontal_stave_strip_viewport.dart';
import '../widgets/metronome_widgets.dart';
import '../widgets/mic_follow_diagnostic_sheet.dart';
import '../widgets/mini_piano_strip.dart';
import '../widgets/practice_section_sheet.dart';
import '../widgets/reader_hud_bars.dart';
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
part 'cmusic_reader_edit.dart';
part 'cmusic_reader_practice.dart';
part 'cmusic_reader_follow_audio.dart';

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
  void _setState(VoidCallback fn) => setState(fn);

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
  bool _lastAutoCenterEnabled = true;
  bool _lastHorizontalStripEnabled = false;
  bool _lastContinuousScrollEnabled = true;
  (int pageIndex, double? nativeY)? _pendingVerticalAnchor;
  StripPosition? _pendingHorizontalPosition;
  StripPosition? _lastHorizontalPosition;
  PracticeSection? _activePracticeSection;
  int _sectionLoopCount = 0;
  bool _pickingSectionStart = false;
  bool _pickingSectionEnd = false;
  StripPosition? _draftSectionStart;
  late final MusicFollowService _musicFollowService;
  late final AudioSyncService _audioSyncService;
  late final ScorePlaybackService _scorePlaybackService;
  late final MetronomeService _metronomeService;
  final FingeringStoreService _fingeringStore = const FingeringStoreService();
  bool _piecePrefersFlats = false;
  bool? _preferFlatsOverride;
  bool _pianoStripsFullScreen = false;
  String? _lastShownMusicFollowError;
  bool _lastStaveFocusEnabled = false;
  HandIsolationMode _lastHandIsolationMode = HandIsolationMode.both;
  Timer? _savePositionTimer;
  List<String> _siblingPaths = const [];

  // External fingering annotation state (never written into .cmusic archives)
  List<FingeringAnnotation> _fingerings = const [];
  final List<List<FingeringAnnotation>> _fingeringUndoStack = [];
  bool _fingeringMode = false;
  String _activeFinger = '1';
  bool _fingeringEraserMode = false;
  List<FingeringAnnotation>? _preDragFingeringsSnapshot;
  _RadialFingeringPickState? _radialPicker;
  final GlobalKey _readerStackKey = GlobalKey();

  // Edit & Add state
  final CmusicUndoManager _undoManager = CmusicUndoManager();
  int? _selectedPageIndex;
  CmusicFeature? _selectedFeature;
  DateTime? _lastNudgeAt;
  CmusicFeature? _lastNudgeTarget;
  String? _lastNudgeKind;
  bool _inspectorOnLeft = false;
  AddCategory _addCategory = AddCategory.note;
  String _addNoteType = 'quarter';
  String _addAccidentalType = 'sharp';

  bool _lastMetronomeRunning = false;
  int _lastMetronomeBpm = 100;
  final Set<int> _rebakingPages = {};
  final Set<int> _pendingRebakePages = {};

  late final PageController _pageController;
  final GlobalKey<ContinuousSheetViewportState> _verticalViewportKey = GlobalKey();
  final GlobalKey<HorizontalStaveStripViewportState> _stripViewportKey = GlobalKey();
  final FocusNode _keyboardFocusNode = FocusNode();

  // Notifier bumped whenever a page finishes decoding/baking or selection changes
  // so CustomPaint repaints directly without rebuilding the entire reader widget tree.
  final ValueNotifier<int> _imageVersion = ValueNotifier<int>(0);

  // Cached page images: when colors are enabled, all pages are pre-baked on open and kept
  // in `_bakedImages` (without holding duplicate raw `_baseImages`) so fast scrolling has
  // zero live decoding or baking lag. In B&W mode, decoded pages are cached in `_baseImages`.
  final Map<int, ui.Image> _baseImages = {};
  final Map<int, ui.Image> _bakedImages = {};
  final Set<int> _unreadablePages = {};
  final List<int> _priorityPages = [];
  bool _precacheRunning = false;
  int _precacheGeneration = 0;
  bool _lastColorsEnabled = true;
  String _bakedSchemeSignature = '';

  @override
  void initState() {
    super.initState();
    _pageController = PageController(initialPage: 0);
    _bakedSchemeSignature = _computeSchemeSignature();
    _lastColorsEnabled = widget.settings.colorsEnabled;
    _lastStaveFocusEnabled = widget.settings.staveFocusMode;
    _lastStripPadding = widget.settings.staveVerticalPadding;
    _lastAutoCenterEnabled = widget.settings.autoCenterByBarlines;
    _lastHorizontalStripEnabled = widget.settings.horizontalStaveStrip;
    _lastContinuousScrollEnabled = widget.settings.continuousScroll;
    _lastHandIsolationMode = widget.settings.handIsolationMode;
    _metronomeService = MetronomeService(
      bpm: widget.settings.metronomeBpm,
      beatsPerMeasure: widget.settings.metronomeBeatsPerMeasure,
      accentFirst: widget.settings.metronomeAccentFirst,
      volume: widget.settings.metronomeVolume,
      soundEnabled: widget.settings.metronomeSoundEnabled,
    )..addListener(_onMetronomeChanged);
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
    _scorePlaybackService = ScorePlaybackService(
      bpm: widget.settings.scorePlaybackBpm,
      onPlaybackFrame: _handleScorePlaybackFrame,
      onLoopWrapped: () {
        if (mounted) setState(() => _sectionLoopCount++);
      },
    )..addListener(_onScorePlaybackChanged);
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

  void _disposeImageDeferred(ui.Image? img) {
    if (img == null) return;
    // Defer disposal until after the current frame finishes compositing so Paged-mode
    // widgets or in-flight paint passes never touch a disposed GPU image.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      img.dispose();
    });
  }

  @override
  void dispose() {
    _savePositionTimer?.cancel();
    _saveLastPositionNow();
    widget.settings.removeListener(_onSettingsChanged);
    _metronomeService.removeListener(_onMetronomeChanged);
    _metronomeService.dispose();
    _musicFollowService.removeListener(_onMusicFollowChanged);
    _musicFollowService.dispose();
    _audioSyncService.removeListener(_onAudioSyncChanged);
    _audioSyncService.dispose();
    _scorePlaybackService.removeListener(_onScorePlaybackChanged);
    _scorePlaybackService.dispose();
    _session?.closeSync();
    _restoreSystemUi();
    _pageController.dispose();
    _keyboardFocusNode.dispose();
    _imageVersion.dispose();
    for (final img in _bakedImages.values) {
      _disposeImageDeferred(img);
    }
    _bakedImages.clear();
    for (final img in _baseImages.values) {
      _disposeImageDeferred(img);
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

  void _onMetronomeChanged() {
    if (!mounted) return;
    // MetronomeFloatingPill listens directly to _metronomeService for beat pulses;
    // only rebuild the full reader scaffold when running state or BPM changes.
    if (_metronomeService.isRunning != _lastMetronomeRunning ||
        _metronomeService.bpm != _lastMetronomeBpm) {
      _lastMetronomeRunning = _metronomeService.isRunning;
      _lastMetronomeBpm = _metronomeService.bpm;
      setState(() {});
    }
  }

  void _onScorePlaybackChanged() {
    if (mounted) {
      setState(() {});
      _imageVersion.value++;
    }
  }

  int _lastScorePlaybackTrackedIndex = -1;

  void _handleScorePlaybackFrame(double fractionalEventIndex, int discreteEventIndex) {
    if (!mounted || _scoreTimeline.isEmpty) return;
    final inStrip = widget.settings.horizontalStaveStrip && _mode == ReaderMode.view;
    final safeIdx = discreteEventIndex.clamp(0, _scoreTimeline.length - 1);
    final ev = _scoreTimeline[safeIdx];
    final beatChanged = safeIdx != _lastScorePlaybackTrackedIndex;

    if (inStrip) {
      _stripViewportKey.currentState?.scrollToFractionalEvent(fractionalEventIndex);
    } else if (_mode == ReaderMode.view &&
        widget.settings.continuousScroll &&
        beatChanged) {
      if (_isStaveHalfPageTurnActive(context)) {
        _verticalViewportKey.currentState?.applyHalfPageForEvent(ev, animate: true);
      } else if (_isPageHalfTurnActive(context)) {
        _verticalViewportKey.currentState?.applyPageHalfForEvent(ev, animate: true);
      } else {
        _verticalViewportKey.currentState?.scrollToEvent(ev, _stripSegments, animate: true);
      }
    }
    _lastScorePlaybackTrackedIndex = safeIdx;

    if (ev.segmentIndex != _currentStripIndex || ev.pageIndex != _currentPage) {
      setState(() {
        _currentStripIndex = ev.segmentIndex.clamp(0, math.max(0, _stripSegments.length - 1));
        _currentPage = ev.pageIndex;
      });
      _preloadAround(ev.pageIndex, bakeNow: true);
      _scheduleSaveLastPosition();
    }
    if (beatChanged) {
      _imageVersion.value++;
    }
  }

  Future<void> _toggleScorePlayback() async {
    if (_scorePlaybackService.isPlaying) {
      await _scorePlaybackService.pause();
      return;
    }
    if (_scoreTimeline.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No labeled notes found in this score to play.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (_musicFollowService.isActive) {
      await _musicFollowService.stop();
      if (!mounted) return;
    }
    if (_audioSyncService.isPlaying) {
      await _audioSyncService.pause();
      if (!mounted) return;
    }
    if (!widget.settings.showMiniPiano) {
      await widget.settings.setShowMiniPiano(true);
      if (!mounted) return;
    }
    final loopBounds = _resolveActiveLoopBounds();
    var startIdx = _findStartEventIndexForCurrentViewport();
    if (loopBounds != null && (startIdx < loopBounds.$1 || startIdx > loopBounds.$2)) {
      startIdx = loopBounds.$1;
    }
    _lastScorePlaybackTrackedIndex = -1;
    await _scorePlaybackService.togglePlayPause(
      timeline: _scoreTimeline,
      startIndex: startIdx,
      loopStartIndex: loopBounds?.$1,
      loopEndIndex: loopBounds?.$2,
    );
  }

  void _captureStripToVerticalAnchor() {
    final activeEv = _musicFollowService.isActive
        ? _musicFollowService.currentEvent
        : (_scorePlaybackService.isActive ? _scorePlaybackService.currentEvent : null);
    final pos = activeEv != null
        ? StripPosition(segmentIndex: activeEv.segmentIndex, fracX: activeEv.segmentFracX)
        : (_stripViewportKey.currentState?.getCurrentPlayheadPosition() ??
            StripPosition(segmentIndex: _currentStripIndex, fracX: 0.0));
    _lastHorizontalPosition = pos;
    if (_stripSegments.isEmpty) return;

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

  void _captureVerticalToStripAnchor({(int, double)? vertAnchorOverride}) {
    if (_stripSegments.isEmpty) return;
    final activeEv = _musicFollowService.isActive
        ? _musicFollowService.currentEvent
        : (_scorePlaybackService.isActive ? _scorePlaybackService.currentEvent : null);
    StripPosition targetPos;
    if (activeEv != null) {
      targetPos = StripPosition(
        segmentIndex: activeEv.segmentIndex.clamp(0, _stripSegments.length - 1),
        fracX: activeEv.segmentFracX,
      );
    } else {
      final vertAnchor = vertAnchorOverride ??
          (widget.settings.continuousScroll
              ? _verticalViewportKey.currentState?.getCurrentVerticalAnchor(viewportFracY: 0.40)
              : null);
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

  ScoreLastPosition? _captureCurrentPosition() {
    final doc = _session?.document;
    if (doc == null || doc.pages.isEmpty) return null;
    final inStrip = widget.settings.horizontalStaveStrip && _stripSegments.isNotEmpty;
    final stripPos = inStrip
        ? (_stripViewportKey.currentState?.getCurrentPlayheadPosition() ?? _lastHorizontalPosition)
        : _lastHorizontalPosition;
    final vertAnchor = (!inStrip && widget.settings.continuousScroll)
        ? _verticalViewportKey.currentState?.getCurrentVerticalAnchor(viewportFracY: 0.40)
        : null;
    final int segIdx = (stripPos?.segmentIndex ?? _currentStripIndex)
        .clamp(0, math.max(0, _stripSegments.length - 1))
        .toInt();
    final pageIdx = (vertAnchor?.$1 ?? _currentPage).clamp(0, doc.pages.length - 1);
    final staveIdx = _staveAreas.isNotEmpty
        ? _currentStaveIndex.clamp(0, _staveAreas.length - 1)
        : 0;
    return ScoreLastPosition(
      pageIndex: pageIdx,
      staveIndex: staveIdx,
      stripSegmentIndex: segIdx,
      stripFracX: stripPos?.fracX ?? 0.0,
      verticalNativeY: vertAnchor?.$2,
    );
  }

  void _scheduleSaveLastPosition() {
    if (_session == null) return;
    _savePositionTimer?.cancel();
    _savePositionTimer = Timer(const Duration(milliseconds: 400), _saveLastPositionNow);
  }

  void _saveLastPositionNow() {
    final pos = _captureCurrentPosition();
    if (pos == null) return;
    unawaited(widget.settings.saveLastPosition(widget.filePath, pos));
  }

  void _openMetronomeSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => MetronomeControlSheet(
        metronome: _metronomeService,
        settings: widget.settings,
      ),
    );
  }

  void _toggleFingeringMode() {
    setState(() {
      _fingeringMode = !_fingeringMode;
      _radialPicker = null;
      _preDragFingeringsSnapshot = null;
      if (_fingeringMode) {
        _hudVisible = true;
        if (!widget.settings.showFingerings) {
          unawaited(widget.settings.setShowFingerings(true));
        }
      }
    });
    _imageVersion.value++;
  }

  int _findFingeringHitIndex(
    int pageIndex,
    double normX,
    double normY,
    double pagePxW,
    double pagePxH, {
    double hitRadiusPx = 22.0,
  }) {
    final safeW = math.max(1.0, pagePxW);
    final safeH = math.max(1.0, pagePxH);
    int hitIdx = -1;
    double bestDist = double.infinity;
    for (var i = 0; i < _fingerings.length; i++) {
      final f = _fingerings[i];
      if (f.pageIndex != pageIndex) continue;
      final dx = (f.normX - normX) * safeW;
      final dy = (f.normY - normY) * safeH;
      final d = math.sqrt(dx * dx + dy * dy);
      if (d <= hitRadiusPx && d < bestDist) {
        bestDist = d;
        hitIdx = i;
      }
    }
    return hitIdx;
  }

  (double, double) _resolvePlacementCoords(
    int pageIndex,
    double normX,
    double normY, {
    String? ignoreAnnotationId,
  }) {
    if (!widget.settings.fingeringNoteSnap) {
      return (normX.clamp(0.0, 1.0), normY.clamp(0.0, 1.0));
    }
    final pages = _session?.document.pages;
    final page = (pages != null && pageIndex >= 0 && pageIndex < pages.length)
        ? pages[pageIndex]
        : null;
    final existingOnPage = _fingerings
        .where((f) => f.pageIndex == pageIndex)
        .toList(growable: false);
    final snapped = FingeringNoteSnapper.snap(
      page: page,
      normX: normX,
      normY: normY,
      existingOnPage: existingOnPage,
      ignoreAnnotationId: ignoreAnnotationId,
      sizeScale: widget.settings.fingeringSize.scale,
    );
    return (snapped.normX, snapped.normY);
  }

  void _handleFingeringTap(
    int pageIndex,
    double normX,
    double normY,
    double pagePxW,
    double pagePxH,
  ) {
    if (_radialPicker != null) {
      setState(() => _radialPicker = null);
      return;
    }
    final hitIdx = _findFingeringHitIndex(pageIndex, normX, normY, pagePxW, pagePxH);
    final next = List<FingeringAnnotation>.from(_fingerings);
    bool erased = false;
    if (hitIdx >= 0) {
      _pushFingeringUndo();
      final existing = next[hitIdx];
      if (_fingeringEraserMode || existing.label == _activeFinger) {
        next.removeAt(hitIdx);
        erased = true;
      } else {
        next[hitIdx] = existing.copyWith(label: _activeFinger);
      }
    } else if (!_fingeringEraserMode) {
      _pushFingeringUndo();
      final (finalX, finalY) = _resolvePlacementCoords(pageIndex, normX, normY);
      next.add(
        FingeringAnnotation(
          id: 'fg_${DateTime.now().microsecondsSinceEpoch}_${next.length}',
          pageIndex: pageIndex,
          normX: finalX,
          normY: finalY,
          label: _activeFinger,
        ),
      );
    } else {
      return;
    }

    if (erased) {
      HapticFeedback.lightImpact();
    } else {
      HapticFeedback.selectionClick();
    }
    setState(() => _fingerings = List<FingeringAnnotation>.unmodifiable(next));
    _imageVersion.value++;
    unawaited(_fingeringStore.save(widget.filePath, _fingerings));
  }

  void _handleFingeringDragStart(String id) {
    if (_radialPicker != null) {
      setState(() => _radialPicker = null);
    }
    _preDragFingeringsSnapshot = List<FingeringAnnotation>.from(_fingerings);
    HapticFeedback.selectionClick();
  }

  void _handleFingeringDragUpdate(String id, int pageIndex, double normX, double normY) {
    final idx = _fingerings.indexWhere((f) => f.id == id);
    if (idx < 0) return;
    final (finalX, finalY) = _resolvePlacementCoords(
      pageIndex,
      normX,
      normY,
      ignoreAnnotationId: id,
    );
    final current = _fingerings[idx];
    if (current.pageIndex == pageIndex &&
        (current.normX - finalX).abs() < 1e-4 &&
        (current.normY - finalY).abs() < 1e-4) {
      return;
    }
    final next = List<FingeringAnnotation>.from(_fingerings);
    next[idx] = current.copyWith(pageIndex: pageIndex, normX: finalX, normY: finalY);
    setState(() => _fingerings = List<FingeringAnnotation>.unmodifiable(next));
    _imageVersion.value++;
  }

  void _handleFingeringDragEnd(String id) {
    final snapshot = _preDragFingeringsSnapshot;
    _preDragFingeringsSnapshot = null;
    if (snapshot != null) {
      _fingeringUndoStack.add(snapshot);
      if (_fingeringUndoStack.length > 50) {
        _fingeringUndoStack.removeAt(0);
      }
    }
    HapticFeedback.selectionClick();
    unawaited(_fingeringStore.save(widget.filePath, _fingerings));
  }

  void _handleFingeringDragCancel(String id) {
    final snapshot = _preDragFingeringsSnapshot;
    _preDragFingeringsSnapshot = null;
    if (snapshot != null) {
      setState(() => _fingerings = List<FingeringAnnotation>.unmodifiable(snapshot));
      _imageVersion.value++;
    }
  }

  Offset? _globalToReaderStackLocal(Offset globalPos) {
    final box = _readerStackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    return box.globalToLocal(globalPos);
  }

  Size _readerStackSize() {
    final box = _readerStackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box != null && box.hasSize) return box.size;
    return MediaQuery.sizeOf(context);
  }

  void _handleFingeringLongPressStart(
    int pageIndex,
    double normX,
    double normY,
    double pagePxW,
    double pagePxH,
    Offset globalPos,
  ) {
    final anchorLocal = _globalToReaderStackLocal(globalPos);
    if (anchorLocal == null) return;
    final hitIdx = _findFingeringHitIndex(
      pageIndex,
      normX,
      normY,
      pagePxW,
      pagePxH,
      hitRadiusPx: 24.0,
    );
    HapticFeedback.mediumImpact();
    setState(() {
      _radialPicker = _RadialFingeringPickState(
        pageIndex: pageIndex,
        normX: normX,
        normY: normY,
        anchorLocal: anchorLocal,
        existingAnnotationId: hitIdx >= 0 ? _fingerings[hitIdx].id : null,
        highlightedChoice: null,
      );
    });
  }

  void _handleFingeringLongPressMove(Offset globalPos) {
    final picker = _radialPicker;
    if (picker == null) return;
    final localPos = _globalToReaderStackLocal(globalPos);
    if (localPos == null) return;
    final nextChoice = FingeringRadialPicker.hitTestChoice(
      anchor: picker.anchorLocal,
      viewportSize: _readerStackSize(),
      pointerPos: localPos,
      showErase: picker.existingAnnotationId != null,
    );
    if (nextChoice != picker.highlightedChoice) {
      if (nextChoice != null) {
        HapticFeedback.selectionClick();
      }
      setState(() {
        _radialPicker = picker.copyWith(highlightedChoice: nextChoice, clearHighlight: nextChoice == null);
      });
    }
  }

  void _handleFingeringLongPressEnd(Offset globalPos) {
    final picker = _radialPicker;
    if (picker == null) return;
    final localPos = _globalToReaderStackLocal(globalPos);
    final finalChoice = localPos != null
        ? FingeringRadialPicker.hitTestChoice(
            anchor: picker.anchorLocal,
            viewportSize: _readerStackSize(),
            pointerPos: localPos,
            showErase: picker.existingAnnotationId != null,
          )
        : picker.highlightedChoice;
    if (finalChoice == null) {
      // User lifted in the center dead-zone: leave wheel open for tap selection.
      if (picker.highlightedChoice != null) {
        setState(() => _radialPicker = picker.copyWith(clearHighlight: true));
      }
      return;
    }
    if (finalChoice == FingeringRadialPicker.eraseChoiceId) {
      _eraseFromRadialPicker();
    } else {
      _stampFromRadialPicker(finalChoice);
    }
  }

  void _stampFromRadialPicker(String digit) {
    final picker = _radialPicker;
    if (picker == null) return;
    _pushFingeringUndo();
    final next = List<FingeringAnnotation>.from(_fingerings);
    final existingIdx = picker.existingAnnotationId != null
        ? next.indexWhere((f) => f.id == picker.existingAnnotationId)
        : -1;
    if (existingIdx >= 0) {
      next[existingIdx] = next[existingIdx].copyWith(label: digit);
    } else {
      final (finalX, finalY) =
          _resolvePlacementCoords(picker.pageIndex, picker.normX, picker.normY);
      next.add(
        FingeringAnnotation(
          id: 'fg_${DateTime.now().microsecondsSinceEpoch}_${next.length}',
          pageIndex: picker.pageIndex,
          normX: finalX,
          normY: finalY,
          label: digit,
        ),
      );
    }
    HapticFeedback.selectionClick();
    setState(() {
      _activeFinger = digit;
      _fingeringEraserMode = false;
      _radialPicker = null;
      _fingerings = List<FingeringAnnotation>.unmodifiable(next);
    });
    _imageVersion.value++;
    unawaited(_fingeringStore.save(widget.filePath, _fingerings));
  }

  void _eraseFromRadialPicker() {
    final picker = _radialPicker;
    if (picker == null || picker.existingAnnotationId == null) {
      setState(() => _radialPicker = null);
      return;
    }
    final next = List<FingeringAnnotation>.from(_fingerings);
    final idx = next.indexWhere((f) => f.id == picker.existingAnnotationId);
    if (idx < 0) {
      setState(() => _radialPicker = null);
      return;
    }
    _pushFingeringUndo();
    next.removeAt(idx);
    HapticFeedback.lightImpact();
    setState(() {
      _radialPicker = null;
      _fingerings = List<FingeringAnnotation>.unmodifiable(next);
    });
    _imageVersion.value++;
    unawaited(_fingeringStore.save(widget.filePath, _fingerings));
  }

  void _pushFingeringUndo() {
    _fingeringUndoStack.add(List<FingeringAnnotation>.from(_fingerings));
    if (_fingeringUndoStack.length > 50) {
      _fingeringUndoStack.removeAt(0);
    }
  }

  void _undoFingering() {
    if (_fingeringUndoStack.isEmpty) return;
    final prev = _fingeringUndoStack.removeLast();
    setState(() => _fingerings = List<FingeringAnnotation>.unmodifiable(prev));
    _imageVersion.value++;
    unawaited(_fingeringStore.save(widget.filePath, _fingerings));
  }

  Future<void> _clearFingeringsOnCurrentPage() async {
    final count = _fingerings.where((f) => f.pageIndex == _currentPage).length;
    if (count == 0) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear Page Fingerings?'),
        content: Text(
          'Remove all $count fingering marking${count == 1 ? '' : 's'} on page ${_currentPage + 1}? '
          'Your .cmusic file is not modified.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    _pushFingeringUndo();
    final remaining = _fingerings.where((f) => f.pageIndex != _currentPage).toList();
    setState(() => _fingerings = List<FingeringAnnotation>.unmodifiable(remaining));
    _imageVersion.value++;
    unawaited(_fingeringStore.save(widget.filePath, _fingerings));
  }

  ScoreBeatEvent? _resolveActivePianoEvent() {
    if (_scoreTimeline.isEmpty) return null;
    if (_audioSyncService.hasAudio) {
      final idx = _audioSyncService.currentEventIndex;
      if (idx >= 0 && idx < _scoreTimeline.length) return _scoreTimeline[idx];
    }
    if (_scorePlaybackService.isActive && _scorePlaybackService.currentEvent != null) {
      return _scorePlaybackService.currentEvent;
    }
    if (_musicFollowService.isActive && _musicFollowService.currentEvent != null) {
      return _musicFollowService.currentEvent;
    }
    // When idle, display the first event of the active stave (or active page) so learners
    // see the upcoming chord on the color-coded piano strip.
    if (widget.settings.horizontalStaveStrip) {
      final idx = _stripViewportKey.currentState?.findClosestEventAtPlayhead();
      if (idx != null && idx >= 0 && idx < _scoreTimeline.length) {
        return _scoreTimeline[idx];
      }
      final segMatch = _scoreTimeline.indexWhere((e) => e.segmentIndex == _currentStripIndex);
      if (segMatch >= 0) return _scoreTimeline[segMatch];
    }
    final pageMatch = _scoreTimeline.indexWhere((e) => e.pageIndex == _currentPage);
    return pageMatch >= 0 ? _scoreTimeline[pageMatch] : _scoreTimeline.first;
  }

  void _handleAudioScrollFrame(double fractionalEventIndex, int discreteEventIndex) {
    if (!mounted) return;
    final inStrip = widget.settings.horizontalStaveStrip && !_pianoStripsFullScreen;
    final smoothPos = _audioSyncService.currentPlayheadPosition;
    if (smoothPos != null) {
      if (inStrip) {
        _stripViewportKey.currentState?.scrollToPosition(smoothPos, animate: false);
      }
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

    if (inStrip) {
      _stripViewportKey.currentState?.scrollToFractionalEvent(fractionalEventIndex);
    }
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
    final prevTimelineLen = _scoreTimeline.length;
    final segments = StaveStripFraming.extractAll(
      doc,
      verticalPaddingFraction: widget.settings.staveVerticalPadding,
      trimHorizontalWhitespace: widget.settings.autoCenterByBarlines,
    );
    final timeline = StaveStripFraming.buildScoreTimeline(
      doc,
      segments,
      handFilter: widget.settings.handIsolationMode,
    );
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
    _scorePlaybackService.setTimeline(
      timeline,
      loopStartIndex: loopBounds?.$1,
      loopEndIndex: loopBounds?.$2,
    );
    if (_musicFollowService.isActive) {
      final keepIdx = _musicFollowService.currentEventIndex;
      _musicFollowService.updateTimeline(
        timeline,
        initialIndex: keepIdx,
        loopStartIndex: loopBounds?.$1,
        loopEndIndex: loopBounds?.$2,
        clearLoopBounds: loopBounds == null,
      );
    } else {
      _musicFollowService.setLoopBounds(loopBounds?.$1, loopBounds?.$2);
    }
    if (_audioSyncService.hasAudio) {
      if (prevTimelineLen > 0 && timeline.length != prevTimelineLen) {
        // Timeline indices changed (e.g. Hand Isolation or Edit changes): unload stale audio
        // alignment cleanly so waterfall, played boxes, and video export cannot desync.
        unawaited(_audioSyncService.unload());
        if (mounted) {
          ScaffoldMessenger.of(context).clearSnackBars();
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Audio sync cleared because score notes/hand filter changed.'),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      } else {
        _audioSyncService.setPracticeSectionLoop(_activePracticeSection, timeline);
      }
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
    final colorsNow = widget.settings.colorsEnabled;
    if (newSig != _bakedSchemeSignature || colorsNow != _lastColorsEnabled) {
      _bakedSchemeSignature = newSig;
      _lastColorsEnabled = colorsNow;
      _precacheGeneration++;
      _priorityPages.clear();
      for (final img in _bakedImages.values) {
        _disposeImageDeferred(img);
      }
      _bakedImages.clear();
      for (final img in _baseImages.values) {
        _disposeImageDeferred(img);
      }
      _baseImages.clear();
      _startPrecacheAllPages(centerPage: _currentPage);
    }

    final doc = _session?.document;
    final padNow = widget.settings.staveVerticalPadding;
    final autoCenterNow = widget.settings.autoCenterByBarlines;
    final handNow = widget.settings.handIsolationMode;
    if ((padNow - _lastStripPadding).abs() > 0.001 ||
        autoCenterNow != _lastAutoCenterEnabled ||
        handNow != _lastHandIsolationMode) {
      _lastStripPadding = padNow;
      _lastAutoCenterEnabled = autoCenterNow;
      _lastHandIsolationMode = handNow;
      if (doc != null) {
        _rebuildStaveStrip(doc);
      }
    }

    final stripNow = widget.settings.horizontalStaveStrip;
    if (stripNow != _lastHorizontalStripEnabled) {
      _lastHorizontalStripEnabled = stripNow;
      if (!stripNow) {
        // Horizontal -> Vertical: capture exact stave & position before unmounting strip!
        _captureStripToVerticalAnchor();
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
        _captureVerticalToStripAnchor();
      }
      _isActivelyScrolling = false;
    }

    final contNow = widget.settings.continuousScroll;
    if (contNow != _lastContinuousScrollEnabled) {
      _lastContinuousScrollEnabled = contNow;
      _isActivelyScrolling = false;
      if (!widget.settings.horizontalStaveStrip) {
        if (contNow) {
          _pendingVerticalAnchor = (_currentPage, null);
        } else {
          final vertAnchor =
              _verticalViewportKey.currentState?.getCurrentVerticalAnchor(viewportFracY: 0.40);
          if (vertAnchor != null) {
            _currentPage = vertAnchor.$1;
          }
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
      if (staveNow && _staveAreas.isNotEmpty && !_isPageHalfTurnActive(context)) {
        final target = _verticalViewportKey.currentState?.findClosestStaveIndex(_staveAreas) ??
            StaveFocusFraming.findClosestIndex(_staveAreas, _currentPage, 0);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_isPageHalfTurnActive(context)) {
            _focusStaveIndex(target, animate: true);
          }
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
      final savedFingerings = await _fingeringStore.load(widget.filePath);
      if (!mounted) return;

      final areas = StaveFocusFraming.extractAll(session.document);
      _piecePrefersFlats = StaveStripFraming.piecePrefersFlats(session.document);
      _preferFlatsOverride = null;
      _rebuildStaveStrip(session.document);

      final totalPages = session.document.pages.length;
      final savedPos = widget.settings.lastPositionFor(widget.filePath);
      final restoredPage = (savedPos != null && totalPages > 0)
          ? savedPos.pageIndex.clamp(0, totalPages - 1)
          : 0;
      final restoredStave = (savedPos != null && areas.isNotEmpty)
          ? savedPos.staveIndex.clamp(0, areas.length - 1)
          : 0;
      final restoredStrip = (savedPos != null && _stripSegments.isNotEmpty)
          ? savedPos.stripSegmentIndex.clamp(0, _stripSegments.length - 1)
          : 0;
      final restoredFracX = savedPos?.stripFracX ?? 0.0;

      if (savedPos != null) {
        if (widget.settings.horizontalStaveStrip && _stripSegments.isNotEmpty) {
          final pos = StripPosition(segmentIndex: restoredStrip, fracX: restoredFracX);
          _pendingHorizontalPosition = pos;
          _lastHorizontalPosition = pos;
        } else if (widget.settings.continuousScroll && !widget.settings.staveFocusMode) {
          if (restoredPage > 0 || (savedPos.verticalNativeY != null && savedPos.verticalNativeY! > 1.0)) {
            _pendingVerticalAnchor = (restoredPage, savedPos.verticalNativeY ?? 0.0);
          }
        }
      }

      setState(() {
        _session = session;
        _staveAreas = areas;
        _fingerings = List<FingeringAnnotation>.unmodifiable(savedFingerings);
        _currentPage = restoredPage;
        _currentStaveIndex = restoredStave;
        _currentStripIndex = restoredStrip;
        _loading = false;
      });
      _unreadablePages.clear();
      _startPrecacheAllPages(centerPage: restoredPage);
      if (widget.settings.staveFocusMode && areas.isNotEmpty && !widget.settings.horizontalStaveStrip) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusStaveIndex(restoredStave, animate: false);
        });
      } else if (!widget.settings.horizontalStaveStrip &&
          !widget.settings.continuousScroll &&
          restoredPage > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_pageController.hasClients) return;
          final spread = _isTwoPageSpread(context);
          final targetSlot = spread ? restoredPage ~/ 2 : restoredPage;
          _pageController.jumpToPage(targetSlot);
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

  static const int _maxCachedPagesGuard = 100;

  int _targetBakeWidth(int totalPages) {
    if (totalPages <= 25) return 1400;
    if (totalPages <= 55) return 1150;
    return 960;
  }

  Map<int, ui.Image> get _activeImageCache =>
      widget.settings.colorsEnabled ? _bakedImages : _baseImages;

  bool _hasCachedDisplayImage(int pageIndex) => _activeImageCache.containsKey(pageIndex);

  Future<ui.Image?> _decodePageForBake(CmusicArchiveSession session, int pageIndex, int maxWidth) async {
    final bytes = session.readPageImageBytes(pageIndex);
    if (bytes == null) return null;
    final pageW = session.document.pages[pageIndex].width;
    final int? targetWidth = (pageW <= 0 || pageW > maxWidth) ? maxWidth : null;
    final codec = await ui.instantiateImageCodec(bytes, targetWidth: targetWidth);
    try {
      final frame = await codec.getNextFrame();
      return frame.image;
    } finally {
      codec.dispose();
    }
  }

  void _startPrecacheAllPages({required int centerPage}) {
    final total = _session?.document.pages.length ?? 0;
    if (total == 0) return;
    _prioritizeAround(centerPage);
    unawaited(_runPrecacheLoop(_precacheGeneration));
  }

  void _prioritizeAround(int centerPage) {
    final total = _session?.document.pages.length ?? 0;
    if (total == 0) return;
    final cache = _activeImageCache;
    // Insert center and immediate neighbors at the front so visible pages render first.
    for (final delta in const [2, -2, 1, -1, 0]) {
      final idx = centerPage + delta;
      if (idx < 0 || idx >= total) continue;
      if (cache.containsKey(idx) || _unreadablePages.contains(idx)) continue;
      _priorityPages.remove(idx);
      _priorityPages.insert(0, idx);
    }
  }

  Future<void> _ensureBaseDecoded(int pageIndex) async {
    final session = _session;
    if (session == null) return;
    final total = session.document.pages.length;
    if (pageIndex < 0 || pageIndex >= total) return;
    if (_activeImageCache.containsKey(pageIndex) || _unreadablePages.contains(pageIndex)) {
      return;
    }
    _priorityPages.remove(pageIndex);
    _priorityPages.insert(0, pageIndex);
    unawaited(_runPrecacheLoop(_precacheGeneration));
  }

  /// Immediately re-bake a single edited page (rare Edit/Add path) so changes appear live.
  /// Decodes the page on demand, bakes it, and disposes the temporary base image.
  Future<void> _rebakePageNow(int pageIndex) async {
    final session = _session;
    if (session == null) return;
    final total = session.document.pages.length;
    if (pageIndex < 0 || pageIndex >= total) return;
    if (_rebakingPages.contains(pageIndex)) {
      _pendingRebakePages.add(pageIndex);
      return;
    }
    _rebakingPages.add(pageIndex);
    try {
      do {
        _pendingRebakePages.remove(pageIndex);
        if (!mounted) return;
        if (!widget.settings.colorsEnabled) {
          setState(() {});
          return;
        }
        final genAtStart = _precacheGeneration;
        final sigAtStart = _bakedSchemeSignature;
        final maxW = _targetBakeWidth(total);
        ui.Image? rawImg;
        try {
          rawImg = await _decodePageForBake(session, pageIndex, maxW);
          if (rawImg == null || !mounted || genAtStart != _precacheGeneration) {
            rawImg?.dispose();
            return;
          }
          final baked = await SheetMusicPainter.bakeColoredPage(
            rawImg,
            session.document.pages[pageIndex],
            widget.settings.activeScheme,
            maxWidth: maxW,
          );
          if (!mounted ||
              genAtStart != _precacheGeneration ||
              sigAtStart != _bakedSchemeSignature) {
            baked.dispose();
            return;
          }
          _disposeImageDeferred(_bakedImages[pageIndex]);
          _bakedImages[pageIndex] = baked;
          _imageVersion.value++;
          if (!widget.settings.continuousScroll && mounted) setState(() {});
        } catch (_) {
        } finally {
          rawImg?.dispose();
        }
      } while (_pendingRebakePages.contains(pageIndex) && mounted);
    } finally {
      _rebakingPages.remove(pageIndex);
    }
  }

  int? _pickNextPageToPrecache(int total) {
    final cache = _activeImageCache;
    while (_priorityPages.isNotEmpty) {
      final candidate = _priorityPages.removeAt(0);
      if (candidate >= 0 &&
          candidate < total &&
          !cache.containsKey(candidate) &&
          !_unreadablePages.contains(candidate)) {
        return candidate;
      }
    }
    // Expand outward from `_currentPage` until every page in the score is cached.
    final center = _currentPage.clamp(0, total - 1);
    if (!cache.containsKey(center) && !_unreadablePages.contains(center)) {
      return center;
    }
    for (var dist = 1; dist < total; dist++) {
      final next = center + dist;
      if (next < total && !cache.containsKey(next) && !_unreadablePages.contains(next)) {
        return next;
      }
      final prev = center - dist;
      if (prev >= 0 && !cache.containsKey(prev) && !_unreadablePages.contains(prev)) {
        return prev;
      }
    }
    return null;
  }

  void _trimCacheIfAnthology(Map<int, ui.Image> cache) {
    if (cache.length <= _maxCachedPagesGuard) return;
    int? farthestKey;
    int maxDist = -1;
    for (final k in cache.keys) {
      final d = (k - _currentPage).abs();
      if (d > maxDist) {
        maxDist = d;
        farthestKey = k;
      }
    }
    if (farthestKey != null) {
      _disposeImageDeferred(cache.remove(farthestKey));
    }
  }

  /// Pre-renders and caches ALL pages of the open score into GPU textures (outward from the
  /// current page), keeping them cached for instant zero-lag fast scrolling.
  Future<void> _runPrecacheLoop(int generation) async {
    if (_precacheRunning) return;
    _precacheRunning = true;
    try {
      while (mounted && generation == _precacheGeneration) {
        final session = _session;
        if (session == null) break;
        final total = session.document.pages.length;
        if (total == 0) break;

        final target = _pickNextPageToPrecache(total);
        if (target == null) break;

        final colorsEnabled = widget.settings.colorsEnabled;
        final sigAtStart = _bakedSchemeSignature;
        final maxW = _targetBakeWidth(total);

        ui.Image? rawImg;
        try {
          rawImg = await _decodePageForBake(session, target, maxW);
        } catch (_) {
          _unreadablePages.add(target);
          continue;
        }
        if (rawImg == null) {
          _unreadablePages.add(target);
          continue;
        }
        if (!mounted || generation != _precacheGeneration) {
          rawImg.dispose();
          break;
        }

        if (colorsEnabled) {
          ui.Image? baked;
          try {
            baked = await SheetMusicPainter.bakeColoredPage(
              rawImg,
              session.document.pages[target],
              widget.settings.activeScheme,
              maxWidth: maxW,
            );
          } catch (_) {
            await Future<void>.delayed(const Duration(milliseconds: 16));
            continue;
          } finally {
            rawImg.dispose();
          }
          if (!mounted ||
              generation != _precacheGeneration ||
              sigAtStart != _bakedSchemeSignature) {
            baked.dispose();
            break;
          }
          _disposeImageDeferred(_bakedImages[target]);
          _bakedImages[target] = baked;
          _trimCacheIfAnthology(_bakedImages);
        } else {
          _disposeImageDeferred(_baseImages[target]);
          _baseImages[target] = rawImg;
          _trimCacheIfAnthology(_baseImages);
        }

        _imageVersion.value++;
        if (!widget.settings.continuousScroll && mounted) setState(() {});

        // Yield briefly to keep frames smooth while still caching the entire score rapidly.
        await Future<void>.delayed(
          _isActivelyScrolling ? const Duration(milliseconds: 12) : Duration.zero,
        );
      }
    } finally {
      _precacheRunning = false;
      // If a newer generation was requested while winding down, kick it off immediately.
      if (mounted && generation != _precacheGeneration && _session != null) {
        unawaited(_runPrecacheLoop(_precacheGeneration));
      }
    }
  }

  Future<void> _drainBakeQueue() => _runPrecacheLoop(_precacheGeneration);

  ui.Image? _displayImageForPage(int pageIndex) {
    final img = _activeImageCache[pageIndex];
    if (img != null) return img;
    if (!_unreadablePages.contains(pageIndex)) {
      scheduleMicrotask(() {
        if (mounted) unawaited(_ensureBaseDecoded(pageIndex));
      });
    }
    return null;
  }

  void _preloadAround(int centerPage, {bool bakeNow = true}) {
    final total = _session?.document.pages.length ?? 0;
    if (total == 0) return;
    _prioritizeAround(centerPage);
    if (bakeNow) {
      unawaited(_runPrecacheLoop(_precacheGeneration));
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
      _scheduleSaveLastPosition();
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
    final prevMode = _mode;
    if (mode != ReaderMode.view && _fingeringMode) {
      _fingeringMode = false;
      _radialPicker = null;
      _preDragFingeringsSnapshot = null;
    }
    if (mode != ReaderMode.view && _pianoStripsFullScreen) {
      _pianoStripsFullScreen = false;
    }
    if (mode != ReaderMode.view && _musicFollowService.isActive) {
      unawaited(_musicFollowService.stop());
    }
    if (mode != ReaderMode.view && _audioSyncService.isPlaying) {
      unawaited(_audioSyncService.pause());
    }
    if (mode != ReaderMode.view && _scorePlaybackService.isPlaying) {
      unawaited(_scorePlaybackService.pause());
    }

    // Preserve exact stave/page anchor across View <-> Edit <-> Add transitions!
    final leavingStripView = prevMode == ReaderMode.view &&
        mode != ReaderMode.view &&
        widget.settings.horizontalStaveStrip &&
        _stripSegments.isNotEmpty;
    final enteringStripView = prevMode != ReaderMode.view &&
        mode == ReaderMode.view &&
        widget.settings.horizontalStaveStrip;
    (int, double)? capturedVertAnchor;

    if (leavingStripView) {
      _captureStripToVerticalAnchor();
    } else if (widget.settings.continuousScroll) {
      capturedVertAnchor =
          _verticalViewportKey.currentState?.getCurrentVerticalAnchor(viewportFracY: 0.40);
      if (capturedVertAnchor != null) {
        _pendingVerticalAnchor = capturedVertAnchor;
        _currentPage = capturedVertAnchor.$1;
      }
    }

    final doc = _session?.document;
    if (mode == ReaderMode.view && doc != null) {
      _piecePrefersFlats = StaveStripFraming.piecePrefersFlats(doc);
      _rebuildStaveStrip(doc);
      if (enteringStripView && _stripSegments.isNotEmpty) {
        _captureVerticalToStripAnchor(vertAnchorOverride: capturedVertAnchor);
      } else if (capturedVertAnchor != null && _staveAreas.isNotEmpty) {
        _currentStaveIndex = StaveFocusFraming.findClosestIndex(
          _staveAreas,
          capturedVertAnchor.$1,
          capturedVertAnchor.$2,
        );
      }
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
    _saveLastPositionNow();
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
      } else if (_isPageHalfTurnActive(context)) {
        _stepPageHalf(1);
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
      } else if (_isPageHalfTurnActive(context)) {
        _stepPageHalf(-1);
      } else if (widget.settings.staveFocusMode) {
        _stepStave(-1);
      } else {
        _stepPage(-1);
      }
    } else if (key == LogicalKeyboardKey.escape) {
      if (_pianoStripsFullScreen) {
        setState(() => _pianoStripsFullScreen = false);
      } else if (_selectedFeature != null) {
        _clearSelection();
      } else if (_fullScreen) {
        _setFullScreen(false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_undoManager.isDirty && !_pianoStripsFullScreen && !_musicFollowService.isRecording,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          if (_pianoStripsFullScreen) {
            setState(() => _pianoStripsFullScreen = false);
          } else {
            unawaited(_confirmAndExit());
          }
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
          final overlayReplacesBottomBar = _mode == ReaderMode.view &&
              !_hideBottomOverlayBar &&
              (_audioSyncService.hasAudio || _musicFollowService.isRecording);
          final showFingeringToolbar = _mode == ReaderMode.view && _fingeringMode;
          final showBottomBar =
              _hudVisible && !showInspector && !overlayReplacesBottomBar && !showFingeringToolbar;
          final showPianoStrip = doc != null &&
              _mode == ReaderMode.view &&
              widget.settings.showMiniPiano &&
              !showFingeringToolbar;
          final showFullScreenStrips =
              showPianoStrip && widget.settings.showPianoNoteStrips && _pianoStripsFullScreen;

          Widget buildMiniPiano({required bool isFullScreen}) {
            return RepaintBoundary(
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  _scorePlaybackService.frameTick,
                  _audioSyncService.progressTick,
                ]),
                builder: (context, _) {
                  final mp3Driven = _audioSyncService.hasAudio;
                  return MiniPianoStrip(
                    colorScheme: widget.settings.activeScheme,
                    timeline: _scoreTimeline,
                    activeEvent: _resolveActivePianoEvent(),
                    fractionalEventIndex: mp3Driven
                        ? _audioSyncService.fractionalEventIndex
                        : (_scorePlaybackService.isActive
                            ? _scorePlaybackService.fractionalEventIndex
                            : null),
                    eventStartBeats: mp3Driven
                        ? _audioSyncService.eventStartSec
                        : _scorePlaybackService.eventStartBeats,
                    eventDurationBeats: mp3Driven
                        ? _audioSyncService.eventDurationSec
                        : _scorePlaybackService.eventDurationBeats,
                    currentBeatPos: mp3Driven
                        ? _audioSyncService.currentTimeSec
                        : (_scorePlaybackService.isActive
                            ? _scorePlaybackService.currentBeatPos
                            : null),
                    lookAheadUnits: mp3Driven
                        ? (isFullScreen ? 6.0 : 3.6)
                        : (isFullScreen ? 11.0 : 7.0),
                    playedMidiNotes: _musicFollowService.isActive
                        ? _musicFollowService.activeDetectedMidiNotes
                        : const {},
                    preferFlats: _preferFlatsOverride ?? _piecePrefersFlats,
                    showNoteStrips: widget.settings.showPianoNoteStrips,
                    isFullScreen: isFullScreen,
                    isScorePlaying:
                        mp3Driven ? _audioSyncService.isPlaying : _scorePlaybackService.isPlaying,
                    playbackBpm: _scorePlaybackService.bpm,
                    playbackButtonLabel: mp3Driven
                        ? (_audioSyncService.isPlaying
                            ? AudioSyncService.formatSpeedLabel(_audioSyncService.playbackSpeed)
                            : 'Play')
                        : null,
                    showBpmControls: !mp3Driven,
                    audioPositionMs: mp3Driven ? _audioSyncService.positionMs : 0,
                    audioDurationMs: mp3Driven ? _audioSyncService.durationMs : 0,
                    handMode: widget.settings.handIsolationMode,
                    onCycleHandMode: (nextMode) =>
                        unawaited(widget.settings.setHandIsolationMode(nextMode)),
                    onToggleNoteStrips: (v) {
                      if (!v && _pianoStripsFullScreen) {
                        setState(() => _pianoStripsFullScreen = false);
                      }
                      unawaited(widget.settings.setShowPianoNoteStrips(v));
                    },
                    onToggleFullScreen: () {
                      final exitingFull = _pianoStripsFullScreen;
                      if (exitingFull) {
                        final activeEv = _resolveActivePianoEvent();
                        if (activeEv != null && _stripSegments.isNotEmpty) {
                          final segIdx = activeEv.segmentIndex.clamp(0, _stripSegments.length - 1);
                          final seg = _stripSegments[segIdx];
                          _pendingHorizontalPosition =
                              StripPosition(segmentIndex: segIdx, fracX: activeEv.segmentFracX);
                          _lastHorizontalPosition = _pendingHorizontalPosition;
                          _pendingVerticalAnchor =
                              (seg.pageIndex, (seg.coreTopY + seg.coreBottomY) * 0.5);
                        }
                      } else {
                        if (widget.settings.horizontalStaveStrip && _stripSegments.isNotEmpty) {
                          _captureStripToVerticalAnchor();
                        } else if (widget.settings.continuousScroll) {
                          final vert = _verticalViewportKey.currentState
                              ?.getCurrentVerticalAnchor(viewportFracY: 0.40);
                          if (vert != null) {
                            _pendingVerticalAnchor = vert;
                          }
                        }
                      }
                      setState(() => _pianoStripsFullScreen = !exitingFull);
                    },
                    onToggleSharpFlat: () => setState(() {
                      final cur = _preferFlatsOverride ?? _piecePrefersFlats;
                      _preferFlatsOverride = !cur;
                    }),
                    onToggleScorePlayback: mp3Driven
                        ? () => unawaited(_audioSyncService.togglePlayPause())
                        : () => unawaited(_toggleScorePlayback()),
                    onChangePlaybackBpm: mp3Driven
                        ? null
                        : (nextBpm) {
                            final clamped = nextBpm.clamp(
                              ScorePlaybackService.minBpm,
                              ScorePlaybackService.maxBpm,
                            );
                            _scorePlaybackService.setBpm(clamped);
                            unawaited(widget.settings.setScorePlaybackBpm(clamped));
                          },
                    onAudioSeek:
                        mp3Driven ? (ms) => unawaited(_audioSyncService.seekTo(ms)) : null,
                    onKeyTap: (midi) => unawaited(ScorePlaybackService.previewNotes([midi])),
                    onClose: () {
                      if (_pianoStripsFullScreen) {
                        setState(() => _pianoStripsFullScreen = false);
                      }
                      if (_scorePlaybackService.isPlaying) {
                        unawaited(_scorePlaybackService.pause());
                      }
                      unawaited(widget.settings.setShowMiniPiano(false));
                    },
                  );
                },
              ),
            );
          }

          final chrome = ReaderChromeTheme.of(context);
          final showFloatingTopOverlays = doc != null &&
              (_metronomeService.isRunning || _pickingSectionStart || _pickingSectionEnd);
          final topOverlayVisible = doc != null && _mode == ReaderMode.view && showTopBar;

          return KeyboardListener(
            focusNode: _keyboardFocusNode,
            autofocus: true,
            onKeyEvent: _handleKeyEvent,
            child: Scaffold(
              backgroundColor: chrome.canvasBackground,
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
                  if (showFullScreenStrips)
                    Expanded(
                      child: SafeArea(
                        child: buildMiniPiano(isFullScreen: true),
                      ),
                    )
                  else ...[
                  Expanded(
                    child: Stack(
                      key: _readerStackKey,
                      children: [
                        if (_loading)
                          Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const CircularProgressIndicator(),
                                const SizedBox(height: 16),
                                Text(
                                  'Opening score...',
                                  style: TextStyle(color: chrome.foregroundMuted),
                                ),
                              ],
                            ),
                          )
                        else if (_loadError != null || doc == null)
                          _buildErrorState(context)
                        else
                          _buildReaderCanvas(context, doc),

                        // Unified top HUD + floating overlay column so MetronomeFloatingPill and
                        // SectionPickerBanner never use hardcoded offsets or collide with the top bar.
                        if (doc != null && (_mode == ReaderMode.view || showFloatingTopOverlays))
                          Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (_mode == ReaderMode.view)
                                  IgnorePointer(
                                    ignoring: !showTopBar,
                                    child: ClipRect(
                                      child: AnimatedAlign(
                                        duration: const Duration(milliseconds: 200),
                                        curve: Curves.easeOut,
                                        alignment: Alignment.bottomCenter,
                                        heightFactor: showTopBar ? 1.0 : 0.0,
                                        child: _buildTopBar(context, doc),
                                      ),
                                    ),
                                  ),
                                if (showFloatingTopOverlays)
                                  SafeArea(
                                    top: !topOverlayVisible && _mode == ReaderMode.view,
                                    bottom: false,
                                    child: Padding(
                                      padding: const EdgeInsets.fromLTRB(12, 8, 10, 0),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        crossAxisAlignment: CrossAxisAlignment.stretch,
                                        children: [
                                          if (_metronomeService.isRunning)
                                            Align(
                                              alignment: Alignment.topRight,
                                              child: MetronomeFloatingPill(
                                                metronome: _metronomeService,
                                                onOpenControls: _openMetronomeSheet,
                                                onTogglePlay: () =>
                                                    unawaited(_metronomeService.toggle()),
                                              ),
                                            ),
                                          if (_metronomeService.isRunning &&
                                              (_pickingSectionStart || _pickingSectionEnd))
                                            const SizedBox(height: 8),
                                          if (_pickingSectionStart || _pickingSectionEnd)
                                            Center(
                                              child: SectionPickerBanner(
                                                isPickingStart: _pickingSectionStart,
                                                onUseHere: () {
                                                  final pos = _stripViewportKey.currentState
                                                      ?.getCurrentPlayheadPosition();
                                                  if (pos != null) _handleStripPointPicked(pos);
                                                },
                                                onCancel: _cancelCustomSectionPick,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                              ],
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
                                  !showFingeringToolbar &&
                                  !(!_hideBottomOverlayBar &&
                                      _mode == ReaderMode.view &&
                                      (_audioSyncService.hasAudio ||
                                          _musicFollowService.isRecording)),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (showFingeringToolbar)
                                    FingeringToolbar(
                                      activeFinger: _activeFinger,
                                      eraserMode: _fingeringEraserMode,
                                      fingeringSize: widget.settings.fingeringSize,
                                      noteSnapEnabled: widget.settings.fingeringNoteSnap,
                                      showFingerings: widget.settings.showFingerings,
                                      canUndo: _fingeringUndoStack.isNotEmpty,
                                      pageFingeringCount: _fingerings
                                          .where((f) => f.pageIndex == _currentPage)
                                          .length,
                                      onSelectFinger: (f) => setState(() => _activeFinger = f),
                                      onSetEraserMode: (e) => setState(() {
                                        _fingeringEraserMode = e;
                                        _imageVersion.value++;
                                      }),
                                      onCycleFingeringSize: () {
                                        unawaited(
                                          widget.settings
                                              .setFingeringSize(widget.settings.fingeringSize.next),
                                        );
                                        _imageVersion.value++;
                                      },
                                      onToggleNoteSnap: (v) {
                                        unawaited(widget.settings.setFingeringNoteSnap(v));
                                      },
                                      onToggleShowFingerings: (v) {
                                        unawaited(widget.settings.setShowFingerings(v));
                                        _imageVersion.value++;
                                      },
                                      onUndo: _undoFingering,
                                      onClearPage: () => unawaited(_clearFingeringsOnCurrentPage()),
                                      onDone: _toggleFingeringMode,
                                    ),
                                  if (_musicFollowService.isRecording &&
                                      _mode == ReaderMode.view &&
                                      !_hideBottomOverlayBar)
                                    SightReadRecordBar(
                                      recordingDurationMs: _musicFollowService.recordingDurationMs,
                                      manualDragCount: _musicFollowService.manualDragCount,
                                      showBoxes: widget.settings.showPlayedNoteBoxes,
                                      showCursor: widget.settings.showPlayheadCursor,
                                      showCursorNotes: widget.settings.showCursorDetectedNotes,
                                      safeAreaBottom: !showBottomBar && !_audioSyncService.hasAudio,
                                      onStopAndSave: () => unawaited(_toggleSightReadRecording()),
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
                                      showStrips: widget.settings.showMiniPiano &&
                                          widget.settings.showPianoNoteStrips,
                                      safeAreaBottom: !showBottomBar && !showPianoStrip,
                                      onToggleBoxes: (v) =>
                                          unawaited(widget.settings.setShowPlayedNoteBoxes(v)),
                                      onToggleCursor: (v) =>
                                          unawaited(widget.settings.setShowPlayheadCursor(v)),
                                      onToggleStrips: (enabled) async {
                                        if (enabled) {
                                          await widget.settings.setShowPianoNoteStrips(true);
                                          await widget.settings.setShowMiniPiano(true);
                                        } else {
                                          if (_pianoStripsFullScreen) {
                                            setState(() => _pianoStripsFullScreen = false);
                                          }
                                          await widget.settings.setShowPianoNoteStrips(false);
                                        }
                                      },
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
                                          color: AppColors.overlayPillSubtle,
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
                                                    ? AppColors.accentRed
                                                    : AppColors.accentCyan,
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
                            if (!_hudVisible &&
                                _mode == ReaderMode.view &&
                                _musicFollowService.isActive &&
                                !_musicFollowService.isRecording &&
                                !_audioSyncService.hasAudio)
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
                                      onTap: () => setState(() => _hudVisible = true),
                                      child: Tooltip(
                                        message: _musicFollowService.isMidiActive &&
                                                !_musicFollowService.isMicActive
                                            ? 'MIDI Follow active — tap to show controls'
                                            : 'Mic Follow active — tap to show controls',
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            color: AppColors.overlayPillSubtle,
                                            borderRadius: BorderRadius.circular(16),
                                            border: Border.all(
                                              color: Colors.white.withValues(alpha: 0.22),
                                            ),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Container(
                                                width: 6,
                                                height: 6,
                                                decoration: const BoxDecoration(
                                                  color: AppColors.accentCyan,
                                                  shape: BoxShape.circle,
                                                ),
                                              ),
                                              const SizedBox(width: 5),
                                              Text(
                                                _musicFollowService.isMidiActive &&
                                                        !_musicFollowService.isMicActive
                                                    ? 'MIDI'
                                                    : 'Mic',
                                                style: const TextStyle(
                                                  color: Colors.white70,
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w500,
                                                ),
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

                        if (doc != null && _fingeringMode && _radialPicker != null)
                          Positioned.fill(
                            child: FingeringRadialPicker(
                              anchor: _radialPicker!.anchorLocal,
                              viewportSize: _readerStackSize(),
                              activeFinger: _activeFinger,
                              showErase: _radialPicker!.existingAnnotationId != null,
                              highlightedChoice: _radialPicker!.highlightedChoice,
                              onSelectFinger: _stampFromRadialPicker,
                              onErase: _eraseFromRadialPicker,
                              onDismiss: () => setState(() => _radialPicker = null),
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
                  if (showPianoStrip) buildMiniPiano(isFullScreen: false),
                  ],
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
    final chrome = ReaderChromeTheme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, color: chrome.dangerAccent, size: 48),
            const SizedBox(height: 12),
            Text(
              'Could not open .cmusic file',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(color: chrome.foreground),
            ),
            const SizedBox(height: 8),
            Text(
              _loadError ?? 'Unknown error',
              textAlign: TextAlign.center,
              style: TextStyle(color: chrome.foregroundMuted),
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
            : (_scorePlaybackService.isActive
                ? _scorePlaybackService.currentEventIndex
                : (_musicFollowService.isActive ? _musicFollowService.currentEventIndex : null)),
        playheadPosition:
            _audioSyncService.hasAudio ? _audioSyncService.currentPlayheadPosition : null,
        showPlayedNoteBoxes: widget.settings.showPlayedNoteBoxes,
        showPlayheadCursor: widget.settings.showPlayheadCursor,
        showCursorDetectedNotes: widget.settings.showCursorDetectedNotes,
        detectedNotesLabel:
            _musicFollowService.isActive ? _musicFollowService.detectedPitchLabel : '',
        matchedEventIndices: _audioSyncService.hasAudio
            ? _audioSyncService.playedEventIndices
            : (_scorePlaybackService.isActive
                ? _scorePlaybackService.playedEventIndices
                : _musicFollowService.matchedEventIndices),
        skippedEventIndices: (_audioSyncService.hasAudio || _scorePlaybackService.isActive)
            ? const {}
            : _musicFollowService.skippedEventIndices,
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
            _scheduleSaveLastPosition();
          }
        },
        onManualScrollToEvent: (evIdx) {
          _musicFollowService.syncToEventIndex(evIdx);
          if (_scorePlaybackService.isActive) {
            _scorePlaybackService.seekToEventIndex(evIdx);
          }
          _scheduleSaveLastPosition();
        },
        onCursorDragStart: (startIdx) {
          _musicFollowService.beginCursorDrag(startEventIndex: startIdx);
        },
        onCursorDragUpdate: (evIdx) {
          _musicFollowService.updateCursorDragPreview(evIdx);
        },
        onCursorDragEnd: (endIdx) {
          final logged = _musicFollowService.endCursorDrag(endIdx);
          if (logged) {
            HapticFeedback.lightImpact();
          }
        },
        initialPosition: _pendingHorizontalPosition,
        handIsolationMode: widget.settings.handIsolationMode,
        fingerings: _fingerings,
        showFingerings: widget.settings.showFingerings,
        isFingeringMode: _fingeringMode,
        isFingeringEraserMode: _fingeringEraserMode,
        fingeringSizeScale: widget.settings.fingeringSize.scale,
        onFingeringTap: _handleFingeringTap,
        onFingeringLongPressStart: _handleFingeringLongPressStart,
        onFingeringLongPressMove: _handleFingeringLongPressMove,
        onFingeringLongPressEnd: _handleFingeringLongPressEnd,
        onFingeringDragStart: _handleFingeringDragStart,
        onFingeringDragUpdate: _handleFingeringDragUpdate,
        onFingeringDragEnd: _handleFingeringDragEnd,
        onFingeringDragCancel: _handleFingeringDragCancel,
      );
    }

    if (widget.settings.continuousScroll) {
      final staveHalfActive = _isStaveHalfPageTurnActive(context);
      final pageHalfActive = _isPageHalfTurnActive(context);
      return ContinuousSheetViewport(
        key: _verticalViewportKey,
        document: doc,
        mode: _mode,
        autoCenter: widget.settings.autoCenterByBarlines,
        staveFocusMode: widget.settings.staveFocusMode && _mode == ReaderMode.view && !pageHalfActive,
        halfPageTurnActive: staveHalfActive,
        pageHalfTurnActive: pageHalfActive,
        activeFocusArea: pageHalfActive ? null : _activeFocusArea,
        selectedPageIndex: _selectedPageIndex,
        selectedFeature: _selectedFeature,
        segments: _stripSegments,
        timeline: _scoreTimeline,
        activeEventIndex: (_mode == ReaderMode.view && _scorePlaybackService.isActive)
            ? _scorePlaybackService.currentEventIndex
            : ((_mode == ReaderMode.view && _musicFollowService.isActive)
                ? _musicFollowService.currentEventIndex
                : null),
        showPlayedNoteBoxes: widget.settings.showPlayedNoteBoxes,
        showPlayheadCursor: widget.settings.showPlayheadCursor,
        showCursorDetectedNotes: widget.settings.showCursorDetectedNotes,
        detectedNotesLabel:
            _musicFollowService.isActive ? _musicFollowService.detectedPitchLabel : '',
        matchedEventIndices: _scorePlaybackService.isActive
            ? _scorePlaybackService.playedEventIndices
            : _musicFollowService.matchedEventIndices,
        skippedEventIndices: _scorePlaybackService.isActive
            ? const {}
            : _musicFollowService.skippedEventIndices,
        initialPageIndex: _pendingVerticalAnchor?.$1,
        initialNativeY: _pendingVerticalAnchor?.$2,
        imageVersion: _imageVersion,
        imageForPage: _displayImageForPage,
        requestPage: (idx) => unawaited(_ensureBaseDecoded(idx)),
        onCenterTap: _toggleHud,
        onStaveEdgeStep: _stepStave,
        onPageHalfStep: _stepPageHalf,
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
            _scheduleSaveLastPosition();
          }
        },
        onManualScrollToEvent: (evIdx) {
          _musicFollowService.syncToEventIndex(evIdx);
          if (_scorePlaybackService.isActive) {
            _scorePlaybackService.seekToEventIndex(evIdx);
          }
          _scheduleSaveLastPosition();
        },
        onCursorDragStart: (startIdx) {
          _musicFollowService.beginCursorDrag(startEventIndex: startIdx);
        },
        onCursorDragUpdate: (evIdx) {
          _musicFollowService.updateCursorDragPreview(evIdx);
        },
        onCursorDragEnd: (endIdx) {
          final logged = _musicFollowService.endCursorDrag(endIdx);
          if (logged) {
            HapticFeedback.lightImpact();
          }
        },
        handIsolationMode: widget.settings.handIsolationMode,
        fingerings: _fingerings,
        showFingerings: widget.settings.showFingerings,
        isFingeringMode: _fingeringMode,
        isFingeringEraserMode: _fingeringEraserMode,
        fingeringSizeScale: widget.settings.fingeringSize.scale,
        onFingeringTap: _handleFingeringTap,
        onFingeringLongPressStart: _handleFingeringLongPressStart,
        onFingeringLongPressMove: _handleFingeringLongPressMove,
        onFingeringLongPressEnd: _handleFingeringLongPressEnd,
        onFingeringDragStart: _handleFingeringDragStart,
        onFingeringDragUpdate: _handleFingeringDragUpdate,
        onFingeringDragEnd: _handleFingeringDragEnd,
        onFingeringDragCancel: _handleFingeringDragCancel,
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
        _scheduleSaveLastPosition();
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
            fingerings: _fingerings,
            showFingerings: widget.settings.showFingerings,
            isFingeringMode: _fingeringMode,
            isFingeringEraserMode: _fingeringEraserMode,
            fingeringSizeScale: widget.settings.fingeringSize.scale,
            onFingeringTap: _handleFingeringTap,
            onFingeringLongPressStart: _handleFingeringLongPressStart,
            onFingeringLongPressMove: _handleFingeringLongPressMove,
            onFingeringLongPressEnd: _handleFingeringLongPressEnd,
            onFingeringDragStart: _handleFingeringDragStart,
            onFingeringDragUpdate: _handleFingeringDragUpdate,
            onFingeringDragEnd: _handleFingeringDragEnd,
            onFingeringDragCancel: _handleFingeringDragCancel,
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
                fingerings: _fingerings,
                showFingerings: widget.settings.showFingerings,
                isFingeringMode: _fingeringMode,
                isFingeringEraserMode: _fingeringEraserMode,
                fingeringSizeScale: widget.settings.fingeringSize.scale,
                onFingeringTap: _handleFingeringTap,
                onFingeringLongPressStart: _handleFingeringLongPressStart,
                onFingeringLongPressMove: _handleFingeringLongPressMove,
                onFingeringLongPressEnd: _handleFingeringLongPressEnd,
                onFingeringDragStart: _handleFingeringDragStart,
                onFingeringDragUpdate: _handleFingeringDragUpdate,
                onFingeringDragEnd: _handleFingeringDragEnd,
                onFingeringDragCancel: _handleFingeringDragCancel,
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
                      fingerings: _fingerings,
                      showFingerings: widget.settings.showFingerings,
                      isFingeringMode: _fingeringMode,
                      isFingeringEraserMode: _fingeringEraserMode,
                      fingeringSizeScale: widget.settings.fingeringSize.scale,
                      onFingeringTap: _handleFingeringTap,
                      onFingeringLongPressStart: _handleFingeringLongPressStart,
                      onFingeringLongPressMove: _handleFingeringLongPressMove,
                      onFingeringLongPressEnd: _handleFingeringLongPressEnd,
                      onFingeringDragStart: _handleFingeringDragStart,
                      onFingeringDragUpdate: _handleFingeringDragUpdate,
                      onFingeringDragEnd: _handleFingeringDragEnd,
                      onFingeringDragCancel: _handleFingeringDragCancel,
                    )
                  : const SizedBox.expand(),
            ),
          ],
        );
      },
    );
  }

  Widget _buildTopBar(BuildContext context, CmusicDocument doc) {
    return ReaderTopBar(
      fileName: doc.fileName,
      pageCount: doc.pages.length,
      mode: _mode,
      isDirty: _undoManager.isDirty,
      canUndo: _undoManager.canUndo,
      canRedo: _undoManager.canRedo,
      isSaving: _saving,
      canSwitchScore: _siblingPaths.length > 1,
      isFullScreen: _fullScreen,
      isMidiActive: _musicFollowService.isMidiActive,
      connectedMidiDeviceCount: _musicFollowService.connectedMidiDevices.length,
      isScorePlaying: _scorePlaybackService.isPlaying,
      isMetronomeRunning: _metronomeService.isRunning,
      metronomeBpm: _metronomeService.bpm,
      showMiniPiano: widget.settings.showMiniPiano,
      isFingeringMode: _fingeringMode,
      isRecording: _musicFollowService.isRecording,
      hasAudio: _audioSyncService.hasAudio,
      hideBottomOverlayBar: _hideBottomOverlayBar,
      onBack: _confirmAndExit,
      onOpenScoreSwitcher: _openScoreSwitcher,
      onModeSelected: _onModeSelected,
      onUndo: _undo,
      onRedo: _redo,
      onSave: _saveDocument,
      onOpenDisplaySettings: _openDisplaySettings,
      onToggleFullScreen: () => _setFullScreen(!_fullScreen),
      onSelectMoreOption: (option) {
        switch (option) {
          case ReaderMoreOption.midi:
            unawaited(_toggleMidiFollow());
          case ReaderMoreOption.playScore:
            unawaited(_toggleScorePlayback());
          case ReaderMoreOption.metronome:
            _openMetronomeSheet();
          case ReaderMoreOption.piano:
            unawaited(widget.settings.setShowMiniPiano(!widget.settings.showMiniPiano));
          case ReaderMoreOption.fingerings:
            _toggleFingeringMode();
          case ReaderMoreOption.record:
            unawaited(_toggleSightReadRecording());
          case ReaderMoreOption.audio:
            unawaited(_pickAndLoadAudio());
          case ReaderMoreOption.video:
            unawaited(_openVideoExportSheet());
          case ReaderMoreOption.toggleBottomOverlay:
            setState(() {
              _hideBottomOverlayBar = !_hideBottomOverlayBar;
              if (_hideBottomOverlayBar) {
                _hudVisible = false;
              }
            });
        }
      },
    );
  }

  Widget _buildBottomBar(BuildContext context, CmusicDocument doc) {
    final inStripMode = widget.settings.horizontalStaveStrip &&
        _mode == ReaderMode.view &&
        _stripSegments.isNotEmpty;
    final halfPageActive = !inStripMode && _isStaveHalfPageTurnActive(context);
    final pageHalfActive = !inStripMode && _isPageHalfTurnActive(context);
    final focusArea = (inStripMode || pageHalfActive) ? null : _activeFocusArea;
    final halfState = halfPageActive
        ? _verticalViewportKey.currentState?.halfPageTurnState
        : null;
    final pageHalfState = pageHalfActive
        ? _verticalViewportKey.currentState?.pageHalfTurnState
        : null;
    final allowVerticalHalfPage = !inStripMode &&
        widget.settings.continuousScroll &&
        _mode == ReaderMode.view;
    final allowVerticalLandscapeMicFollow =
        allowVerticalHalfPage && _isLandscape(context);

    return ReaderBottomBar(
      totalPages: doc.pages.length,
      currentPage: _currentPage,
      scrubbingPage: _scrubbingPage,
      inStripMode: inStripMode,
      stripSegments: _stripSegments,
      currentStripIndex: _currentStripIndex,
      focusArea: focusArea,
      staveAreas: _staveAreas,
      currentStaveIndex: _currentStaveIndex,
      halfPageActive: halfPageActive,
      halfPageState: halfState,
      pageHalfActive: pageHalfActive,
      pageHalfState: pageHalfState,
      transparentOverlay: _audioSyncService.isPlaying || _musicFollowService.isRecording,
      horizontalStaveStrip: widget.settings.horizontalStaveStrip,
      staveVerticalPadding: widget.settings.staveVerticalPadding,
      showPlayedNoteBoxes: widget.settings.showPlayedNoteBoxes,
      showPlayheadCursor: widget.settings.showPlayheadCursor,
      showCursorDetectedNotes: widget.settings.showCursorDetectedNotes,
      staveFocusMode: widget.settings.staveFocusMode,
      halfPageTurn: widget.settings.halfPageTurn,
      isMicActive: _musicFollowService.isMicActive,
      isRecording: _musicFollowService.isRecording,
      isMusicFollowActive: _musicFollowService.isActive,
      allowVerticalHalfPage: allowVerticalHalfPage,
      allowVerticalLandscapeMicFollow: allowVerticalLandscapeMicFollow,
      activePracticeSection: _activePracticeSection,
      sectionLoopCount: _sectionLoopCount,
      handIsolationMode: widget.settings.handIsolationMode,
      onStepStripSegment: _stepStripSegment,
      onJumpToStripSegment: (idx) => _jumpToStripSegment(idx, animate: false),
      onStepStave: _stepStave,
      onFocusStaveIndex: (idx) => _focusStaveIndex(idx, animate: false),
      onStepPage: _stepPage,
      onStepPageHalf: _stepPageHalf,
      onPageScrubStart: (page) => setState(() => _scrubbingPage = page),
      onPageScrubUpdate: (page) => _goToPage(page, isScrubbing: true),
      onPageScrubEnd: (page) => _goToPage(page, isScrubbing: false),
      onSetHorizontalStaveStrip: widget.settings.setHorizontalStaveStrip,
      onToggleMicFollow: () => unawaited(_toggleMusicFollow()),
      onOpenStavePaddingSheet: _openStavePaddingSheet,
      onSetShowPlayedNoteBoxes: widget.settings.setShowPlayedNoteBoxes,
      onSetShowPlayheadCursor: widget.settings.setShowPlayheadCursor,
      onSetShowCursorDetectedNotes: widget.settings.setShowCursorDetectedNotes,
      onSetStaveFocusMode: widget.settings.setStaveFocusMode,
      onSetHalfPageTurn: (enabled) async {
        if (enabled && _isLandscape(context) && !widget.settings.staveFocusMode) {
          await widget.settings.setStaveFocusMode(true);
        }
        await widget.settings.setHalfPageTurn(enabled);
      },
      onOpenPracticeSectionSheet: _openPracticeSectionSheet,
      onCycleHandIsolation: (mode) => unawaited(widget.settings.setHandIsolationMode(mode)),
    );
  }
}

class _RadialFingeringPickState {
  final int pageIndex;
  final double normX;
  final double normY;
  final Offset anchorLocal;
  final String? existingAnnotationId;
  final String? highlightedChoice;

  const _RadialFingeringPickState({
    required this.pageIndex,
    required this.normX,
    required this.normY,
    required this.anchorLocal,
    this.existingAnnotationId,
    this.highlightedChoice,
  });

  _RadialFingeringPickState copyWith({
    String? highlightedChoice,
    bool clearHighlight = false,
  }) {
    return _RadialFingeringPickState(
      pageIndex: pageIndex,
      normX: normX,
      normY: normY,
      anchorLocal: anchorLocal,
      existingAnnotationId: existingAnnotationId,
      highlightedChoice: clearHighlight ? null : (highlightedChoice ?? this.highlightedChoice),
    );
  }
}
