part of 'continuous_sheet_viewport.dart';

extension _ContinuousSheetViewportGestures on ContinuousSheetViewportState {
  static const double _fingeringDragLiftPx = 42.0;

  /// Map a viewport local point to `(pageIndex, normX, normY, pagePxW, pagePxH)`.
  (int, double, double, double, double)? _resolveFingeringPoint(Offset localPos) {
    if (_baseTops.isEmpty || _layoutViewport.isEmpty) return null;
    if (_camera.isPageHalfMode && _pageHalfState != null) {
      final topPage = _camera.topHalfPageIndex!;
      final botPage = _camera.bottomHalfPageIndex!;
      final splitRefPage = topPage != botPage ? botPage : topPage;
      final splitRect = ContinuousSheetViewportState.computePageFitRect(
        viewport: _layoutViewport,
        normCropRect: _normCropRects[splitRefPage],
        nativeWidth: _nativeWidths[splitRefPage],
        nativeHeight: _nativeHeights[splitRefPage],
      );
      final splitFrac = ContinuousSheetViewportState.splitFractionForPage(
        pageIndex: splitRefPage,
        segments: widget.segments,
        pageHeight: _nativeHeights[splitRefPage],
      );
      final splitY =
          (splitRect.top + splitRect.height * splitFrac).clamp(0.0, _layoutViewport.height);
      final targetPage = localPos.dy < splitY ? topPage : botPage;
      final fitRect = ContinuousSheetViewportState.computePageFitRect(
        viewport: _layoutViewport,
        normCropRect: _normCropRects[targetPage],
        nativeWidth: _nativeWidths[targetPage],
        nativeHeight: _nativeHeights[targetPage],
      );
      if (!fitRect.contains(localPos)) return null;
      final norm = _normCropRects[targetPage];
      final fx = ((localPos.dx - fitRect.left) / math.max(1.0, fitRect.width)).clamp(0.0, 1.0);
      final fy = ((localPos.dy - fitRect.top) / math.max(1.0, fitRect.height)).clamp(0.0, 1.0);
      final normX = (norm.left + fx * norm.width).clamp(0.0, 1.0);
      final normY = (norm.top + fy * norm.height).clamp(0.0, 1.0);
      final pagePxW = fitRect.width / math.max(1e-6, norm.width);
      final pagePxH = fitRect.height / math.max(1e-6, norm.height);
      return (targetPage, normX, normY, pagePxW, pagePxH);
    }
    if (_camera.isHalfPageSplit) {
      final onLeftHalf = localPos.dx < _layoutViewport.width * 0.5;
      final scrollY = onLeftHalf ? _camera.leftScrollY! : _camera.rightScrollY!;
      final hit = _screenToPageWithCamera(
        localPos,
        zoom: 1.0,
        scrollY: scrollY,
        panX: 0.0,
      );
      if (hit == null) return null;
      final (pageIdx, imgPos) = hit;
      final nw = _nativeWidths[pageIdx];
      final nh = _nativeHeights[pageIdx];
      final norm = _normCropRects[pageIdx];
      final pagePxW = _layoutViewport.width / math.max(1e-6, norm.width);
      final pagePxH = _baseHeights[pageIdx] / math.max(1e-6, norm.height);
      return (
        pageIdx,
        (imgPos.dx / math.max(1.0, nw)).clamp(0.0, 1.0),
        (imgPos.dy / math.max(1.0, nh)).clamp(0.0, 1.0),
        pagePxW,
        pagePxH,
      );
    }
    final hit = _screenToPage(localPos);
    if (hit == null) return null;
    final (pageIdx, imgPos, _) = hit;
    final nw = _nativeWidths[pageIdx];
    final nh = _nativeHeights[pageIdx];
    final norm = _normCropRects[pageIdx];
    final z = _camera.zoom;
    final pagePxW = (_layoutViewport.width * z) / math.max(1e-6, norm.width);
    final pagePxH = (_baseHeights[pageIdx] * z) / math.max(1e-6, norm.height);
    return (
      pageIdx,
      (imgPos.dx / math.max(1.0, nw)).clamp(0.0, 1.0),
      (imgPos.dy / math.max(1.0, nh)).clamp(0.0, 1.0),
      pagePxW,
      pagePxH,
    );
  }

