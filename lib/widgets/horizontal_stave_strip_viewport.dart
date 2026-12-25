import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:material_ui/material_ui.dart';

import '../models/practice_section.dart';
import '../rendering/stave_strip_framing.dart';

/// Camera state driving [_HorizontalStaveStripPainter] with zero widget rebuilds during scroll/zoom.
class _StripCamera extends ChangeNotifier {
  double zoom = 1.0;
  double scrollX = 0.0;
  double panY = 0.0;
  bool isDraggingCursor = false;

  void update({required double zoom, required double scrollX, required double panY}) {
    if (this.zoom == zoom && this.scrollX == scrollX && this.panY == panY) return;
    this.zoom = zoom;
    this.scrollX = scrollX;
    this.panY = panY;
    notifyListeners();
  }

  void setDraggingCursor(bool dragging) {
    if (isDraggingCursor == dragging) return;
    isDraggingCursor = dragging;
    notifyListeners();
  }
}

/// 120 FPS continuous horizontal stave-strip viewport that slices `.cmusic` pages
/// by stave and appends them horizontally left-to-right with live padding support,
/// pinch-to-zoom, practice-section auto-looping, and smooth microphone auto-scroll.
class HorizontalStaveStripViewport extends StatefulWidget {
  final List<StaveStripSegment> segments;
  final List<ScoreBeatEvent> timeline;
  final int? activeEventIndex;
  final StripPosition? playheadPosition;
  final bool showPlayedNoteBoxes;
  final bool showPlayheadCursor;
  final bool showCursorDetectedNotes;
  final String detectedNotesLabel;
  final Set<int> matchedEventIndices;
  final Set<int> skippedEventIndices;
  final PracticeSection? activeSection;
  final StripPosition? pickingStartAnchor;
  final bool isPickingPoint;
  final ValueChanged<StripPosition>? onStripPointPicked;
  final VoidCallback? onSectionLoopWrapped;
  final ValueListenable<int> imageVersion;
  final ui.Image? Function(int pageIndex) imageForPage;
  final void Function(int pageIndex) requestPage;
  final VoidCallback onCenterTap;
  final ValueChanged<bool> onInteractionChanged;
  final void Function(int segmentIndex, int pageIndex) onPositionChanged;
  final ValueChanged<int> onManualScrollToEvent;
  final StripPosition? initialPosition;

  const HorizontalStaveStripViewport({
    super.key,
    required this.segments,
    required this.timeline,
    required this.activeEventIndex,
    this.playheadPosition,
    this.showPlayedNoteBoxes = false,
    this.showPlayheadCursor = true,
    this.showCursorDetectedNotes = false,
    this.detectedNotesLabel = '',
    this.matchedEventIndices = const {},
    this.skippedEventIndices = const {},
    this.activeSection,
    this.pickingStartAnchor,
    this.isPickingPoint = false,
    this.onStripPointPicked,
    this.onSectionLoopWrapped,
    required this.imageVersion,
    required this.imageForPage,
    required this.requestPage,
    required this.onCenterTap,
    required this.onInteractionChanged,
    required this.onPositionChanged,
    required this.onManualScrollToEvent,
    this.initialPosition,
  });

  @override
  State<HorizontalStaveStripViewport> createState() => HorizontalStaveStripViewportState();
}

