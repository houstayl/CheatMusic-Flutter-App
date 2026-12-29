import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:material_ui/material_ui.dart';

import '../models/cmusic_models.dart';
import '../models/fingering_annotation.dart';
import '../models/hand_isolation.dart';
import '../models/reader_mode.dart';
import '../rendering/barline_framing.dart';
import '../rendering/fingering_painter.dart';
import '../rendering/stave_focus_framing.dart';
import '../rendering/stave_strip_framing.dart';

/// Lightweight camera + live Add-Mode drag overlay notifier driving
part 'continuous_sheet_canvas_painter.dart';
part 'continuous_sheet_viewport_gestures.dart';

/// [_ContinuousSheetCanvasPainter] directly with ZERO setState during scroll/zoom/draw.
class _ViewportCamera extends ChangeNotifier {
  double zoom = 1.0;
  double scrollY = 0.0;
  double panX = 0.0;

  // Half-page turning split state (left half and right half show different vertical scroll offsets).
  double? leftScrollY;
  double? rightScrollY;
  int? leftHalfSegmentIndex;
  int? rightHalfSegmentIndex;

  // Top/bottom page half-page turning state (top half and bottom half show full-page halves).
  int? topHalfPageIndex;
  int? bottomHalfPageIndex;
  int? prevTopHalfPageIndex;
  int? prevBottomHalfPageIndex;
  double pageHalfTransitionT = 1.0;

  bool get isHalfPageSplit =>
      leftScrollY != null &&
      rightScrollY != null &&
      ((leftScrollY! - rightScrollY!).abs() > 0.5 ||
          (leftHalfSegmentIndex != null &&
              rightHalfSegmentIndex != null &&
              leftHalfSegmentIndex != rightHalfSegmentIndex));

  bool get isPageHalfMode => topHalfPageIndex != null && bottomHalfPageIndex != null;

  bool get isPageHalfSplit => isPageHalfMode && topHalfPageIndex != bottomHalfPageIndex;

  // Live Add-Mode drag-box state (in native page image coordinates).
  int? drawPageIndex;
  Offset? drawStartImg;
  Offset? drawEndImg;
  Offset? drawFingerScreen;

  // Live cursor drag state.
  bool isDraggingCursor = false;

  // Live fingering drag state (viewport-local finger anchor for upward lift tether).
  String? draggingFingeringId;
  Offset? draggingFingeringFingerLocal;

  void setDraggingCursor(bool dragging) {
    if (isDraggingCursor == dragging) return;
    isDraggingCursor = dragging;
    notifyListeners();
  }

  void setDraggingFingering(String? id, Offset? fingerLocal) {
    if (draggingFingeringId == id && draggingFingeringFingerLocal == fingerLocal) return;
    draggingFingeringId = id;
    draggingFingeringFingerLocal = fingerLocal;
    notifyListeners();
  }

  void update({required double zoom, required double scrollY, required double panX}) {
    final hadSplit = leftScrollY != null || rightScrollY != null || isPageHalfMode;
    if (!hadSplit && this.zoom == zoom && this.scrollY == scrollY && this.panX == panX) return;
    this.zoom = zoom;
    this.scrollY = scrollY;
    this.panX = panX;
    leftScrollY = null;
    rightScrollY = null;
    leftHalfSegmentIndex = null;
    rightHalfSegmentIndex = null;
    topHalfPageIndex = null;
    bottomHalfPageIndex = null;
    prevTopHalfPageIndex = null;
    prevBottomHalfPageIndex = null;
    pageHalfTransitionT = 1.0;
    notifyListeners();
  }

  void updateHalfPage({
    required double leftY,
    required double rightY,
    required int leftSegment,
    required int rightSegment,
  }) {
    zoom = 1.0;
    panX = 0.0;
    scrollY = rightY;
    leftScrollY = leftY;
    rightScrollY = rightY;
    leftHalfSegmentIndex = leftSegment;
    rightHalfSegmentIndex = rightSegment;
    topHalfPageIndex = null;
    bottomHalfPageIndex = null;
    prevTopHalfPageIndex = null;
    prevBottomHalfPageIndex = null;
    pageHalfTransitionT = 1.0;
    notifyListeners();
  }

  void updatePageHalf({
    required int topPage,
    required int bottomPage,
    int? prevTopPage,
    int? prevBottomPage,
    double transitionT = 1.0,
    double? syncScrollY,
  }) {
    zoom = 1.0;
    panX = 0.0;
    if (syncScrollY != null) {
      scrollY = syncScrollY;
    }
    leftScrollY = null;
    rightScrollY = null;
    leftHalfSegmentIndex = null;
    rightHalfSegmentIndex = null;
    topHalfPageIndex = topPage;
    bottomHalfPageIndex = bottomPage;
    prevTopHalfPageIndex = prevTopPage;
    prevBottomHalfPageIndex = prevBottomPage;
    pageHalfTransitionT = transitionT.clamp(0.0, 1.0);
    notifyListeners();
  }