  FingeringAnnotation? _hitTestFingeringAtScreenPos(Offset localPos, {double radiusPx = 24.0}) {
    if (!widget.showFingerings || widget.fingerings.isEmpty) return null;
    final resolved = _resolveFingeringPoint(localPos);
    if (resolved == null) return null;
    final (pageIdx, normX, normY, pagePxW, pagePxH) = resolved;
    final pageFins = _fingeringsByPage[pageIdx];
    if (pageFins == null || pageFins.isEmpty) return null;
    FingeringAnnotation? best;
    double bestDist = double.infinity;
    for (final f in pageFins) {
      final dx = (f.normX - normX) * pagePxW;
      final dy = (f.normY - normY) * pagePxH;
      final d = math.sqrt(dx * dx + dy * dy);
      if (d <= radiusPx && d < bestDist) {
        bestDist = d;
        best = f;
      }
    }
    return best;
  }

  void _onFingeringLongPressStart(LongPressStartDetails details) {
    if (widget.mode != ReaderMode.view ||
        !widget.isFingeringMode ||
        widget.onFingeringLongPressStart == null) {
      return;
    }
    final resolved = _resolveFingeringPoint(details.localPosition);
    if (resolved == null) return;
    final (pageIdx, normX, normY, pagePxW, pagePxH) = resolved;
    widget.onFingeringLongPressStart!(
      pageIdx,
      normX,
      normY,
      pagePxW,
      pagePxH,
      details.globalPosition,
    );
  }

