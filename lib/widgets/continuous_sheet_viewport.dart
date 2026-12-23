import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:material_ui/material_ui.dart';

import '../models/cmusic_models.dart';
import '../models/reader_mode.dart';
import '../rendering/barline_framing.dart';
import '../rendering/stave_focus_framing.dart';
import '../rendering/stave_strip_framing.dart';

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

/// Unified 120 FPS vertical scroll + pinch-to-zoom + Edit/Add + Stave Focus + Mic Follow viewport.
class ContinuousSheetViewport extends StatefulWidget {
  final CmusicDocument document;
  final ReaderMode mode;
  final bool autoCenter;
  final bool staveFocusMode;
  final StaveFocusArea? activeFocusArea;
  final int? selectedPageIndex;
  final CmusicFeature? selectedFeature;
  final List<StaveStripSegment> segments;
  final List<ScoreBeatEvent> timeline;
  final int? activeEventIndex;
  final bool showPlayedNoteBoxes;
  final bool showPlayheadCursor;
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
  final VoidCallback onScrollSettled;
  final void Function(int pageIndex, Offset imgPos, double hitPadImg, double screenFracX) onEditTap;
  final void Function(int pageIndex, Rect imgRect, double screenFracX) onAddBoxDrawn;
  final ValueChanged<bool> onInteractionChanged;
  final ValueChanged<int> onPageChanged;
  final ValueChanged<int>? onManualScrollToEvent;