  void clearHalfPage({double? syncScrollY}) {
    if (leftScrollY == null && rightScrollY == null && !isPageHalfMode) return;
    if (syncScrollY != null) {
      scrollY = syncScrollY;
    }
    leftScrollY = null;
    rightScrollY = null;
    leftHalfSegmentIndex = null;
    rightHalfSegmentIndex = null;
    topHalfPageIndex = null;
    bottomHalfPageIndex = null;
    prevTopHalfPageIndex = null;
    prevBottomHalfPageIndex = null;
    pageHalfTransitionT = 1.0;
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

/// Unified 120 FPS vertical scroll + pinch-to-zoom + Edit/Add + Stave Focus + Mic Follow viewport.
class ContinuousSheetViewport extends StatefulWidget {
  final CmusicDocument document;
  final ReaderMode mode;
  final bool autoCenter;
  final bool staveFocusMode;
  final bool halfPageTurnActive;
  final bool pageHalfTurnActive;
  final StaveFocusArea? activeFocusArea;
  final int? selectedPageIndex;
  final CmusicFeature? selectedFeature;
  final List<StaveStripSegment> segments;
  final List<ScoreBeatEvent> timeline;
  final int? activeEventIndex;
  final bool showPlayedNoteBoxes;
  final bool showPlayheadCursor;
  final bool showCursorDetectedNotes;
  final String detectedNotesLabel;
  final Set<int> matchedEventIndices;
  final Set<int> skippedEventIndices;
  final int? initialPageIndex;
  final double? initialNativeY;
  final double initialViewportFracY;
  final ValueListenable<int> imageVersion;
  final ui.Image? Function(int pageIndex) imageForPage;
  final void Function(int pageIndex) requestPage;
  final VoidCallback onCenterTap;
  final ValueChanged<int> onStaveEdgeStep;
  final ValueChanged<int>? onPageHalfStep;
  final VoidCallback onScrollSettled;
  final void Function(int pageIndex, Offset imgPos, double hitPadImg, double screenFracX) onEditTap;
  final void Function(int pageIndex, Rect imgRect, double screenFracX) onAddBoxDrawn;
  final ValueChanged<bool> onInteractionChanged;
  final ValueChanged<int> onPageChanged;
  final ValueChanged<int>? onManualScrollToEvent;
  final ValueChanged<int>? onCursorDragStart;
  final ValueChanged<int>? onCursorDragUpdate;
  final ValueChanged<int>? onCursorDragEnd;
  final HandIsolationMode handIsolationMode;
  final List<FingeringAnnotation> fingerings;
  final bool showFingerings;
  final bool isFingeringMode;
  final bool isFingeringEraserMode;
  final double fingeringSizeScale;
  final void Function(int pageIndex, double normX, double normY, double pagePxW, double pagePxH)?
      onFingeringTap;
  final void Function(
    int pageIndex,
    double normX,
    double normY,
    double pagePxW,
    double pagePxH,
    Offset globalPos,
  )? onFingeringLongPressStart;
  final ValueChanged<Offset>? onFingeringLongPressMove;
  final ValueChanged<Offset>? onFingeringLongPressEnd;
  final ValueChanged<String>? onFingeringDragStart;
  final void Function(String id, int pageIndex, double normX, double normY)? onFingeringDragUpdate;
  final ValueChanged<String>? onFingeringDragEnd;
  final ValueChanged<String>? onFingeringDragCancel;

  const ContinuousSheetViewport({
    super.key,
    required this.document,
    required this.mode,
    required this.autoCenter,
    required this.staveFocusMode,
    this.halfPageTurnActive = false,
    this.pageHalfTurnActive = false,
    required this.activeFocusArea,
    required this.selectedPageIndex,
    required this.selectedFeature,
    this.segments = const [],
    this.timeline = const [],
    this.activeEventIndex,
    this.showPlayedNoteBoxes = false,
    this.showPlayheadCursor = true,
    this.showCursorDetectedNotes = false,
    this.detectedNotesLabel = '',
    this.matchedEventIndices = const {},
    this.skippedEventIndices = const {},
    this.initialPageIndex,
    this.initialNativeY,
    this.initialViewportFracY = 0.40,
    required this.imageVersion,
    required this.imageForPage,
    required this.requestPage,
    required this.onCenterTap,
    required this.onStaveEdgeStep,
    this.onPageHalfStep,
    required this.onScrollSettled,
    required this.onEditTap,
    required this.onAddBoxDrawn,
    required this.onInteractionChanged,
    required this.onPageChanged,
    this.onManualScrollToEvent,
    this.onCursorDragStart,
    this.onCursorDragUpdate,
    this.onCursorDragEnd,
    this.handIsolationMode = HandIsolationMode.both,
    this.fingerings = const [],
    this.showFingerings = true,
    this.isFingeringMode = false,
    this.isFingeringEraserMode = false,
    this.fingeringSizeScale = 1.0,
    this.onFingeringTap,
    this.onFingeringLongPressStart,
    this.onFingeringLongPressMove,
    this.onFingeringLongPressEnd,
    this.onFingeringDragStart,
    this.onFingeringDragUpdate,
    this.onFingeringDragEnd,
    this.onFingeringDragCancel,
  });

  @override
  State<ContinuousSheetViewport> createState() => ContinuousSheetViewportState();
}

class ContinuousSheetViewportState extends State<ContinuousSheetViewport>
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
  bool _isDraggingCursor = false;
  int? _lastDraggedEventIndex;
  String? _draggingFingeringId;
  Offset? _lastPointerDownLocalPos;
  bool _pendingHalfPageFlick = false;
  Offset? _halfPageDragStartFocal;
  Offset? _halfPageDragLastFocal;
  bool _interactionActive = false;
  bool _pendingScrollSnap = false;
  Offset? _doubleTapPos;
  HalfPageTurnState? _halfPageState;
  PageHalfTurnState? _pageHalfState;
  DateTime _lastWheelHalfStepAt = DateTime.fromMillisecondsSinceEpoch(0);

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
  late final AnimationController _zoomAnimController;
  late final AnimationController _halfTurnAnimController;
  VoidCallback? _activeZoomTick;
  VoidCallback? _activeHalfTurnTick;
  VoidCallback? _activeHalfTurnComplete;

  Map<int, List<StaveStripSegment>> _segmentsByPage = const {};
  Map<int, List<ScoreBeatEvent>> _timelineByPage = const {};
  Map<int, List<FingeringAnnotation>> _fingeringsByPage = const {};

  void _rebuildPageBuckets() {
    final segMap = <int, List<StaveStripSegment>>{};
    for (final s in widget.segments) {
      segMap.putIfAbsent(s.pageIndex, () => []).add(s);
    }
    _segmentsByPage = segMap;

    final evMap = <int, List<ScoreBeatEvent>>{};
    for (final e in widget.timeline) {
      evMap.putIfAbsent(e.pageIndex, () => []).add(e);
    }
    _timelineByPage = evMap;

    final finMap = <int, List<FingeringAnnotation>>{};
    for (final f in widget.fingerings) {
      finMap.putIfAbsent(f.pageIndex, () => []).add(f);
    }
    _fingeringsByPage = finMap;
  }

  void _runZoomAnimation({
    required Duration duration,
    required void Function(double t) onTick,
  }) {
    _zoomAnimController.stop();
    if (_activeZoomTick != null) {
      _zoomAnimController.removeListener(_activeZoomTick!);
    }
    _zoomAnimController.duration = duration;
    _activeZoomTick = () {
      onTick(Curves.easeOutCubic.transform(_zoomAnimController.value));
    };
    _zoomAnimController.addListener(_activeZoomTick!);
    _zoomAnimController.forward(from: 0.0);
  }

  void _runHalfTurnAnimation({
    required Duration duration,
    required void Function(double t) onTick,
    VoidCallback? onComplete,
  }) {
    _halfTurnAnimController.stop();
    if (_activeHalfTurnTick != null) {
      _halfTurnAnimController.removeListener(_activeHalfTurnTick!);
    }
    _activeHalfTurnComplete = onComplete;
    _halfTurnAnimController.duration = duration;
    _activeHalfTurnTick = () {
      onTick(Curves.easeOutCubic.transform(_halfTurnAnimController.value));
    };
    _halfTurnAnimController.addListener(_activeHalfTurnTick!);
    _halfTurnAnimController.forward(from: 0.0);
  }

  /// Current left/right stave half-page split state (null when inactive or unsplit).
  HalfPageTurnState? get halfPageTurnState => _halfPageState;

  /// Current top/bottom page half-page turn state (null when inactive).
  PageHalfTurnState? get pageHalfTurnState => _pageHalfState;

  /// Fit a single page cleanly into [viewport], respecting Auto-Fit [normCropRect].
  static Rect computePageFitRect({
    required Size viewport,
    required Rect normCropRect,
    required double nativeWidth,
    required double nativeHeight,
  }) {
    final cropW = math.max(1.0, normCropRect.width * nativeWidth);
    final cropH = math.max(1.0, normCropRect.height * nativeHeight);
    final scale = math.min(viewport.width / cropW, viewport.height / cropH);
    final dstW = cropW * scale;
    final dstH = cropH * scale;
    return Rect.fromLTWH(
      (viewport.width - dstW) / 2.0,
      (viewport.height - dstH) / 2.0,
      dstW,
      dstH,
    );
  }

  /// Choose the horizontal split fraction for [pageIndex] (snapping to the inter-stave gap
  /// closest to 50% so a grand staff is not sliced across treble/bass).
  static double splitFractionForPage({
    required int pageIndex,
    required List<StaveStripSegment> segments,
    required double pageHeight,
  }) {
    final bounds = <(double, double)>[];
    for (final seg in segments) {
      if (seg.pageIndex == pageIndex) {
        bounds.add((seg.coreTopY, seg.coreBottomY));
      }
    }
    return PageHalfTurnState.splitFractionForStaves(
      staveVerticalBounds: bounds,
      pageHeight: pageHeight,
    );
  }

  void _setInteractionActive(bool active) {
    if (_interactionActive == active) return;
    _interactionActive = active;
    widget.onInteractionChanged(active);
  }

  @override
  void initState() {
    super.initState();
    _initDocumentBounds();
    _rebuildPageBuckets();
    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    );
    _halfTurnAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          final cb = _activeHalfTurnComplete;
          _activeHalfTurnComplete = null;
          cb?.call();
        }
      });
    _flingController = AnimationController.unbounded(vsync: this)
      ..addListener(_onFlingTick)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed || status == AnimationStatus.dismissed) {
          _setInteractionActive(false);
          if (_pendingScrollSnap) {
            _pendingScrollSnap = false;
            widget.onScrollSettled();
          }
          _syncManualEventReport();
        }
      });
  }

  @override
  void didUpdateWidget(covariant ContinuousSheetViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.document != widget.document) {
      _stopAnimations();
      clearHalfPageSplit();
      _isDrawingBox = false;
      _camera.clearDraw();
      _baseTops = [];
      _baseHeights = [];
      _normCropRects = [];
      _baseTotalHeight = 0.0;
      _reportedPage = 0;
      _camera.update(zoom: 1.0, scrollY: 0.0, panX: 0.0);
      _initDocumentBounds();
      _layoutViewport = Size.zero;
    }
    if (!identical(oldWidget.segments, widget.segments) ||
        !identical(oldWidget.timeline, widget.timeline) ||
        !identical(oldWidget.fingerings, widget.fingerings)) {
      _rebuildPageBuckets();
    }
    if (oldWidget.autoCenter != widget.autoCenter) {
      _layoutAutoCenter = null;
    }
    if (oldWidget.mode != widget.mode && _isDrawingBox) {
      _isDrawingBox = false;
      _camera.clearDraw();
    }
    if (oldWidget.halfPageTurnActive && !widget.halfPageTurnActive) {
      _halfTurnAnimController.stop();
      _halfPageState = null;
      if (!widget.pageHalfTurnActive) {
        _camera.clearHalfPage();
      }
    }
    if (oldWidget.pageHalfTurnActive && !widget.pageHalfTurnActive) {
      final syncY = (_baseTops.isNotEmpty && _reportedPage < _baseTops.length)
          ? _baseTops[_reportedPage].clamp(0.0, _maxScrollY(1.0))
          : null;
      _halfTurnAnimController.stop();
      _pageHalfState = null;
      if (!widget.halfPageTurnActive) {
        _camera.clearHalfPage(syncScrollY: syncY);
      }
    } else if (!oldWidget.pageHalfTurnActive && widget.pageHalfTurnActive) {
      if (_baseTops.isNotEmpty && !_layoutViewport.isEmpty) {
        final safePage = _reportedPage.clamp(0, _baseTops.length - 1);
        _animatePageHalfTo(
          PageHalfTurnState.single(safePage),
          animate: false,
          reportedPageOverride: safePage,
        );
      }
    }
  }

  @override
  void dispose() {
    if (_interactionActive) {
      _interactionActive = false;
      widget.onInteractionChanged(false);
    }
    _flingController.dispose();
    _zoomAnimController.dispose();
    _halfTurnAnimController.dispose();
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
    if (_flingController.isAnimating) {
      _flingController.stop();
      _setInteractionActive(false);
    }
    if (_zoomAnimController.isAnimating) _zoomAnimController.stop();
    if (_halfTurnAnimController.isAnimating) {
      _activeHalfTurnComplete = null;
      _halfTurnAnimController.stop();
    }
  }

  void _syncManualEventReport() {
    if (widget.activeEventIndex == null ||
        widget.onManualScrollToEvent == null ||
        widget.timeline.isEmpty) {
      return;
    }
    widget.onManualScrollToEvent!(findClosestEventAtViewport());
  }

  void _onFlingTick() {
    final z = _camera.zoom;
    final maxY = _maxScrollY(z);
    final rawY = _flingController.value;
    final nextY = rawY.clamp(0.0, maxY);
    _camera.update(zoom: z, scrollY: nextY, panX: _camera.panX);
    _updateVisiblePageReport();
    final vel = _flingController.velocity;
    if (_flingController.isAnimating &&
        ((rawY <= 0 && vel <= 0) || (rawY >= maxY && vel >= 0))) {
      _flingController.stop();
      _setInteractionActive(false);
      if (_pendingScrollSnap) {
        _pendingScrollSnap = false;
        widget.onScrollSettled();
      }
      _syncManualEventReport();
    }
  }

  void _ensureLayout(Size viewport) {
    if (_layoutViewport == viewport && _layoutAutoCenter == widget.autoCenter) {
      return;
    }

    final isFirstLayout = _baseTops.isEmpty;
    // Preserve exact document anchor (page + vertical fraction) across resizes/rotations,
    // or apply initial anchor immediately on first layout when switching from horizontal scroll.
    int? anchorPage;
    double anchorFracY = 0.0;
    double anchorViewportFracY = 0.5;
    if (!isFirstLayout && _layoutViewport.height > 0) {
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
    } else if (isFirstLayout && widget.initialPageIndex != null && _nativeHeights.isNotEmpty) {
      final p = widget.initialPageIndex!.clamp(0, _nativeHeights.length - 1);
      anchorPage = p;
      if (widget.initialNativeY != null) {
        anchorFracY = (widget.initialNativeY! / math.max(1.0, _nativeHeights[p])).clamp(0.0, 1.0);
        anchorViewportFracY = widget.initialViewportFracY.clamp(0.0, 1.0);
      } else {
        anchorFracY = 0.0;
        anchorViewportFracY = 0.0;
      }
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

    if (widget.pageHalfTurnActive && n > 0) {
      final initialPage = (anchorPage ?? _reportedPage).clamp(0, n - 1);
      final activeState = _pageHalfState != null
          ? PageHalfTurnState(
              topPageIndex: _pageHalfState!.topPageIndex.clamp(0, n - 1),
              bottomPageIndex: _pageHalfState!.bottomPageIndex.clamp(0, n - 1),
            )
          : PageHalfTurnState.single(initialPage);
      _pageHalfState = activeState;
      _reportedPage = activeState.topPageIndex;
      _camera.updatePageHalf(
        topPage: activeState.topPageIndex,
        bottomPage: activeState.bottomPageIndex,
        syncScrollY: _baseTops[activeState.bottomPageIndex].clamp(0.0, _maxScrollY(1.0)),
      );
      return;
    }

    final z = _camera.zoom;
    double nextScrollY = _camera.scrollY;
    if (anchorPage != null && anchorPage < _baseTops.length) {
      final newCenterDocY = _baseTops[anchorPage] + anchorFracY * _baseHeights[anchorPage];
      nextScrollY = newCenterDocY * z - viewport.height * anchorViewportFracY;
      _reportedPage = anchorPage;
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

  /// Return the `(pageIndex, nativeY)` currently sitting at [viewportFracY] down the screen.
  (int, double)? getCurrentVerticalAnchor({double viewportFracY = 0.40}) {
    if (_baseTops.isEmpty || _layoutViewport.isEmpty) return null;
    if (_camera.isPageHalfMode && _pageHalfState != null) {
      final pIdx = _pageHalfState!.bottomPageIndex.clamp(0, _baseTops.length - 1);
      return (pIdx, 0.0);
    }
    if (_camera.scrollY <= 2.0) {
      return (0, 0.0);
    }
    final probeDocY =
        (_camera.scrollY + _layoutViewport.height * viewportFracY.clamp(0.0, 1.0)) / _camera.zoom;
    int pageIdx = 0;
    for (var i = 0; i < _baseTops.length; i++) {
      if (_baseTops[i] <= probeDocY) {
        pageIdx = i;
      } else {
        break;
      }
    }
    final fracY = ((probeDocY - _baseTops[pageIdx]) / math.max(1.0, _baseHeights[pageIdx]))
        .clamp(0.0, 1.0);
    return (pageIdx, fracY * _nativeHeights[pageIdx]);
  }

  /// Scroll vertically (preserving current zoom & pan) so `(pageIndex, nativeY)` lands at
  /// [viewportFracY] down the viewport.
  void scrollToNativePoint(
    int pageIndex,
    double nativeY, {
    double viewportFracY = 0.40,
    bool animate = true,
  }) {
    if (_baseTops.isEmpty || _layoutViewport.isEmpty) return;
    final pIdx = pageIndex.clamp(0, _baseTops.length - 1);
    _pendingScrollSnap = false;
    _stopAnimations();

    final z = _camera.zoom;
    final fracY = (nativeY / math.max(1.0, _nativeHeights[pIdx])).clamp(0.0, 1.0);
    final docY = _baseTops[pIdx] + fracY * _baseHeights[pIdx];
    final targetScrollY =
        (docY * z - _layoutViewport.height * viewportFracY.clamp(0.0, 1.0))
            .clamp(0.0, _maxScrollY(z));

    _reportedPage = pIdx;
    if (!animate || (targetScrollY - _camera.scrollY).abs() < 2.0) {
      _camera.update(zoom: z, scrollY: targetScrollY, panX: _camera.panX);
      return;
    }

    final startScrollY = _camera.scrollY;
    final startPanX = _camera.panX;
    _runZoomAnimation(
      duration: const Duration(milliseconds: 240),
      onTick: (t) {
        _camera.update(
          zoom: z,
          scrollY: ui.lerpDouble(startScrollY, targetScrollY, t)!,
          panX: startPanX,
        );
      },
    );
  }

  /// Smoothly keep [event]'s stave comfortably framed vertically during landscape Mic Follow.
  ///
  /// While the musician plays left-to-right across a stave already in the reading band,
  /// the page stays rock-steady; as soon as they advance to a new stave outside the band,
  /// it scrolls smoothly to position that stave with generous lookahead below.
  void scrollToEvent(
    ScoreBeatEvent event,
    List<StaveStripSegment> segments, {
    bool animate = true,
    bool forceCenter = false,
  }) {
    if (_baseTops.isEmpty || _layoutViewport.isEmpty) return;
    final pIdx = event.pageIndex.clamp(0, _baseTops.length - 1);
    double nativeY;
    if (event.segmentIndex >= 0 && event.segmentIndex < segments.length) {
      final seg = segments[event.segmentIndex];
      nativeY = (seg.coreTopY + seg.coreBottomY) * 0.5;
    } else if (event.notes.isNotEmpty) {
      nativeY = event.notes.map((n) => n.center.y).reduce((a, b) => a + b) / event.notes.length;
    } else {
      nativeY = _nativeHeights[pIdx] * 0.5;
    }

    if (!forceCenter && animate) {
      final z = _camera.zoom;
      final fracY = (nativeY / math.max(1.0, _nativeHeights[pIdx])).clamp(0.0, 1.0);
      final screenY = (_baseTops[pIdx] + fracY * _baseHeights[pIdx]) * z - _camera.scrollY;
      final minBand = _layoutViewport.height * 0.22;
      final maxBand = _layoutViewport.height * 0.58;
      if (screenY >= minBand && screenY <= maxBand) {
        return;
      }
    }

    scrollToNativePoint(pIdx, nativeY, viewportFracY: 0.38, animate: animate);
  }

  double? _scrollYForSegment(int segmentIndex) {
    final segments = widget.segments;
    if (segments.isEmpty || _baseTops.isEmpty || _layoutViewport.isEmpty) return null;
    final idx = segmentIndex.clamp(0, segments.length - 1);
    final seg = segments[idx];
    final pIdx = seg.pageIndex.clamp(0, _baseTops.length - 1);
    final centerY = (seg.coreTopY + seg.coreBottomY) * 0.5;
    final fracY = (centerY / math.max(1.0, _nativeHeights[pIdx])).clamp(0.0, 1.0);
    final docCenterY = _baseTops[pIdx] + fracY * _baseHeights[pIdx];
    return (docCenterY - _layoutViewport.height / 2.0).clamp(0.0, _maxScrollY(1.0));
  }

  /// Exit any active half-page split cleanly, returning to unified full-width vertical scrolling.
  void clearHalfPageSplit({double? syncScrollY}) {
    _activeHalfTurnComplete = null;
    _halfTurnAnimController.stop();
    _halfPageState = null;
    _pageHalfState = null;
    _camera.clearHalfPage(syncScrollY: syncScrollY);
  }

  int _closestSegmentAtViewportCenter({int fallback = 0}) {
    final segments = widget.segments;
    if (segments.isEmpty) return 0;
    final anchor = getCurrentVerticalAnchor(viewportFracY: 0.5);
    if (anchor == null) return fallback.clamp(0, segments.length - 1);
    final (pageIdx, nativeY) = anchor;
    int bestSeg = -1;
    double bestDist = double.infinity;
    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.pageIndex != pageIdx) continue;
      final centerY = (seg.coreTopY + seg.coreBottomY) * 0.5;
      final d = (centerY - nativeY).abs();
      if (d < bestDist) {
        bestDist = d;
        bestSeg = i;
      }
    }
    if (bestSeg >= 0) return bestSeg;
    final firstAtOrAfter = segments.indexWhere((s) => s.pageIndex >= pageIdx);
    return firstAtOrAfter >= 0 ? firstAtOrAfter : segments.length - 1;
  }

  void _animateHalfPageTo(
    HalfPageTurnState nextState, {
    required bool animate,
    int? reportedPageOverride,
  }) {
    final segments = widget.segments;
    if (segments.isEmpty || _baseTops.isEmpty || _layoutViewport.isEmpty) return;

    final targetLeftY = _scrollYForSegment(nextState.leftStaveIndex);
    final targetRightY = _scrollYForSegment(nextState.rightStaveIndex);
    if (targetLeftY == null || targetRightY == null) return;

    final prevLeftY = _camera.leftScrollY ?? _camera.scrollY;
    final prevRightY = _camera.rightScrollY ?? _camera.scrollY;
    final stateChanged = nextState != _halfPageState;
    _halfPageState = nextState;

    // Ensure pages shown in both halves are requested/decoded ahead of time.
    final leftPage = segments[nextState.leftStaveIndex].pageIndex;
    final rightPage = segments[nextState.rightStaveIndex].pageIndex;
    widget.requestPage(leftPage);
    if (rightPage != leftPage) widget.requestPage(rightPage);
    _reportedPage = (reportedPageOverride ?? leftPage).clamp(0, _baseTops.length - 1);

    final deltaLeft = (targetLeftY - prevLeftY).abs();
    final deltaRight = (targetRightY - prevRightY).abs();
    if (!stateChanged && deltaLeft < 1.5 && deltaRight < 1.5 && _camera.zoom == 1.0) {
      return;
    }

    _pendingScrollSnap = false;
    _stopAnimations();

    if (!animate || (deltaLeft < 1.5 && deltaRight < 1.5 && (_camera.zoom - 1.0).abs() < 0.01)) {
      if (nextState.isSplit) {
        _camera.updateHalfPage(
          leftY: targetLeftY,
          rightY: targetRightY,
          leftSegment: nextState.leftStaveIndex,
          rightSegment: nextState.rightStaveIndex,
        );
      } else {
        _camera.update(zoom: 1.0, scrollY: targetRightY, panX: 0.0);
      }
      return;
    }

    _runHalfTurnAnimation(
      duration: const Duration(milliseconds: 220),
      onTick: (t) {
        final curL = ui.lerpDouble(prevLeftY, targetLeftY, t)!;
        final curR = ui.lerpDouble(prevRightY, targetRightY, t)!;
        _camera.updateHalfPage(
          leftY: curL,
          rightY: curR,
          leftSegment: nextState.leftStaveIndex,
          rightSegment: nextState.rightStaveIndex,
        );
      },
      onComplete: !nextState.isSplit
          ? () => _camera.clearHalfPage(syncScrollY: targetRightY)
          : null,
    );
  }

  /// Manually step the half-page split forward (`delta > 0`) or backward (`delta < 0`)
  /// via edge taps, flicks, bottom buttons, or Bluetooth page-turner pedals.
  HalfPageTurnState? stepHalfPage(
    int delta, {
    bool animate = true,
    int? fallbackStaveIndex,
  }) {
    final segments = widget.segments;
    if (segments.isEmpty || _baseTops.isEmpty || _layoutViewport.isEmpty) return null;

    final baseState = _halfPageState ??
        HalfPageTurnState.single(
          _closestSegmentAtViewportCenter(fallback: fallbackStaveIndex ?? 0),
        );
    final nextState = baseState.step(delta, totalStaves: segments.length);
    final primarySeg = delta >= 0 ? nextState.leftStaveIndex : nextState.rightStaveIndex;
    _animateHalfPageTo(
      nextState,
      animate: animate,
      reportedPageOverride: segments[primarySeg].pageIndex,
    );
    return nextState;
  }

  /// Apply Stave-Snap landscape half-page turning for [event].
  ///
  /// - Near the end of stave `S`, turns the **left half** to stave `S + 1`.
  /// - Approaching the middle of stave `S + 1`, turns the **right half** to stave `S + 1`.
  void applyHalfPageForEvent(
    ScoreBeatEvent event, {
    bool animate = true,
    bool resetToSingle = false,
  }) {
    final segments = widget.segments;
    if (segments.isEmpty || _baseTops.isEmpty || _layoutViewport.isEmpty) return;

    final segIdx = event.segmentIndex.clamp(0, segments.length - 1);
    int remainingOnStave = 0;
    final timeline = widget.timeline;
    for (var i = event.index + 1; i < timeline.length; i++) {
      if (timeline[i].segmentIndex == segIdx) {
        remainingOnStave++;
        if (remainingOnStave >= 2) break;
      } else if (timeline[i].segmentIndex > segIdx) {
        break;
      }
    }

    final HalfPageTurnState nextState;
    if (resetToSingle || _halfPageState == null) {
      nextState = HalfPageTurnState.single(segIdx);
    } else {
      nextState = _halfPageState!.advance(
        eventStaveIndex: segIdx,
        fracX: event.segmentFracX,
        totalStaves: segments.length,
        remainingEventsOnStave: remainingOnStave,
      );
    }

    _animateHalfPageTo(
      nextState,
      animate: animate,
      reportedPageOverride: event.pageIndex,
    );
  }

  void _animatePageHalfTo(
    PageHalfTurnState nextState, {
    required bool animate,
    int? reportedPageOverride,
  }) {
    final total = _baseTops.length;
    if (total == 0 || _layoutViewport.isEmpty) return;

    final clamped = PageHalfTurnState(
      topPageIndex: nextState.topPageIndex.clamp(0, total - 1),
      bottomPageIndex: nextState.bottomPageIndex.clamp(0, total - 1),
    );
    final prevTop = _camera.topHalfPageIndex ?? _pageHalfState?.topPageIndex ?? clamped.topPageIndex;
    final prevBottom =
        _camera.bottomHalfPageIndex ?? _pageHalfState?.bottomPageIndex ?? clamped.bottomPageIndex;
    final stateChanged = clamped != _pageHalfState || !_camera.isPageHalfMode;
    _pageHalfState = clamped;

    widget.requestPage(clamped.topPageIndex);
    if (clamped.bottomPageIndex != clamped.topPageIndex) {
      widget.requestPage(clamped.bottomPageIndex);
    }
    if (clamped.topPageIndex + 1 < total) {
      widget.requestPage(clamped.topPageIndex + 1);
    }

    final reported = (reportedPageOverride ?? clamped.topPageIndex).clamp(0, total - 1);
    _reportedPage = reported;
    final syncY = _baseTops[clamped.bottomPageIndex].clamp(0.0, _maxScrollY(1.0));

    if (!stateChanged) return;

    _pendingScrollSnap = false;
    _stopAnimations();

    final needsAnim = animate && (prevTop != clamped.topPageIndex || prevBottom != clamped.bottomPageIndex);
    if (!needsAnim) {
      _camera.updatePageHalf(
        topPage: clamped.topPageIndex,
        bottomPage: clamped.bottomPageIndex,
        transitionT: 1.0,
        syncScrollY: syncY,
      );
      return;
    }

    _runHalfTurnAnimation(
      duration: const Duration(milliseconds: 160),
      onTick: (t) {
        _camera.updatePageHalf(
          topPage: clamped.topPageIndex,
          bottomPage: clamped.bottomPageIndex,
          prevTopPage: prevTop,
          prevBottomPage: prevBottom,
          transitionT: t,
          syncScrollY: syncY,
        );
      },
      onComplete: () {
        _camera.updatePageHalf(
          topPage: clamped.topPageIndex,
          bottomPage: clamped.bottomPageIndex,
          transitionT: 1.0,
          syncScrollY: syncY,
        );
      },
    );
  }

  /// Manually step the top/bottom page half-page split forward (`delta > 0`) or backward (`delta < 0`).
  PageHalfTurnState? stepPageHalf(
    int delta, {
    bool animate = true,
    int? fallbackPageIndex,
  }) {
    final total = _baseTops.length;
    if (total == 0 || _layoutViewport.isEmpty) return null;

    final baseState = _pageHalfState ??
        PageHalfTurnState.single((fallbackPageIndex ?? _reportedPage).clamp(0, total - 1));
    final nextState = baseState.step(delta, totalPages: total);
    final primaryPage = delta >= 0 ? nextState.topPageIndex : nextState.bottomPageIndex;
    _animatePageHalfTo(
      nextState,
      animate: animate,
      reportedPageOverride: primaryPage,
    );
    return nextState;
  }

  /// Apply top/bottom page half-page turning for Mic Follow [event].
  void applyPageHalfForEvent(
    ScoreBeatEvent event, {
    bool animate = true,
    bool resetToSingle = false,
  }) {
    final total = _baseTops.length;
    if (total == 0 || _layoutViewport.isEmpty) return;

    final pIdx = event.pageIndex.clamp(0, total - 1);
    double nativeY;
    if (event.segmentIndex >= 0 && event.segmentIndex < widget.segments.length) {
      final seg = widget.segments[event.segmentIndex];
      nativeY = (seg.coreTopY + seg.coreBottomY) * 0.5;
    } else if (event.notes.isNotEmpty) {
      nativeY = event.notes.map((n) => n.center.y).reduce((a, b) => a + b) / event.notes.length;
    } else {
      nativeY = _nativeHeights[pIdx] * 0.5;
    }
    final fracY = (nativeY / math.max(1.0, _nativeHeights[pIdx])).clamp(0.0, 1.0);

    final splitFrac = ContinuousSheetViewportState.splitFractionForPage(
      pageIndex: pIdx,
      segments: widget.segments,
      pageHeight: _nativeHeights[pIdx],
    );

    final PageHalfTurnState nextState;
    if (resetToSingle || _pageHalfState == null) {
      nextState = PageHalfTurnState.single(pIdx);
    } else {
      nextState = _pageHalfState!.advance(
        eventPageIndex: pIdx,
        fracY: fracY,
        totalPages: total,
        splitFraction: splitFrac,
      );
    }

    _animatePageHalfTo(
      nextState,
      animate: animate,
      reportedPageOverride: pIdx,
    );
  }

  /// Find the first [ScoreBeatEvent] belonging to the stave currently closest to the reading band.
  int findClosestEventAtViewport() {
    final timeline = widget.timeline;
    final segments = widget.segments;
    if (timeline.isEmpty || _baseTops.isEmpty || _layoutViewport.isEmpty) return 0;
    final anchor = getCurrentVerticalAnchor(viewportFracY: 0.38);
    if (anchor == null) return 0;
    final (pageIdx, nativeY) = anchor;

    if (segments.isNotEmpty) {
      int bestSeg = -1;
      double bestDist = double.infinity;
      for (var i = 0; i < segments.length; i++) {
        final seg = segments[i];
        if (seg.pageIndex != pageIdx) continue;
        final centerY = (seg.coreTopY + seg.coreBottomY) * 0.5;
        final d = (centerY - nativeY).abs();
        if (d < bestDist) {
          bestDist = d;
          bestSeg = i;
        }
      }
      if (bestSeg >= 0) {
        final firstInSeg = timeline.indexWhere((e) => e.segmentIndex == bestSeg);
        if (firstInSeg >= 0) return firstInSeg;
        final firstAfter = timeline.indexWhere((e) => e.segmentIndex >= bestSeg);
        if (firstAfter >= 0) return firstAfter;
      }
    }

    final firstOnPage = timeline.indexWhere((e) => e.pageIndex >= pageIdx);
    return firstOnPage >= 0 ? firstOnPage : timeline.length - 1;
  }

  /// Return inclusive `(firstEventIndex, lastEventIndex)` for timeline events currently visible.
  (int, int)? getVisibleEventBounds() {
    final timeline = widget.timeline;
    final segments = widget.segments;
    if (timeline.isEmpty || _baseTops.isEmpty || _layoutViewport.isEmpty) return null;
    if (_camera.isPageHalfMode && _pageHalfState != null) {
      final topPage = _pageHalfState!.topPageIndex;
      final botPage = _pageHalfState!.bottomPageIndex;
      int? first;
      int? last;
      for (var i = 0; i < timeline.length; i++) {
        final pIdx = timeline[i].pageIndex;
        if (pIdx == topPage || pIdx == botPage) {
          first ??= i;
          last = i;
        }
      }
      if (first != null && last != null) return (first, last);
    }
    final z = _camera.zoom;
    final isSplit = _camera.isHalfPageSplit;
    final visTopDocY = _camera.scrollY / z;
    final visBottomDocY = (_camera.scrollY + _layoutViewport.height) / z;
    final leftTopDocY = isSplit ? _camera.leftScrollY! : visTopDocY;
    final leftBotDocY = isSplit ? (_camera.leftScrollY! + _layoutViewport.height) : visBottomDocY;
    final splitMinSeg = _halfPageState != null
        ? math.min(_halfPageState!.leftStaveIndex, _halfPageState!.rightStaveIndex)
        : null;
    final splitMaxSeg = _halfPageState != null
        ? math.max(_halfPageState!.leftStaveIndex, _halfPageState!.rightStaveIndex)
        : null;

    int? first;
    int? last;
    for (var i = 0; i < timeline.length; i++) {
      final ev = timeline[i];
      if (ev.pageIndex < 0 || ev.pageIndex >= _baseTops.length) continue;
      bool visible = splitMinSeg != null &&
          splitMaxSeg != null &&
          ev.segmentIndex >= splitMinSeg &&
          ev.segmentIndex <= splitMaxSeg;
      if (!visible) {
        double nativeTopY;
        double nativeBottomY;
        if (ev.segmentIndex >= 0 && ev.segmentIndex < segments.length) {
          final seg = segments[ev.segmentIndex];
          nativeTopY = seg.coreTopY;
          nativeBottomY = seg.coreBottomY;
        } else if (ev.notes.isNotEmpty) {
          nativeTopY = ev.notes.first.topleft.y;
          nativeBottomY = ev.notes.first.bottomright.y;
        } else {
          nativeTopY = 0.0;
          nativeBottomY = _nativeHeights[ev.pageIndex];
        }
        final pH = math.max(1.0, _nativeHeights[ev.pageIndex]);
        final evTopDocY =
            _baseTops[ev.pageIndex] + (nativeTopY / pH).clamp(0.0, 1.0) * _baseHeights[ev.pageIndex];
        final evBotDocY = _baseTops[ev.pageIndex] +
            (nativeBottomY / pH).clamp(0.0, 1.0) * _baseHeights[ev.pageIndex];
        visible = (evBotDocY >= visTopDocY && evTopDocY <= visBottomDocY) ||
            (isSplit && evBotDocY >= leftTopDocY && evTopDocY <= leftBotDocY);
      }
      if (visible) {
        first ??= i;
        last = i;
      }
    }
    if (first == null || last == null) return null;
    return (first, last);
  }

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
    final idx = pageIndex.clamp(0, _baseTops.length - 1);
    if (widget.pageHalfTurnActive && !_layoutViewport.isEmpty) {
      _animatePageHalfTo(
        PageHalfTurnState.single(idx),
        animate: false,
        reportedPageOverride: idx,
      );
      return;
    }
    _pendingScrollSnap = false;
    clearHalfPageSplit();
    _stopAnimations();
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
    clearHalfPageSplit();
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
    _runZoomAnimation(
      duration: const Duration(milliseconds: 160),
      onTick: (t) {
        _camera.update(
          zoom: ui.lerpDouble(startZoom, targetZoom, t)!,
          scrollY: ui.lerpDouble(startScrollY, targetScrollY, t)!,
          panX: ui.lerpDouble(startPanX, targetPanX, t)!,
        );
      },
    );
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

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.biggest;
        if (viewport.isEmpty) return const SizedBox.shrink();
        _ensureLayout(viewport);

        return Listener(
          onPointerDown: (event) => _lastPointerDownLocalPos = event.localPosition,
          onPointerSignal: (event) {
            if (event is PointerScrollEvent) {
              if (widget.mode == ReaderMode.view && widget.pageHalfTurnActive) {
                final now = DateTime.now();
                if (now.difference(_lastWheelHalfStepAt).inMilliseconds >= 220 &&
                    event.scrollDelta.dy.abs() >= 10.0) {
                  _lastWheelHalfStepAt = now;
                  widget.onPageHalfStep?.call(event.scrollDelta.dy > 0 ? 1 : -1);
                }
                return;
              }
              _stopAnimations();
              final z = _camera.zoom;
              final nextY = (_camera.scrollY + event.scrollDelta.dy).clamp(0.0, _maxScrollY(z));
              _camera.update(zoom: z, scrollY: nextY, panX: _camera.panX);
              _updateVisiblePageReport();
              _syncManualEventReport();
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: _onTapUp,
            onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
            onDoubleTap: _onDoubleTap,
            onLongPressStart: widget.isFingeringMode ? _onFingeringLongPressStart : null,
            onLongPressMoveUpdate: widget.isFingeringMode
                ? (d) => widget.onFingeringLongPressMove?.call(d.globalPosition)
                : null,
            onLongPressEnd: widget.isFingeringMode
                ? (d) => widget.onFingeringLongPressEnd?.call(d.globalPosition)
                : null,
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
                  segments: widget.segments,
                  timeline: widget.timeline,
                  segmentsByPage: _segmentsByPage,
                  timelineByPage: _timelineByPage,
                  fingeringsByPage: _fingeringsByPage,
                  activeEventIndex: widget.activeEventIndex,
                  showPlayedNoteBoxes: widget.showPlayedNoteBoxes,
                  showPlayheadCursor: widget.showPlayheadCursor,
                  showCursorDetectedNotes: widget.showCursorDetectedNotes,
                  detectedNotesLabel: widget.detectedNotesLabel,
                  matchedEventIndices: widget.matchedEventIndices,
                  skippedEventIndices: widget.skippedEventIndices,
                  imageForPage: widget.imageForPage,
                  requestPage: widget.requestPage,
                  handIsolationMode: widget.handIsolationMode,
                  fingerings: widget.fingerings,
                  showFingerings: widget.showFingerings,
                  isFingeringMode: widget.isFingeringMode,
                  isFingeringEraserMode: widget.isFingeringEraserMode,
                  fingeringSizeScale: widget.fingeringSizeScale,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