  void _onTapUp(TapUpDetails details) {
    if (widget.mode == ReaderMode.view) {
      if (widget.isFingeringMode && widget.onFingeringTap != null) {
        final resolved = _resolveFingeringPoint(details.localPosition);
        if (resolved != null) {
          final (pageIdx, normX, normY, pagePxW, pagePxH) = resolved;
          widget.onFingeringTap!(pageIdx, normX, normY, pagePxW, pagePxH);
          return;
        }
      }
      if ((widget.pageHalfTurnActive || widget.staveFocusMode) && _layoutViewport.width > 0) {
        final x = details.localPosition.dx;
        if (x < _layoutViewport.width * 0.16) {
          if (widget.pageHalfTurnActive) {
            widget.onPageHalfStep?.call(-1);
          } else {
            widget.onStaveEdgeStep(-1);
          }
          return;
        }
        if (x > _layoutViewport.width * 0.84) {
          if (widget.pageHalfTurnActive) {
            widget.onPageHalfStep?.call(1);
          } else {
            widget.onStaveEdgeStep(1);
          }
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

  Offset _pageToScreenWithCamera(
    int pageIndex,
    Offset imgPt, {
    required double zoom,
    required double scrollY,
    required double panX,
  }) {
    final scaledW = _layoutViewport.width * zoom;
    final norm = _normCropRects[pageIndex];
    final nw = _nativeWidths[pageIndex];
    final nh = _nativeHeights[pageIndex];
    final fx = ((imgPt.dx / nw) - norm.left) / math.max(1e-6, norm.width);
    final fy = ((imgPt.dy / nh) - norm.top) / math.max(1e-6, norm.height);
    final sx = fx * scaledW - panX;
    final sy = (_baseTops[pageIndex] + fy * _baseHeights[pageIndex]) * zoom - scrollY;
    return Offset(sx, sy);
  }

  (int, Offset)? _screenToPageWithCamera(
    Offset screenPos, {
    required double zoom,
    required double scrollY,
    required double panX,
  }) {
    if (_baseTops.isEmpty || _layoutViewport.isEmpty) return null;
    final scaledW = _layoutViewport.width * zoom;
    final docY = (scrollY + screenPos.dy) / zoom;
    for (var i = 0; i < _baseTops.length; i++) {
      final top = _baseTops[i];
      final h = _baseHeights[i];
      if (docY >= top && docY <= top + h) {
        final norm = _normCropRects[i];
        final nativeW = _nativeWidths[i];
        final nativeH = _nativeHeights[i];
        final fracX = ((screenPos.dx + panX) / scaledW).clamp(0.0, 1.0);
        final fracY = ((docY - top) / math.max(1.0, h)).clamp(0.0, 1.0);
        return (
          i,
          Offset(
            (norm.left + fracX * norm.width) * nativeW,
            (norm.top + fracY * norm.height) * nativeH,
          ),
        );
      }
    }
    return null;
  }

  /// Return `(topPt, botPt)` of the active draggable Mic/MIDI playhead cursor in viewport space.
  (Offset, Offset)? _activeCursorScreenSpan() {
    if (widget.mode != ReaderMode.view ||
        !widget.showPlayheadCursor ||
        widget.activeEventIndex == null ||
        widget.timeline.isEmpty ||
        _baseTops.isEmpty ||
        _layoutViewport.isEmpty) {
      return null;
    }
    final evIdx = widget.activeEventIndex!;
    if (evIdx < 0 || evIdx >= widget.timeline.length) return null;
    final ev = widget.timeline[evIdx];
    final pIdx = ev.pageIndex;
    if (pIdx < 0 || pIdx >= _baseTops.length) return null;

    if (_camera.isPageHalfMode) {
      final topPage = _camera.topHalfPageIndex!;
      final botPage = _camera.bottomHalfPageIndex!;
      if (pIdx != topPage && pIdx != botPage) return null;
      final fitRect = ContinuousSheetViewportState.computePageFitRect(
        viewport: _layoutViewport,
        normCropRect: _normCropRects[pIdx],
        nativeWidth: _nativeWidths[pIdx],
        nativeHeight: _nativeHeights[pIdx],
      );
      double staveTopY;
      double staveBotY;
      if (ev.segmentIndex >= 0 && ev.segmentIndex < widget.segments.length) {
        final seg = widget.segments[ev.segmentIndex];
        staveTopY = seg.coreTopY;
        staveBotY = seg.coreBottomY;
      } else if (ev.notes.isNotEmpty) {
        final ys = ev.notes.map((n) => n.center.y);
        staveTopY = ys.reduce(math.min) - 40.0;
        staveBotY = ys.reduce(math.max) + 40.0;
      } else {
        staveTopY = 0.0;
        staveBotY = _nativeHeights[pIdx];
      }
      final norm = _normCropRects[pIdx];
      final nw = _nativeWidths[pIdx];
      final nh = _nativeHeights[pIdx];
      final fx = ((ev.nativeX / nw) - norm.left) / math.max(1e-6, norm.width);
      final fyTop = ((staveTopY / nh) - norm.top) / math.max(1e-6, norm.height);
      final fyBot = ((staveBotY / nh) - norm.top) / math.max(1e-6, norm.height);
      final sx = fitRect.left + fx * fitRect.width;
      final topPt = Offset(sx, fitRect.top + fyTop * fitRect.height);
      final botPt = Offset(sx, fitRect.top + fyBot * fitRect.height);
      if (topPage != botPage) {
        final splitRect = ContinuousSheetViewportState.computePageFitRect(
          viewport: _layoutViewport,
          normCropRect: _normCropRects[botPage],
          nativeWidth: _nativeWidths[botPage],
          nativeHeight: _nativeHeights[botPage],
        );
        final splitFrac = ContinuousSheetViewportState.splitFractionForPage(
          pageIndex: botPage,
          segments: widget.segments,
          pageHeight: _nativeHeights[botPage],
        );
        final splitY = (splitRect.top + splitRect.height * splitFrac)
            .clamp(0.0, _layoutViewport.height);
        final midY = (topPt.dy + botPt.dy) * 0.5;
        if (pIdx == topPage && midY > splitY) return null;
        if (pIdx == botPage && midY < splitY) return null;
      }
      return (topPt, botPt);
    }

    double zoom = _camera.zoom;
    double scrollY = _camera.scrollY;
    double panX = _camera.panX;
    if (_camera.isHalfPageSplit) {
      zoom = 1.0;
      panX = 0.0;
      if (ev.segmentIndex == _camera.leftHalfSegmentIndex) {
        scrollY = _camera.leftScrollY!;
      } else if (ev.segmentIndex == _camera.rightHalfSegmentIndex) {
        scrollY = _camera.rightScrollY!;
      } else {
        return null;
      }
    }

    double staveTopY;
    double staveBotY;
    if (ev.segmentIndex >= 0 && ev.segmentIndex < widget.segments.length) {
      final seg = widget.segments[ev.segmentIndex];
      staveTopY = seg.coreTopY;
      staveBotY = seg.coreBottomY;
    } else if (ev.notes.isNotEmpty) {
      final ys = ev.notes.map((n) => n.center.y);
      staveTopY = ys.reduce(math.min) - 40.0;
      staveBotY = ys.reduce(math.max) + 40.0;
    } else {
      staveTopY = 0.0;
      staveBotY = _nativeHeights[pIdx];
    }

    final topPt = _pageToScreenWithCamera(
      pIdx,
      Offset(ev.nativeX, staveTopY),
      zoom: zoom,
      scrollY: scrollY,
      panX: panX,
    );
    final botPt = _pageToScreenWithCamera(
      pIdx,
      Offset(ev.nativeX, staveBotY),
      zoom: zoom,
      scrollY: scrollY,
      panX: panX,
    );
    return (topPt, botPt);
  }

  bool _hitTestsCursor(Offset localPos) {
    final span = _activeCursorScreenSpan();
    if (span == null) return false;
    final (topPt, botPt) = span;
    return (localPos.dx - topPt.dx).abs() <= 28.0 &&
        localPos.dy >= topPt.dy - 32.0 &&
        localPos.dy <= botPt.dy + 28.0;
  }

  int? _findClosestEventAtScreenPos(Offset localPos) {
    final timeline = widget.timeline;
    if (timeline.isEmpty || _baseTops.isEmpty || _layoutViewport.isEmpty) return null;

    if (_camera.isPageHalfMode) {
      final topPage = _camera.topHalfPageIndex!;
      final botPage = _camera.bottomHalfPageIndex!;
      int targetPage = topPage;
      double? activeSplitY;
      bool isTopHalf = true;
      if (topPage != botPage) {
        final splitRect = ContinuousSheetViewportState.computePageFitRect(
          viewport: _layoutViewport,
          normCropRect: _normCropRects[botPage],
          nativeWidth: _nativeWidths[botPage],
          nativeHeight: _nativeHeights[botPage],
        );
        final splitFrac = ContinuousSheetViewportState.splitFractionForPage(
          pageIndex: botPage,
          segments: widget.segments,
          pageHeight: _nativeHeights[botPage],
        );
        activeSplitY = (splitRect.top + splitRect.height * splitFrac)
            .clamp(0.0, _layoutViewport.height);
        isTopHalf = localPos.dy < activeSplitY;
        targetPage = isTopHalf ? topPage : botPage;
      }
      final fitRect = ContinuousSheetViewportState.computePageFitRect(
        viewport: _layoutViewport,
        normCropRect: _normCropRects[targetPage],
        nativeWidth: _nativeWidths[targetPage],
        nativeHeight: _nativeHeights[targetPage],
      );
      final norm = _normCropRects[targetPage];
      final fx = ((localPos.dx - fitRect.left) / math.max(1.0, fitRect.width)).clamp(0.0, 1.0);
      final fy = ((localPos.dy - fitRect.top) / math.max(1.0, fitRect.height)).clamp(0.0, 1.0);
      final imgX = (norm.left + fx * norm.width) * _nativeWidths[targetPage];
      final imgY = (norm.top + fy * norm.height) * _nativeHeights[targetPage];
      final nh = _nativeHeights[targetPage];
      int? bestIdx;
      double bestScore = double.infinity;
      for (var i = 0; i < timeline.length; i++) {
        final ev = timeline[i];
        if (ev.pageIndex != targetPage) continue;
        double evY;
        if (ev.segmentIndex >= 0 && ev.segmentIndex < widget.segments.length) {
          final seg = widget.segments[ev.segmentIndex];
          evY = (seg.coreTopY + seg.coreBottomY) * 0.5;
        } else if (ev.notes.isNotEmpty) {
          evY = ev.notes.first.center.y;
        } else {
          evY = imgY;
        }
        if (activeSplitY != null) {
          final evFy = ((evY / math.max(1.0, nh)) - norm.top) / math.max(1e-6, norm.height);
          final evScreenY = fitRect.top + evFy * fitRect.height;
          if (isTopHalf && evScreenY > activeSplitY) continue;
          if (!isTopHalf && evScreenY < activeSplitY) continue;
        }
        final score = (ev.nativeX - imgX).abs() + (evY - imgY).abs() * 2.5;
        if (score < bestScore) {
          bestScore = score;
          bestIdx = i;
        }
      }
      return bestIdx;
    }

    if (_camera.isHalfPageSplit) {
      final onLeftHalf = localPos.dx < _layoutViewport.width * 0.5;
      final targetSeg = onLeftHalf ? _camera.leftHalfSegmentIndex : _camera.rightHalfSegmentIndex;
      final scrollY = onLeftHalf ? _camera.leftScrollY! : _camera.rightScrollY!;
      final hit = _screenToPageWithCamera(localPos, zoom: 1.0, scrollY: scrollY, panX: 0.0);
      if (hit == null || targetSeg == null) return null;
      final (_, imgPos) = hit;
      int? bestIdx;
      double bestDist = double.infinity;
      for (var i = 0; i < timeline.length; i++) {
        final ev = timeline[i];
        if (ev.segmentIndex != targetSeg) continue;
        final d = (ev.nativeX - imgPos.dx).abs();
        if (d < bestDist) {
          bestDist = d;
          bestIdx = i;
        }
      }
      return bestIdx;
    }

    final hit = _screenToPage(localPos);
    if (hit == null) return null;
    final (pageIdx, imgPos, _) = hit;
    int? bestIdx;
    double bestScore = double.infinity;
    for (var i = 0; i < timeline.length; i++) {
      final ev = timeline[i];
      if (ev.pageIndex != pageIdx) continue;
      double evY;
      if (ev.segmentIndex >= 0 && ev.segmentIndex < widget.segments.length) {
        final seg = widget.segments[ev.segmentIndex];
        evY = (seg.coreTopY + seg.coreBottomY) * 0.5;
      } else if (ev.notes.isNotEmpty) {
        evY = ev.notes.first.center.y;
      } else {
        evY = imgPos.dy;
      }
      final score = (ev.nativeX - imgPos.dx).abs() + (evY - imgPos.dy).abs() * 2.5;
      if (score < bestScore) {
        bestScore = score;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  void _onScaleStart(ScaleStartDetails details) {
    // 1. Check draggable existing fingering marking first when in Fingering Mode (non-eraser).
    final downPos = _lastPointerDownLocalPos;
    if (widget.mode == ReaderMode.view &&
        widget.isFingeringMode &&
        !widget.isFingeringEraserMode &&
        details.pointerCount == 1 &&
        widget.onFingeringDragUpdate != null) {
      final grabbed = (downPos != null ? _hitTestFingeringAtScreenPos(downPos) : null) ??
          _hitTestFingeringAtScreenPos(details.localFocalPoint);
      if (grabbed != null) {
        _stopAnimations();
        _setInteractionActive(true);
        _draggingFingeringId = grabbed.id;
        _isDraggingCursor = false;
        _pendingHalfPageFlick = false;
        _wasPinching = false;
        _camera.setDraggingFingering(grabbed.id, details.localFocalPoint);
        widget.onFingeringDragStart?.call(grabbed.id);
        final lifted = Offset(
          details.localFocalPoint.dx,
          details.localFocalPoint.dy - _fingeringDragLiftPx,
        );
        final resolved = _resolveFingeringPoint(lifted) ?? _resolveFingeringPoint(details.localFocalPoint);
        if (resolved != null) {
          widget.onFingeringDragUpdate!(grabbed.id, resolved.$1, resolved.$2, resolved.$3);
        }
        return;
      }
    }

    // 2. Check draggable Mic/MIDI playhead cursor line so dragging never cancels half-page split.
    if (widget.mode == ReaderMode.view &&
        details.pointerCount == 1 &&
        (widget.onManualScrollToEvent != null || widget.onCursorDragUpdate != null) &&
        ((downPos != null && _hitTestsCursor(downPos)) ||
            _hitTestsCursor(details.localFocalPoint))) {
      _stopAnimations();
      _setInteractionActive(true);
      _isDraggingCursor = true;
      _pendingHalfPageFlick = false;
      _wasPinching = false;
      final startIdx = widget.activeEventIndex;
      _lastDraggedEventIndex = startIdx;
      _camera.setDraggingCursor(true);
      if (startIdx != null) {
        widget.onCursorDragStart?.call(startIdx);
      }
      final targetIdx = _findClosestEventAtScreenPos(details.localFocalPoint);
      if (targetIdx != null && targetIdx != _lastDraggedEventIndex) {
        _lastDraggedEventIndex = targetIdx;
        if (widget.onCursorDragUpdate != null) {
          widget.onCursorDragUpdate!(targetIdx);
        } else {
          widget.onManualScrollToEvent?.call(targetIdx);
        }
      }
      return;
    }

    // 2. In Half-Page mode (stave left/right OR page top/bottom), keep the split intact
    //    during a 1-finger flick/swipe gesture ONLY when unzoomed (zoom <= 1.02) so users
    //    can still pan freely after pinching or double-tapping to zoom in.
    if (widget.mode == ReaderMode.view &&
        details.pointerCount == 1 &&
        _camera.zoom <= 1.02 &&
        ((widget.pageHalfTurnActive && _camera.isPageHalfMode) ||
            (widget.halfPageTurnActive && widget.staveFocusMode))) {
      _stopAnimations();
      _setInteractionActive(true);
      _isDraggingCursor = false;
      _camera.setDraggingCursor(false);
      _pendingHalfPageFlick = true;
      _halfPageDragStartFocal = details.localFocalPoint;
      _halfPageDragLastFocal = details.localFocalPoint;
      _wasPinching = false;
      return;
    }

    clearHalfPageSplit();
    _stopAnimations();
    _setInteractionActive(true);
    _isDraggingCursor = false;
    _pendingHalfPageFlick = false;
    _camera.setDraggingCursor(false);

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
    if (_draggingFingeringId != null) {
      final dragId = _draggingFingeringId!;
      if (details.pointerCount >= 2) {
        _draggingFingeringId = null;
        _camera.setDraggingFingering(null, null);
        widget.onFingeringDragCancel?.call(dragId);
        clearHalfPageSplit();
        _gestureStartZoom = _camera.zoom;
        _wasPinching = true;
        _pendingScrollSnap = false;
        _gestureDocAnchorX = (_camera.panX + details.localFocalPoint.dx) / _camera.zoom;
        _gestureDocAnchorY = (_camera.scrollY + details.localFocalPoint.dy) / _camera.zoom;
        return;
      }
      _camera.setDraggingFingering(dragId, details.localFocalPoint);
      final lifted = Offset(
        details.localFocalPoint.dx,
        details.localFocalPoint.dy - _fingeringDragLiftPx,
      );
      final resolved = _resolveFingeringPoint(lifted) ?? _resolveFingeringPoint(details.localFocalPoint);
      if (resolved != null) {
        widget.onFingeringDragUpdate?.call(dragId, resolved.$1, resolved.$2, resolved.$3);
      }
      return;
    }

    if (_isDraggingCursor) {
      if (details.pointerCount >= 2) {
        final finalIdx = _lastDraggedEventIndex ?? widget.activeEventIndex;
        _isDraggingCursor = false;
        _lastDraggedEventIndex = null;
        _camera.setDraggingCursor(false);
        if (finalIdx != null) {
          widget.onCursorDragEnd?.call(finalIdx);
        }
        clearHalfPageSplit();
        _gestureStartZoom = _camera.zoom;
        _wasPinching = true;
        _pendingScrollSnap = false;
        _gestureDocAnchorX = (_camera.panX + details.localFocalPoint.dx) / _camera.zoom;
        _gestureDocAnchorY = (_camera.scrollY + details.localFocalPoint.dy) / _camera.zoom;
        return;
      }
      final targetIdx = _findClosestEventAtScreenPos(details.localFocalPoint);
      if (targetIdx != null && targetIdx != _lastDraggedEventIndex) {
        _lastDraggedEventIndex = targetIdx;
        if (widget.onCursorDragUpdate != null) {
          widget.onCursorDragUpdate!(targetIdx);
        } else {
          widget.onManualScrollToEvent?.call(targetIdx);
        }
      }
      return;
    }

    if (_pendingHalfPageFlick) {
      if (details.pointerCount >= 2) {
        _pendingHalfPageFlick = false;
        _halfPageDragStartFocal = null;
        _halfPageDragLastFocal = null;
        final syncY = (_camera.isPageHalfMode && _baseTops.isNotEmpty)
            ? _baseTops[_reportedPage.clamp(0, _baseTops.length - 1)].clamp(0.0, _maxScrollY(1.0))
            : null;
        clearHalfPageSplit(syncScrollY: syncY);
        _gestureStartZoom = _camera.zoom;
        _wasPinching = true;
        _pendingScrollSnap = false;
        _gestureDocAnchorX = (_camera.panX + details.localFocalPoint.dx) / _camera.zoom;
        _gestureDocAnchorY = (_camera.scrollY + details.localFocalPoint.dy) / _camera.zoom;
        return;
      }
      _halfPageDragLastFocal = details.localFocalPoint;
      return;
    }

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
    final nextZoom = (_gestureStartZoom * details.scale).clamp(
      ContinuousSheetViewportState._minZoom,
      ContinuousSheetViewportState._maxZoom,
    );
    final nextPanX =
        (_gestureDocAnchorX * nextZoom - details.localFocalPoint.dx).clamp(0.0, _maxPanX(nextZoom));
    final nextScrollY =
        (_gestureDocAnchorY * nextZoom - details.localFocalPoint.dy).clamp(0.0, _maxScrollY(nextZoom));

    _camera.update(zoom: nextZoom, scrollY: nextScrollY, panX: nextPanX);
    _updateVisiblePageReport();
  }

  void _onScaleEnd(ScaleEndDetails details) {
    if (_draggingFingeringId != null) {
      final dragId = _draggingFingeringId!;
      _draggingFingeringId = null;
      _camera.setDraggingFingering(null, null);
      _setInteractionActive(false);
      if (details.pointerCount > 0) {
        widget.onFingeringDragCancel?.call(dragId);
      } else {
        widget.onFingeringDragEnd?.call(dragId);
      }
      return;
    }

    if (_isDraggingCursor) {
      final finalIdx = _lastDraggedEventIndex ?? widget.activeEventIndex;
      _isDraggingCursor = false;
      _lastDraggedEventIndex = null;
      _camera.setDraggingCursor(false);
      _setInteractionActive(false);
      if (finalIdx != null) {
        widget.onCursorDragEnd?.call(finalIdx);
      }
      return;
    }

    if (_pendingHalfPageFlick) {
      _pendingHalfPageFlick = false;
      final start = _halfPageDragStartFocal;
      final end = _halfPageDragLastFocal;
      _halfPageDragStartFocal = null;
      _halfPageDragLastFocal = null;
      _setInteractionActive(false);
      // If another finger is still down (transitioning into pinch-zoom), cancel without turning.
      if (details.pointerCount > 0) return;
      final vx = details.velocity.pixelsPerSecond.dx;
      final vy = details.velocity.pixelsPerSecond.dy;
      final dx = (start != null && end != null) ? (end.dx - start.dx) : 0.0;
      final dy = (start != null && end != null) ? (end.dy - start.dy) : 0.0;
      if (vy < -240 || dy < -48 || vx < -240 || dx < -60) {
        if (widget.pageHalfTurnActive) {
          widget.onPageHalfStep?.call(1);
        } else {
          widget.onStaveEdgeStep(1);
        }
      } else if (vy > 240 || dy > 48 || vx > 240 || dx > 60) {
        if (widget.pageHalfTurnActive) {
          widget.onPageHalfStep?.call(-1);
        } else {
          widget.onStaveEdgeStep(-1);
        }
      }
      return;
    }

    if (_isDrawingBox) {
      _isDrawingBox = false;
      final pIdx = _camera.drawPageIndex;
      final s = _camera.drawStartImg;
      final e = _camera.drawEndImg;
      final finger = _camera.drawFingerScreen;
      _camera.clearDraw();
      _setInteractionActive(false);
      // Adding a 2nd finger triggers ScaleGestureRecognizer reconfiguration with pointerCount > 0;
      // cancel the half-drawn box rather than committing it.
      if (details.pointerCount > 0) return;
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
      _setInteractionActive(false);
      return;
    }
    final vy = details.velocity.pixelsPerSecond.dy;
    if (widget.staveFocusMode) {
      // In Stave-Snap mode: no scroll inertia — snap immediately on finger lift.
      // A quick flick steps directly to the next/previous stave; a slow drag snaps to closest.
      _pendingScrollSnap = false;
      _setInteractionActive(false);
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
      _setInteractionActive(false);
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
    if (targetZoom > 1.02 && _camera.isPageHalfMode) {
      final syncY = _baseTops.isNotEmpty
          ? _baseTops[_reportedPage.clamp(0, _baseTops.length - 1)].clamp(0.0, _maxScrollY(1.0))
          : 0.0;
      clearHalfPageSplit(syncScrollY: syncY);
    }
    final targetPanX = (docX * targetZoom - tap.dx).clamp(0.0, _maxPanX(targetZoom));
    final targetScrollY = (docY * targetZoom - tap.dy).clamp(0.0, _maxScrollY(targetZoom));

    _runZoomAnimation(
      duration: const Duration(milliseconds: 220),
      onTick: (t) {
        _camera.update(
          zoom: ui.lerpDouble(startZoom, targetZoom, t)!,
          scrollY: ui.lerpDouble(startScrollY, targetScrollY, t)!,
          panX: ui.lerpDouble(startPanX, targetPanX, t)!,
        );
        _updateVisiblePageReport();
      },
    );
  }
}