  const ContinuousSheetViewport({
    super.key,
    required this.document,
    required this.mode,
    required this.autoCenter,
    required this.staveFocusMode,
    required this.activeFocusArea,
    required this.selectedPageIndex,
    required this.selectedFeature,
    this.segments = const [],
    this.timeline = const [],
    this.activeEventIndex,
    this.showPlayedNoteBoxes = false,
    this.showPlayheadCursor = true,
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
    required this.onScrollSettled,
    required this.onEditTap,
    required this.onAddBoxDrawn,
    required this.onInteractionChanged,
    required this.onPageChanged,
    this.onManualScrollToEvent,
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
          _syncManualEventReport();
        }
      });
  }

  @override
  void didUpdateWidget(covariant ContinuousSheetViewport oldWidget) {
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
    _zoomAnimController?.dispose();
    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
    );
    final curve = CurvedAnimation(parent: _zoomAnimController!, curve: Curves.easeOutCubic);
    curve.addListener(() {
      final t = curve.value;
      _camera.update(
        zoom: z,
        scrollY: ui.lerpDouble(startScrollY, targetScrollY, t)!,
        panX: startPanX,
      );
    });
    _zoomAnimController!.forward();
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
    final z = _camera.zoom;
    final visTopDocY = _camera.scrollY / z;
    final visBottomDocY = (_camera.scrollY + _layoutViewport.height) / z;
    int? first;
    int? last;
    for (var i = 0; i < timeline.length; i++) {
      final ev = timeline[i];
      if (ev.pageIndex < 0 || ev.pageIndex >= _baseTops.length) continue;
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
      final evTopDocY = _baseTops[ev.pageIndex] + (nativeTopY / pH).clamp(0.0, 1.0) * _baseHeights[ev.pageIndex];
      final evBotDocY = _baseTops[ev.pageIndex] + (nativeBottomY / pH).clamp(0.0, 1.0) * _baseHeights[ev.pageIndex];
      if (evBotDocY >= visTopDocY && evTopDocY <= visBottomDocY) {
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
      _syncManualEventReport();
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
              _syncManualEventReport();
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
                  segments: widget.segments,
                  timeline: widget.timeline,
                  activeEventIndex: widget.activeEventIndex,
                  showPlayedNoteBoxes: widget.showPlayedNoteBoxes,
                  showPlayheadCursor: widget.showPlayheadCursor,
                  matchedEventIndices: widget.matchedEventIndices,
                  skippedEventIndices: widget.skippedEventIndices,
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
/// Add Mode live drag box, Mic Follow cursor/played-note boxes, and the 3× finger-offset
/// circular magnifier loupe at 60–120 FPS.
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
  final List<StaveStripSegment> segments;
  final List<ScoreBeatEvent> timeline;
  final int? activeEventIndex;
  final bool showPlayedNoteBoxes;
  final bool showPlayheadCursor;
  final Set<int> matchedEventIndices;
  final Set<int> skippedEventIndices;
  final ui.Image? Function(int pageIndex) imageForPage;
  final void Function(int pageIndex) requestPage;

  static final Paint _imgPaint = Paint()..filterQuality = FilterQuality.low;
  static final Paint _loupeImgPaint = Paint()..filterQuality = FilterQuality.medium;
  static final Paint _placeholderPaint = Paint()..color = const Color(0xFF1F2329);
  static final Paint _playedStrokePaint = Paint()
    ..color = const Color(0xE600E676)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.8;
  static final Paint _currentStrokePaint = Paint()
    ..color = const Color(0xCC00E5FF)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2.0;
  static final Paint _skippedStrokePaint = Paint()
    ..color = const Color(0xD9FFB74D)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.8;
  static final Paint _playheadHairlinePaint = Paint()
    ..color = const Color(0x8800E5FF)
    ..strokeWidth = 1.8;
  static final Paint _playheadTickPaint = Paint()..color = const Color(0xD900E5FF);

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
    required this.segments,
    required this.timeline,
    required this.activeEventIndex,
    required this.showPlayedNoteBoxes,
    required this.showPlayheadCursor,
    required this.matchedEventIndices,
    required this.skippedEventIndices,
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

      // Draw Mic Follow played/skipped/active note boxes when enabled
      if (showPlayedNoteBoxes && activeEventIndex != null && timeline.isNotEmpty) {
        for (var eIdx = 0; eIdx < timeline.length; eIdx++) {
          final ev = timeline[eIdx];
          if (ev.pageIndex != i || ev.notes.isEmpty) continue;
          final isCurrent = eIdx == activeEventIndex;
          final isMatched = matchedEventIndices.contains(eIdx);
          final isSkipped = skippedEventIndices.contains(eIdx);
          if (!isCurrent && !isMatched && !isSkipped) continue;
          final paint = isCurrent
              ? _currentStrokePaint
              : (isMatched ? _playedStrokePaint : _skippedStrokePaint);
          for (final note in ev.notes) {
            final sr = _pageRectToScreen(i, note.rect, size).inflate(2.0);
            canvas.drawRRect(
              RRect.fromRectAndRadius(sr, const Radius.circular(3.0)),
              paint,
            );
          }
        }
      }

      // Draw Mic Follow vertical playhead cursor on the active stave
      if (showPlayheadCursor &&
          activeEventIndex != null &&
          activeEventIndex! >= 0 &&
          activeEventIndex! < timeline.length) {
        final ev = timeline[activeEventIndex!];
        if (ev.pageIndex == i) {
          double staveTopY;
          double staveBotY;
          if (ev.segmentIndex >= 0 && ev.segmentIndex < segments.length) {
            final seg = segments[ev.segmentIndex];
            staveTopY = seg.coreTopY;
            staveBotY = seg.coreBottomY;
          } else if (ev.notes.isNotEmpty) {
            final ys = ev.notes.map((note) => note.center.y);
            staveTopY = ys.reduce(math.min) - 40.0;
            staveBotY = ys.reduce(math.max) + 40.0;
          } else {
            staveTopY = 0.0;
            staveBotY = nativeHeights[i];
          }
          final topPt = _pageToScreen(i, Offset(ev.nativeX, staveTopY), size);
          final botPt = _pageToScreen(i, Offset(ev.nativeX, staveBotY), size);
          canvas.drawLine(topPt, botPt, _playheadHairlinePaint);
          final topTri = Path()
            ..moveTo(topPt.dx - 5.0, topPt.dy)
            ..lineTo(topPt.dx + 5.0, topPt.dy)
            ..lineTo(topPt.dx, topPt.dy + 6.5)
            ..close();
          final botTri = Path()
            ..moveTo(botPt.dx - 5.0, botPt.dy)
            ..lineTo(botPt.dx + 5.0, botPt.dy)
            ..lineTo(botPt.dx, botPt.dy - 6.5)
            ..close();
          canvas.drawPath(topTri, _playheadTickPaint);
          canvas.drawPath(botTri, _playheadTickPaint);
        }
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
        oldDelegate.selectedFeature != selectedFeature ||
        oldDelegate.activeEventIndex != activeEventIndex ||
        oldDelegate.showPlayedNoteBoxes != showPlayedNoteBoxes ||
        oldDelegate.showPlayheadCursor != showPlayheadCursor ||
        oldDelegate.matchedEventIndices != matchedEventIndices ||
        oldDelegate.skippedEventIndices != skippedEventIndices ||
        oldDelegate.segments != segments ||
        oldDelegate.timeline != timeline;
  }
}