class HorizontalStaveStripViewportState extends State<HorizontalStaveStripViewport>
    with TickerProviderStateMixin {
  static const double _staveGap = 4.0;
  static const double _minZoom = 1.0;
  static const double _maxZoom = 4.0;
  static const double _playheadViewportFrac = 0.28;

  final _StripCamera _camera = _StripCamera();

  double _gestureStartZoom = 1.0;
  double _gestureDocAnchorX = 0.0;
  double _gestureDocAnchorY = 0.0;
  double _gestureStartScrollX = 0.0;
  bool _draggedForward = false;
  bool _flingMovingForward = false;
  bool _wasPinching = false;
  bool _interactionActive = false;
  bool _isDraggingCursor = false;
  int? _lastDraggedEventIndex;
  Offset? _lastPointerDownLocalPos;
  Offset? _doubleTapPos;

  Size _layoutViewport = Size.zero;
  List<StaveStripSegment>? _layoutSegments;
  List<double> _segLefts = const [];
  List<double> _segWidths = const [];
  List<double> _segTops = const [];
  List<double> _segHeights = const [];
  double _baseTotalWidth = 0.0;
  int _reportedSegIndex = 0;

  late final AnimationController _flingController;
  AnimationController? _scrollAnimController;

  void _setInteractionActive(bool active) {
    if (_interactionActive == active) return;
    _interactionActive = active;
    widget.onInteractionChanged(active);
  }

  @override
  void initState() {
    super.initState();
    _flingController = AnimationController.unbounded(vsync: this)
      ..addListener(_onFlingTick)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed || status == AnimationStatus.dismissed) {
          _setInteractionActive(false);
          _syncManualEventReport();
        }
      });
  }

  @override
  void didUpdateWidget(covariant HorizontalStaveStripViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.segments, widget.segments)) {
      _layoutSegments = null;
    }
  }

  @override
  void dispose() {
    if (_interactionActive) {
      _interactionActive = false;
      widget.onInteractionChanged(false);
    }
    _flingController.dispose();
    _scrollAnimController?.dispose();
    _camera.dispose();
    super.dispose();
  }

  void _stopAnimations() {
    final wasFlinging = _flingController.isAnimating;
    if (wasFlinging) {
      _flingController.stop();
      // AnimationController.stop() does not fire completed/dismissed status listeners,
      // so explicitly release the interaction lock to prevent color baking from stalling.
      _setInteractionActive(false);
    }
    if (_scrollAnimController?.isAnimating == true) _scrollAnimController!.stop();
  }

  double _maxScrollX(double zoom) =>
      math.max(0.0, _baseTotalWidth * zoom - _layoutViewport.width);

  double _maxPanY(double zoom) =>
      math.max(0.0, _layoutViewport.height * (zoom - 1.0));

  double? _docXForPosition(StripPosition pos) {
    if (_segLefts.isEmpty) return null;
    final s = pos.segmentIndex.clamp(0, _segLefts.length - 1);
    return _segLefts[s] + pos.fracX.clamp(0.0, 1.0) * _segWidths[s];
  }

  (double startScrollX, double endScrollX)? _activeLoopScrollBounds(double zoom) {
    final sec = widget.activeSection;
    if (sec == null || _segLefts.isEmpty || _layoutViewport.isEmpty) return null;
    final startDocX = _docXForPosition(sec.start);
    final endDocX = _docXForPosition(sec.end);
    if (startDocX == null || endDocX == null) return null;
    final maxX = _maxScrollX(zoom);
    final offset = _layoutViewport.width * _playheadViewportFrac;
    final startScroll = (startDocX * zoom - offset).clamp(0.0, maxX);
    final endScroll = (endDocX * zoom - offset).clamp(0.0, maxX);
    return (startScroll, math.max(startScroll, endScroll));
  }

  void _ensureLayout(Size viewport) {
    if (_layoutViewport == viewport && identical(_layoutSegments, widget.segments)) {
      return;
    }

    final isFirstLayout = _segLefts.isEmpty;
    // Preserve current reading position (segment + horizontal fraction) across padding changes/rotations.
    int? anchorSeg;
    double anchorFracX = 0.0;
    if (!isFirstLayout && _layoutViewport.width > 0) {
      final probeDocX = (_camera.scrollX + _layoutViewport.width * _playheadViewportFrac) / _camera.zoom;
      int s = 0;
      for (var i = 0; i < _segLefts.length; i++) {
        if (_segLefts[i] <= probeDocX) {
          s = i;
        } else {
          break;
        }
      }
      anchorSeg = s;
      anchorFracX = ((probeDocX - _segLefts[s]) / math.max(1.0, _segWidths[s])).clamp(0.0, 1.0);
    } else if (isFirstLayout && widget.initialPosition != null) {
      anchorSeg = widget.initialPosition!.segmentIndex;
      anchorFracX = widget.initialPosition!.fracX.clamp(0.0, 1.0);
    }

    _layoutViewport = viewport;
    _layoutSegments = widget.segments;

    final segs = widget.segments;
    final n = segs.length;
    if (n == 0) {
      _segLefts = const [];
      _segWidths = const [];
      _segTops = const [];
      _segHeights = const [];
      _baseTotalWidth = 0.0;
      return;
    }

    final vh = math.max(1.0, viewport.height);
    final cropHeights = segs.map((s) => s.cropHeight).toList()..sort();
    final medianCropH = math.max(1.0, cropHeights[cropHeights.length ~/ 2]);
    final refScale = vh / medianCropH;

    final lefts = List<double>.filled(n, 0.0);
    final widths = List<double>.filled(n, 0.0);
    final tops = List<double>.filled(n, 0.0);
    final heights = List<double>.filled(n, 0.0);

    double x = 0.0;
    for (var i = 0; i < n; i++) {
      final seg = segs[i];
      // Keep notehead size consistent while guaranteeing every stave fits vertically.
      final scale = math.min(vh / seg.cropHeight, refScale * 1.15);
      final h = seg.cropHeight * scale;
      final w = seg.cropWidth * scale;
      lefts[i] = x;
      widths[i] = w;
      heights[i] = h;
      tops[i] = (vh - h) / 2.0;
      x += w + _staveGap;
    }

    _segLefts = lefts;
    _segWidths = widths;
    _segTops = tops;
    _segHeights = heights;
    _baseTotalWidth = math.max(0.0, x - _staveGap);

    final z = _camera.zoom;
    double nextScrollX = _camera.scrollX;
    if (anchorSeg != null) {
      final safeSeg = anchorSeg.clamp(0, _segLefts.length - 1);
      final newDocX = _segLefts[safeSeg] + anchorFracX * _segWidths[safeSeg];
      nextScrollX = (isFirstLayout && anchorFracX <= 0.001)
          ? newDocX * z
          : newDocX * z - viewport.width * _playheadViewportFrac;
      _reportedSegIndex = safeSeg;
    }
    _camera.update(
      zoom: z,
      scrollX: nextScrollX.clamp(0.0, _maxScrollX(z)),
      panY: _camera.panY.clamp(0.0, _maxPanY(z)),
    );
  }

  /// Return the current playhead reading position as a padding-independent [StripPosition].
  StripPosition getCurrentPlayheadPosition() {
    if (_segLefts.isEmpty || _layoutViewport.isEmpty) {
      return const StripPosition(segmentIndex: 0, fracX: 0.0);
    }
    final probeDocX =
        (_camera.scrollX + _layoutViewport.width * _playheadViewportFrac) / _camera.zoom;
    return _stripPositionForDocX(probeDocX);
  }

  StripPosition _stripPositionForDocX(double docX) {
    if (_segLefts.isEmpty) {
      return const StripPosition(segmentIndex: 0, fracX: 0.0);
    }
    int lo = 0;
    int hi = _segLefts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (_segLefts[mid] <= docX) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    final frac = ((docX - _segLefts[lo]) / math.max(1.0, _segWidths[lo])).clamp(0.0, 1.0);
    return StripPosition(segmentIndex: lo, fracX: frac);
  }

  /// Scroll the strip so [pos] sits cleanly at the playhead reading position.
  void scrollToPosition(StripPosition pos, {bool animate = true}) {
    final docX = _docXForPosition(pos);
    if (docX == null || _layoutViewport.isEmpty) return;
    _stopAnimations();
    final z = _camera.zoom;
    final targetX = (docX * z - _layoutViewport.width * _playheadViewportFrac)
        .clamp(0.0, _maxScrollX(z));
    if (!animate) {
      _camera.update(zoom: z, scrollX: targetX, panY: _camera.panY);
      _updateVisibleSegmentReport();
      return;
    }
    _animateCameraTo(
      targetZoom: z,
      targetScrollX: targetX,
      targetPanY: _camera.panY,
      duration: const Duration(milliseconds: 260),
    );
  }

  /// Jump or smoothly animate the strip to the start of [segmentIndex].
  void jumpToSegment(int segmentIndex, {bool animate = false}) {
    if (_segLefts.isEmpty || _layoutViewport.isEmpty) return;
    _stopAnimations();
    final idx = segmentIndex.clamp(0, _segLefts.length - 1);
    final z = _camera.zoom;
    final targetX = (_segLefts[idx] * z).clamp(0.0, _maxScrollX(z));
    _reportedSegIndex = idx;
    if (!animate) {
      _camera.update(zoom: z, scrollX: targetX, panY: _camera.panY);
      return;
    }
    _animateCameraTo(targetZoom: z, targetScrollX: targetX, targetPanY: _camera.panY);
  }

  /// Smoothly scroll the horizontal strip so [event] sits comfortably at ~28% from the left edge.
  void scrollToEvent(ScoreBeatEvent event, {bool animate = true}) {
    if (_segLefts.isEmpty || _layoutViewport.isEmpty) return;
    if (event.segmentIndex < 0 || event.segmentIndex >= _segLefts.length) return;
    _stopAnimations();
    final z = _camera.zoom;
    final docX = _segLefts[event.segmentIndex] +
        event.segmentFracX * _segWidths[event.segmentIndex];
    final targetX = (docX * z - _layoutViewport.width * _playheadViewportFrac)
        .clamp(0.0, _maxScrollX(z));
    if (!animate) {
      _camera.update(zoom: z, scrollX: targetX, panY: _camera.panY);
      _updateVisibleSegmentReport();
      return;
    }
    _animateCameraTo(
      targetZoom: z,
      targetScrollX: targetX,
      targetPanY: _camera.panY,
      duration: const Duration(milliseconds: 280),
    );
  }

  /// Return inclusive `(firstEventIndex, lastEventIndex)` for timeline events currently visible on screen.
  (int, int)? getVisibleEventBounds() {
    final timeline = widget.timeline;
    if (timeline.isEmpty || _segLefts.isEmpty || _layoutViewport.isEmpty) return null;
    final visLeftDocX = _camera.scrollX / _camera.zoom;
    final visRightDocX = (_camera.scrollX + _layoutViewport.width) / _camera.zoom;
    int? first;
    int? last;
    for (var i = 0; i < timeline.length; i++) {
      final ev = timeline[i];
      if (ev.segmentIndex < 0 || ev.segmentIndex >= _segLefts.length) continue;
      final evDocX = _segLefts[ev.segmentIndex] + ev.segmentFracX * _segWidths[ev.segmentIndex];
      if (evDocX >= visLeftDocX && evDocX <= visRightDocX) {
        first ??= i;
        last = i;
      }
    }
    if (first == null || last == null) return null;
    return (first, last);
  }

  /// Return the document X coordinate of [event] in the current strip layout.
  double? docXForEvent(ScoreBeatEvent event) {
    if (_segLefts.isEmpty ||
        event.segmentIndex < 0 ||
        event.segmentIndex >= _segLefts.length) {
      return null;
    }
    return _segLefts[event.segmentIndex] +
        event.segmentFracX * _segWidths[event.segmentIndex];
  }

  /// Smoothly position the strip directly at fractional event index [fractionalEventIndex]
  /// (used for silky-smooth continuous scrolling during audio playback).
  void scrollToFractionalEvent(double fractionalEventIndex) {
    final timeline = widget.timeline;
    if (timeline.isEmpty || _segLefts.isEmpty || _layoutViewport.isEmpty) return;
    _stopAnimations();
    final clamped = fractionalEventIndex.clamp(0.0, (timeline.length - 1).toDouble());
    final lo = clamped.floor();
    final hi = math.min(timeline.length - 1, lo + 1);
    final t = clamped - lo;
    final loDocX = docXForEvent(timeline[lo]);
    final hiDocX = docXForEvent(timeline[hi]);
    if (loDocX == null || hiDocX == null) return;
    final docX = ui.lerpDouble(loDocX, hiDocX, t)!;
    final z = _camera.zoom;
    final targetX = (docX * z - _layoutViewport.width * _playheadViewportFrac)
        .clamp(0.0, _maxScrollX(z));
    _camera.update(zoom: z, scrollX: targetX, panY: _camera.panY);
    _updateVisibleSegmentReport();
  }

  /// Find the [ScoreBeatEvent] closest to document X coordinate [docX].
  int _findClosestEventAtDocX(double docX) {
    final timeline = widget.timeline;
    if (timeline.isEmpty || _segLefts.isEmpty) return 0;
    int bestIdx = 0;
    double bestDist = double.infinity;
    for (var i = 0; i < timeline.length; i++) {
      final ev = timeline[i];
      if (ev.segmentIndex < 0 || ev.segmentIndex >= _segLefts.length) continue;
      final evDocX = _segLefts[ev.segmentIndex] + ev.segmentFracX * _segWidths[ev.segmentIndex];
      final d = (evDocX - docX).abs();
      if (d < bestDist) {
        bestDist = d;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  /// Find the [ScoreBeatEvent] closest to the current playhead position on screen.
  int findClosestEventAtPlayhead() {
    if (widget.timeline.isEmpty || _segLefts.isEmpty || _layoutViewport.isEmpty) return 0;
    final probeDocX =
        (_camera.scrollX + _layoutViewport.width * _playheadViewportFrac) / _camera.zoom;
    return _findClosestEventAtDocX(probeDocX);
  }

  /// Return `(screenX, topY, bottomY)` of the active draggable Mic/MIDI playhead cursor, or `null`.
  (double, double, double)? _activeCursorScreenBounds() {
    if (widget.isPickingPoint ||
        !widget.showPlayheadCursor ||
        widget.playheadPosition != null ||
        widget.activeEventIndex == null ||
        widget.timeline.isEmpty ||
        _segLefts.isEmpty ||
        _layoutViewport.isEmpty) {
      return null;
    }
    final evIdx = widget.activeEventIndex!;
    if (evIdx < 0 || evIdx >= widget.timeline.length) return null;
    final ev = widget.timeline[evIdx];
    final segIdx = ev.segmentIndex;
    if (segIdx < 0 || segIdx >= _segLefts.length) return null;
    final z = _camera.zoom;
    final evScreenX = (_segLefts[segIdx] + ev.segmentFracX * _segWidths[segIdx]) * z - _camera.scrollX;
    if (evScreenX < -32.0 || evScreenX > _layoutViewport.width + 32.0) return null;
    final top = _segTops[segIdx] * z - _camera.panY;
    final bottom = top + _segHeights[segIdx] * z;
    return (evScreenX, top, bottom);
  }

  bool _hitTestsCursorHandle(Offset localPos) {
    final bounds = _activeCursorScreenBounds();
    if (bounds == null) return false;
    final (evX, top, bottom) = bounds;
    return (localPos.dx - evX).abs() <= 28.0 &&
        localPos.dy >= top - 28.0 &&
        localPos.dy <= bottom + 28.0;
  }

  void _wrapToSectionStart() {
    final sec = widget.activeSection;
    if (sec == null) return;
    _stopAnimations();
    _setInteractionActive(false);
    scrollToPosition(sec.start, animate: true);
    widget.onSectionLoopWrapped?.call();
  }

  void _animateCameraTo({
    required double targetZoom,
    required double targetScrollX,
    required double targetPanY,
    Duration duration = const Duration(milliseconds: 220),
  }) {
    final startZoom = _camera.zoom;
    final startX = _camera.scrollX;
    final startY = _camera.panY;
    _scrollAnimController?.dispose();
    _scrollAnimController = AnimationController(vsync: this, duration: duration);
    final curve = CurvedAnimation(parent: _scrollAnimController!, curve: Curves.easeOutCubic);
    curve.addListener(() {
      final t = curve.value;
      _camera.update(
        zoom: ui.lerpDouble(startZoom, targetZoom, t)!,
        scrollX: ui.lerpDouble(startX, targetScrollX, t)!,
        panY: ui.lerpDouble(startY, targetPanY, t)!,
      );
      _updateVisibleSegmentReport();
    });
    _scrollAnimController!.forward();
  }

  void _onFlingTick() {
    final z = _camera.zoom;
    final maxX = _maxScrollX(z);
    final nextX = _flingController.value.clamp(0.0, maxX);

    if (!widget.isPickingPoint && _flingMovingForward) {
      final loopBounds = _activeLoopScrollBounds(z);
      if (loopBounds != null && nextX >= loopBounds.$2 - 0.5) {
        _flingController.stop();
        _wrapToSectionStart();
        return;
      }
    }

    _camera.update(zoom: z, scrollX: nextX, panY: _camera.panY);
    _updateVisibleSegmentReport();
    if ((_flingController.value <= 0 && nextX == 0) ||
        (_flingController.value >= maxX && nextX == maxX)) {
      _flingController.stop();
      _setInteractionActive(false);
      _syncManualEventReport();
    }
  }

  void _updateVisibleSegmentReport() {
    if (_segLefts.isEmpty || widget.segments.isEmpty) return;
    final probeDocX =
        (_camera.scrollX + _layoutViewport.width * _playheadViewportFrac) / _camera.zoom;
    int lo = 0;
    int hi = _segLefts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) >> 1;
      if (_segLefts[mid] <= probeDocX) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    if (lo != _reportedSegIndex) {
      _reportedSegIndex = lo;
      widget.onPositionChanged(lo, widget.segments[lo].pageIndex);
    }
  }

  void _syncManualEventReport() {
    if (widget.timeline.isEmpty) return;
    widget.onManualScrollToEvent(findClosestEventAtPlayhead());
  }

  void _onScaleStart(ScaleStartDetails details) {
    _stopAnimations();
    _setInteractionActive(true);

    final downPos = _lastPointerDownLocalPos;
    if (details.pointerCount == 1 &&
        ((downPos != null && _hitTestsCursorHandle(downPos)) ||
            _hitTestsCursorHandle(details.localFocalPoint))) {
      _isDraggingCursor = true;
      _wasPinching = false;
      _lastDraggedEventIndex = widget.activeEventIndex;
      _camera.setDraggingCursor(true);
      final docX = (_camera.scrollX + details.localFocalPoint.dx) / _camera.zoom;
      final bestIdx = _findClosestEventAtDocX(docX);
      if (bestIdx != _lastDraggedEventIndex) {
        _lastDraggedEventIndex = bestIdx;
        widget.onManualScrollToEvent(bestIdx);
      }
      return;
    }

    _isDraggingCursor = false;
    _camera.setDraggingCursor(false);
    _gestureStartZoom = _camera.zoom;
    _gestureStartScrollX = _camera.scrollX;
    _draggedForward = false;
    _wasPinching = details.pointerCount >= 2;
    _gestureDocAnchorX = (_camera.scrollX + details.localFocalPoint.dx) / _camera.zoom;
    _gestureDocAnchorY = (_camera.panY + details.localFocalPoint.dy) / _camera.zoom;
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    if (_isDraggingCursor) {
      if (details.pointerCount >= 2) {
        _isDraggingCursor = false;
        _lastDraggedEventIndex = null;
        _camera.setDraggingCursor(false);
        _gestureStartZoom = _camera.zoom;
        _gestureStartScrollX = _camera.scrollX;
        _wasPinching = true;
        _gestureDocAnchorX = (_camera.scrollX + details.localFocalPoint.dx) / _camera.zoom;
        _gestureDocAnchorY = (_camera.panY + details.localFocalPoint.dy) / _camera.zoom;
        return;
      }
      final docX = (_camera.scrollX + details.localFocalPoint.dx) / _camera.zoom;
      final bestIdx = _findClosestEventAtDocX(docX);
      if (bestIdx != _lastDraggedEventIndex) {
        _lastDraggedEventIndex = bestIdx;
        widget.onManualScrollToEvent(bestIdx);
      }
      return;
    }

    if (details.pointerCount >= 2) {
      _wasPinching = true;
    }
    final nextZoom = (_gestureStartZoom * details.scale).clamp(_minZoom, _maxZoom);
    final rawScrollX = _gestureDocAnchorX * nextZoom - details.localFocalPoint.dx;
    final maxX = _maxScrollX(nextZoom);

    double nextScrollX;
    if (!widget.isPickingPoint) {
      final loopBounds = _activeLoopScrollBounds(nextZoom);
      if (loopBounds != null) {
        // Gentle overscroll cushion beyond section end signals loop-back on release.
        final softMin = math.max(0.0, loopBounds.$1 - 48.0);
        final softMax = math.min(maxX, loopBounds.$2 + 36.0);
        nextScrollX = rawScrollX.clamp(softMin, math.max(softMin, softMax));
      } else {
        nextScrollX = rawScrollX.clamp(0.0, maxX);
      }
    } else {
      nextScrollX = rawScrollX.clamp(0.0, maxX);
    }

    if (rawScrollX > _gestureStartScrollX + 4.0) {
      _draggedForward = true;
    }
    final nextPanY = (_gestureDocAnchorY * nextZoom - details.localFocalPoint.dy)
        .clamp(0.0, _maxPanY(nextZoom));
    _camera.update(zoom: nextZoom, scrollX: nextScrollX, panY: nextPanY);
    _updateVisibleSegmentReport();
  }

  void _onScaleEnd(ScaleEndDetails details) {
    if (_isDraggingCursor) {
      _isDraggingCursor = false;
      _lastDraggedEventIndex = null;
      _camera.setDraggingCursor(false);
      _setInteractionActive(false);
      return;
    }
    if (_wasPinching) {
      _wasPinching = false;
      _setInteractionActive(false);
      _syncManualEventReport();
      return;
    }
    final vx = details.velocity.pixelsPerSecond.dx;
    final loopBounds = widget.isPickingPoint ? null : _activeLoopScrollBounds(_camera.zoom);
    if (loopBounds != null) {
      final atOrPastEnd = _camera.scrollX >= loopBounds.$2 - 1.5;
      final swipedForward = vx < -80;
      if (atOrPastEnd && (_draggedForward || swipedForward)) {
        _wrapToSectionStart();
        return;
      }
      if (_camera.scrollX < loopBounds.$1 - 1.5 && vx >= -80) {
        _setInteractionActive(false);
        scrollToPosition(widget.activeSection!.start, animate: true);
        return;
      }
    }

    if (vx.abs() > 100) {
      _flingMovingForward = vx < 0;
      final sim = FrictionSimulation(0.06, _camera.scrollX, -vx);
      _flingController.animateWith(sim);
    } else {
      _setInteractionActive(false);
      _syncManualEventReport();
    }
  }

  void _onDoubleTap() {
    if (widget.isPickingPoint) return;
    _stopAnimations();
    final tap = _doubleTapPos ?? Offset(_layoutViewport.width / 2, _layoutViewport.height / 2);
    final startZoom = _camera.zoom;
    final docX = (_camera.scrollX + tap.dx) / startZoom;
    final docY = (_camera.panY + tap.dy) / startZoom;

    final targetZoom = startZoom > 1.25 ? 1.0 : 2.0;
    final targetX = (docX * targetZoom - tap.dx).clamp(0.0, _maxScrollX(targetZoom));
    final targetY = (docY * targetZoom - tap.dy).clamp(0.0, _maxPanY(targetZoom));
    _animateCameraTo(targetZoom: targetZoom, targetScrollX: targetX, targetPanY: targetY);
  }

  void _handleTapUp(TapUpDetails details) {
    if (widget.isPickingPoint && widget.onStripPointPicked != null) {
      final docX = (_camera.scrollX + details.localPosition.dx) / _camera.zoom;
      final pos = _stripPositionForDocX(docX);
      widget.onStripPointPicked!(pos);
      return;
    }
    widget.onCenterTap();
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
              _stopAnimations();
              final z = _camera.zoom;
              final delta = event.scrollDelta.dx.abs() > event.scrollDelta.dy.abs()
                  ? event.scrollDelta.dx
                  : event.scrollDelta.dy;
              final loopBounds = widget.isPickingPoint ? null : _activeLoopScrollBounds(z);
              if (loopBounds != null && delta > 0 && _camera.scrollX + delta >= loopBounds.$2 - 0.5) {
                _wrapToSectionStart();
                return;
              }
              final nextX = (_camera.scrollX + delta).clamp(0.0, _maxScrollX(z));
              _camera.update(zoom: z, scrollX: nextX, panY: _camera.panY);
              _updateVisibleSegmentReport();
              _syncManualEventReport();
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: _handleTapUp,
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
                painter: _HorizontalStaveStripPainter(
                  camera: _camera,
                  imageVersion: widget.imageVersion,
                  segments: widget.segments,
                  timeline: widget.timeline,
                  activeEventIndex: widget.activeEventIndex,
                  playheadPosition: widget.playheadPosition,
                  showPlayedNoteBoxes: widget.showPlayedNoteBoxes,
                  showPlayheadCursor: widget.showPlayheadCursor,
                  showCursorDetectedNotes: widget.showCursorDetectedNotes,
                  detectedNotesLabel: widget.detectedNotesLabel,
                  matchedEventIndices: widget.matchedEventIndices,
                  skippedEventIndices: widget.skippedEventIndices,
                  activeSection: widget.activeSection,
                  pickingStartAnchor: widget.pickingStartAnchor,
                  segLefts: _segLefts,
                  segWidths: _segWidths,
                  segTops: _segTops,
                  segHeights: _segHeights,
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

class _HorizontalStaveStripPainter extends CustomPainter {
  final _StripCamera camera;
  final ValueListenable<int> imageVersion;
  final List<StaveStripSegment> segments;
  final List<ScoreBeatEvent> timeline;
  final int? activeEventIndex;
  final StripPosition? playheadPosition;
  final bool showPlayedNoteBoxes;
  final bool showPlayheadCursor;
  final bool showCursorDetectedNotes;
  final String detectedNotesLabel;
  final Set<int> matchedEventIndices;
  final Set<int> skippedEventIndices;
  final PracticeSection? activeSection;
  final StripPosition? pickingStartAnchor;
  final List<double> segLefts;
  final List<double> segWidths;
  final List<double> segTops;
  final List<double> segHeights;
  final ui.Image? Function(int pageIndex) imageForPage;
  final void Function(int pageIndex) requestPage;

  static final Paint _imgPaint = Paint()..filterQuality = FilterQuality.low;
  static final Paint _placeholderPaint = Paint()..color = const Color(0xFF1F2329);
  static final Paint _seamPaint = Paint()
    ..color = const Color(0xFF2D333E)
    ..strokeWidth = 2.0;
  static final Paint _pageSeamPaint = Paint()
    ..color = const Color(0xFF019788)
    ..strokeWidth = 2.5;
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

  // Subtle, unobtrusive current-position indicator (thin hairline + draggable top handle + edge tick).
  static final Paint _playheadHairlinePaint = Paint()
    ..color = const Color(0x5500E5FF)
    ..strokeWidth = 1.4;
  static final Paint _playheadDraggingHairlinePaint = Paint()
    ..color = const Color(0xCC00E5FF)
    ..strokeWidth = 2.2;
  static final Paint _playheadTickPaint = Paint()..color = const Color(0xB300E5FF);
  static final Paint _handleGlowPaint = Paint()..color = const Color(0x3800E5FF);
  static final Paint _handleFillPaint = Paint()..color = const Color(0xE6111722);
  static final Paint _handleBorderPaint = Paint()
    ..color = const Color(0xE600E5FF)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.8;
  static final Paint _handleGripPaint = Paint()
    ..color = const Color(0xE680F4FF)
    ..strokeWidth = 1.4
    ..strokeCap = StrokeCap.round;
  static final Paint _detectedPillFillPaint = Paint()..color = const Color(0xD8111722);
  static final Paint _detectedPillBorderPaint = Paint()
    ..color = const Color(0xCC00E5FF)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.25;

  // Practice section dim mask & start/end brackets.
  static final Paint _sectionDimPaint = Paint()..color = const Color(0x52000000);
  static final Paint _sectionStartPaint = Paint()
    ..color = const Color(0xCC00E676)
    ..strokeWidth = 2.0
    ..style = PaintingStyle.stroke;
  static final Paint _sectionEndPaint = Paint()
    ..color = const Color(0xCCFFB74D)
    ..strokeWidth = 2.0
    ..style = PaintingStyle.stroke;

  _HorizontalStaveStripPainter({
    required this.camera,
    required this.imageVersion,
    required this.segments,
    required this.timeline,
    required this.activeEventIndex,
    required this.playheadPosition,
    required this.showPlayedNoteBoxes,
    required this.showPlayheadCursor,
    required this.showCursorDetectedNotes,
    required this.detectedNotesLabel,
    required this.matchedEventIndices,
    required this.skippedEventIndices,
    required this.activeSection,
    required this.pickingStartAnchor,
    required this.segLefts,
    required this.segWidths,
    required this.segTops,
    required this.segHeights,
    required this.imageForPage,
    required this.requestPage,
  }) : super(repaint: Listenable.merge([camera, imageVersion]));

  double? _screenXForPosition(StripPosition pos, double zoom, double scrollX) {
    if (segLefts.isEmpty) return null;
    final s = pos.segmentIndex.clamp(0, segLefts.length - 1);
    final docX = segLefts[s] + pos.fracX.clamp(0.0, 1.0) * segWidths[s];
    return docX * zoom - scrollX;
  }

  void _drawBracket(Canvas canvas, double x, double top, double bottom, Paint paint, bool isStart) {
    final lip = isStart ? 10.0 : -10.0;
    final path = Path()
      ..moveTo(x + lip, top)
      ..lineTo(x, top)
      ..lineTo(x, bottom)
      ..lineTo(x + lip, bottom);
    canvas.drawPath(path, paint);
  }

  @override
  void paint(Canvas canvas, Size size) {
    final n = segments.length;
    if (n == 0 || size.isEmpty) return;

    final zoom = camera.zoom;
    final scrollX = camera.scrollX;
    final panY = camera.panY;

    final minDocX = scrollX / zoom;
    int lo = 0;
    int hi = n - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (segLefts[mid] + segWidths[mid] < minDocX) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }

    for (var i = lo; i < n; i++) {
      final left = segLefts[i] * zoom - scrollX;
      if (left > size.width) break;
      final width = segWidths[i] * zoom;
      if (left + width < 0) continue;

      final top = segTops[i] * zoom - panY;
      final height = segHeights[i] * zoom;
      final dst = Rect.fromLTWH(left, top, width, height);

      final seg = segments[i];
      final img = imageForPage(seg.pageIndex);
      if (img == null) {
        canvas.drawRect(dst, _placeholderPaint);
        requestPage(seg.pageIndex);
      } else {
        final norm = seg.normalizedSourceRect;
        final iw = img.width.toDouble();
        final ih = img.height.toDouble();
        final src = Rect.fromLTRB(
          norm.left * iw,
          norm.top * ih,
          norm.right * iw,
          norm.bottom * ih,
        );
        canvas.drawImageRect(img, src, dst, _imgPaint);
      }

      // Draw subtle seam divider between appended staves (highlighted on page breaks).
      if (i > 0) {
        final isNewPage = seg.pageIndex != segments[i - 1].pageIndex;
        final seamX = left - 2.0 * zoom;
        canvas.drawLine(
          Offset(seamX, top),
          Offset(seamX, top + height),
          isNewPage ? _pageSeamPaint : _seamPaint,
        );
      }
    }

    // Draw active practice section dim veil & crisp start/end loop brackets.
    final sec = activeSection;
    if (sec != null) {
      final startX = _screenXForPosition(sec.start, zoom, scrollX);
      final endX = _screenXForPosition(sec.end, zoom, scrollX);
      if (startX != null && endX != null) {
        if (startX > 0) {
          canvas.drawRect(
            Rect.fromLTRB(0, 0, math.min(startX, size.width), size.height),
            _sectionDimPaint,
          );
        }
        if (endX < size.width) {
          canvas.drawRect(
            Rect.fromLTRB(math.max(0.0, endX), 0, size.width, size.height),
            _sectionDimPaint,
          );
        }
        final sSeg = sec.start.segmentIndex.clamp(0, n - 1);
        final eSeg = sec.end.segmentIndex.clamp(0, n - 1);
        if (startX >= -14 && startX <= size.width + 14) {
          final top = (segTops[sSeg] * zoom - panY).clamp(0.0, size.height);
          final bot = ((segTops[sSeg] + segHeights[sSeg]) * zoom - panY).clamp(0.0, size.height);
          _drawBracket(canvas, startX, top + 2, bot - 2, _sectionStartPaint, true);
        }
        if (endX >= -14 && endX <= size.width + 14) {
          final top = (segTops[eSeg] * zoom - panY).clamp(0.0, size.height);
          final bot = ((segTops[eSeg] + segHeights[eSeg]) * zoom - panY).clamp(0.0, size.height);
          _drawBracket(canvas, endX, top + 2, bot - 2, _sectionEndPaint, false);
        }
      }
    }

    // Draw draft start pin when user is selecting a custom section end point.
    final pickStart = pickingStartAnchor;
    if (pickStart != null) {
      final startX = _screenXForPosition(pickStart, zoom, scrollX);
      if (startX != null && startX >= -14 && startX <= size.width + 14) {
        final sSeg = pickStart.segmentIndex.clamp(0, n - 1);
        final top = (segTops[sSeg] * zoom - panY).clamp(0.0, size.height);
        final bot = ((segTops[sSeg] + segHeights[sSeg]) * zoom - panY).clamp(0.0, size.height);
        _drawBracket(canvas, startX, top + 2, bot - 2, _sectionStartPaint, true);
      }
    }

    // Draw boxes around already-played (green), current (cyan), and skipped (amber) notes.
    if (showPlayedNoteBoxes &&
        (matchedEventIndices.isNotEmpty || skippedEventIndices.isNotEmpty)) {
      for (final ev in timeline) {
        final isMatched = matchedEventIndices.contains(ev.index);
        final isSkipped = !isMatched && skippedEventIndices.contains(ev.index);
        if (!isMatched && !isSkipped) continue;

        final sIdx = ev.segmentIndex;
        if (sIdx < 0 || sIdx >= n) continue;
        final left = segLefts[sIdx] * zoom - scrollX;
        final width = segWidths[sIdx] * zoom;
        if (left > size.width || left + width < 0) continue;

        final top = segTops[sIdx] * zoom - panY;
        final height = segHeights[sIdx] * zoom;
        final seg = segments[sIdx];
        final sx = width / seg.cropWidth;
        final sy = height / seg.cropHeight;
        final isCurrent = activeEventIndex != null && ev.index == activeEventIndex;

        final strokePaint = isCurrent
            ? _currentStrokePaint
            : isMatched
                ? _playedStrokePaint
                : _skippedStrokePaint;

        canvas.save();
        canvas.clipRect(Rect.fromLTWH(left, top, width, height));
        for (final note in ev.notes) {
          final r = note.rect;
          final box = Rect.fromLTRB(
            left + (r.left - seg.leftX) * sx,
            top + (r.top - seg.cropTopY) * sy,
            left + (r.right - seg.leftX) * sx,
            top + (r.bottom - seg.cropTopY) * sy,
          ).inflate(2.5);
          final rrect = RRect.fromRectAndRadius(box, const Radius.circular(3));
          canvas.drawRRect(rrect, strokePaint);
        }
        canvas.restore();
      }
    }

    // Draw minimal, unobtrusive current-position hairline + tiny top/bottom edge ticks
    // and optional live detected-notes badge attached to the cursor.
    final showNotesBadge = showCursorDetectedNotes && detectedNotesLabel.isNotEmpty;
    if (showPlayheadCursor || showNotesBadge) {
      int? playheadSegIdx;
      double? playheadFracX;
      final pos = playheadPosition;
      if (pos != null && pos.segmentIndex >= 0 && pos.segmentIndex < n) {
        playheadSegIdx = pos.segmentIndex;
        playheadFracX = pos.fracX.clamp(0.0, 1.0);
      } else {
        final evIdx = activeEventIndex;
        if (evIdx != null && evIdx >= 0 && evIdx < timeline.length) {
          final ev = timeline[evIdx];
          if (ev.segmentIndex >= 0 && ev.segmentIndex < n) {
            playheadSegIdx = ev.segmentIndex;
            playheadFracX = ev.segmentFracX;
          }
        }
      }
      if (playheadSegIdx != null && playheadFracX != null) {
        final evScreenX =
            (segLefts[playheadSegIdx] + playheadFracX * segWidths[playheadSegIdx]) * zoom -
                scrollX;
        if (evScreenX >= -12 && evScreenX <= size.width + 12) {
          final top = segTops[playheadSegIdx] * zoom - panY;
          final bottom = top + segHeights[playheadSegIdx] * zoom;
          final canDragHandle = playheadPosition == null && activeEventIndex != null;
          final isDragging = canDragHandle && camera.isDraggingCursor;
          final handleCenterY =
              (top + 11.0).clamp(14.0, math.max(14.0, size.height - 14.0)).toDouble();
          if (showPlayheadCursor) {
            canvas.drawLine(
              Offset(evScreenX, top),
              Offset(evScreenX, bottom),
              isDragging ? _playheadDraggingHairlinePaint : _playheadHairlinePaint,
            );
            if (canDragHandle) {
              final handleRadius = isDragging ? 11.0 : 8.5;
              final center = Offset(evScreenX, handleCenterY);
              if (isDragging) {
                canvas.drawCircle(center, handleRadius + 5.0, _handleGlowPaint);
              }
              canvas.drawCircle(center, handleRadius, _handleFillPaint);
              canvas.drawCircle(center, handleRadius, _handleBorderPaint);
              const gripDx = 2.4;
              const gripHalfH = 3.6;
              canvas.drawLine(
                Offset(evScreenX - gripDx, handleCenterY - gripHalfH),
                Offset(evScreenX - gripDx, handleCenterY + gripHalfH),
                _handleGripPaint,
              );
              canvas.drawLine(
                Offset(evScreenX + gripDx, handleCenterY - gripHalfH),
                Offset(evScreenX + gripDx, handleCenterY + gripHalfH),
                _handleGripPaint,
              );
            } else {
              final topTick = Path()
                ..moveTo(evScreenX - 4, top)
                ..lineTo(evScreenX + 4, top)
                ..lineTo(evScreenX, top + 6)
                ..close();
              canvas.drawPath(topTick, _playheadTickPaint);
            }
            final botTick = Path()
              ..moveTo(evScreenX - 4, bottom)
              ..lineTo(evScreenX + 4, bottom)
              ..lineTo(evScreenX, bottom - 6)
              ..close();
            canvas.drawPath(botTick, _playheadTickPaint);
          }
          if (showNotesBadge) {
            final tp = TextPainter(
              text: TextSpan(
                text: detectedNotesLabel,
                style: const TextStyle(
                  color: Color(0xFF80F4FF),
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.3,
                ),
              ),
              textDirection: TextDirection.ltr,
              maxLines: 1,
            )..layout();
            const padH = 8.0;
            const padV = 4.0;
            final pillW = tp.width + padH * 2;
            final pillH = tp.height + padV * 2;
            final pillLeft = (evScreenX - pillW / 2)
                .clamp(8.0, math.max(8.0, size.width - pillW - 8.0))
                .toDouble();
            final preferredTop = (showPlayheadCursor && canDragHandle)
                ? handleCenterY + 14.0
                : top + 10.0;
            final pillTop = preferredTop
                .clamp(8.0, math.max(8.0, size.height - pillH - 8.0))
                .toDouble();
            final pillRect = Rect.fromLTWH(pillLeft, pillTop, pillW, pillH);
            final pillRRect = RRect.fromRectAndRadius(pillRect, const Radius.circular(10));
            canvas.drawRRect(pillRRect, _detectedPillFillPaint);
            canvas.drawRRect(pillRRect, _detectedPillBorderPaint);
            tp.paint(canvas, Offset(pillLeft + padH, pillTop + padV));
          }
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _HorizontalStaveStripPainter oldDelegate) {
    return !identical(oldDelegate.segments, segments) ||
        oldDelegate.activeEventIndex != activeEventIndex ||
        oldDelegate.playheadPosition != playheadPosition ||
        oldDelegate.showPlayedNoteBoxes != showPlayedNoteBoxes ||
        oldDelegate.showPlayheadCursor != showPlayheadCursor ||
        oldDelegate.showCursorDetectedNotes != showCursorDetectedNotes ||
        oldDelegate.detectedNotesLabel != detectedNotesLabel ||
        oldDelegate.matchedEventIndices.length != matchedEventIndices.length ||
        oldDelegate.skippedEventIndices.length != skippedEventIndices.length ||
        oldDelegate.activeSection != activeSection ||
        oldDelegate.pickingStartAnchor != pickingStartAnchor ||
        !identical(oldDelegate.segLefts, segLefts);
  }
}
