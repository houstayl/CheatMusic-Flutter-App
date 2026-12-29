part of 'continuous_sheet_viewport.dart';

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
  final Rect? _selectedRectSnapshot;
  final Offset? _selectedCenterSnapshot;
  final List<StaveStripSegment> segments;
  final List<ScoreBeatEvent> timeline;
  final Map<int, List<StaveStripSegment>> segmentsByPage;
  final Map<int, List<ScoreBeatEvent>> timelineByPage;
  final Map<int, List<FingeringAnnotation>> fingeringsByPage;
  final int? activeEventIndex;
  final bool showPlayedNoteBoxes;
  final bool showPlayheadCursor;
  final bool showCursorDetectedNotes;
  final String detectedNotesLabel;
  final Set<int> matchedEventIndices;
  final Set<int> skippedEventIndices;
  final ui.Image? Function(int pageIndex) imageForPage;
  final void Function(int pageIndex) requestPage;
  final HandIsolationMode handIsolationMode;
  final List<FingeringAnnotation> fingerings;
  final bool showFingerings;
  final bool isFingeringMode;
  final bool isFingeringEraserMode;
  final double fingeringSizeScale;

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
  static final Paint _playheadDraggingHairlinePaint = Paint()
    ..color = const Color(0xE600E5FF)
    ..strokeWidth = 2.4;
  static final Paint _playheadTickPaint = Paint()..color = const Color(0xD900E5FF);
  static final Paint _detectedPillFillPaint = Paint()..color = const Color(0xD8111722);
  static final Paint _detectedPillBorderPaint = Paint()
    ..color = const Color(0xCC00E5FF)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.25;
  static final Paint _halfTurnShadowPaint = Paint()
    ..color = const Color(0x38000000)
    ..strokeWidth = 3.5;
  static final Paint _halfTurnDividerPaint = Paint()
    ..color = const Color(0x9900E5FF)
    ..strokeWidth = 1.6;
  static final Paint _handDimPaint = Paint()..color = const Color(0x46101520);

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
    required this.segmentsByPage,
    required this.timelineByPage,
    required this.fingeringsByPage,
    required this.activeEventIndex,
    required this.showPlayedNoteBoxes,
    required this.showPlayheadCursor,
    required this.showCursorDetectedNotes,
    required this.detectedNotesLabel,
    required this.matchedEventIndices,
    required this.skippedEventIndices,
    required this.imageForPage,
    required this.requestPage,
    required this.handIsolationMode,
    required this.fingerings,
    required this.showFingerings,
    required this.isFingeringMode,
    this.isFingeringEraserMode = false,
    this.fingeringSizeScale = 1.0,
  })  : _selectedRectSnapshot = selectedFeature?.rect,
        _selectedCenterSnapshot = selectedFeature?.center.toOffset(),
        super(repaint: Listenable.merge([camera, imageVersion]));

  /// Map a native page-image point to viewport screen coordinates for a given camera transform.
  Offset _pageToScreen(
    int i,
    Offset imgPt,
    Size viewport, {
    double? zoomOverride,
    double? scrollYOverride,
    double? panXOverride,
  }) {
    final z = zoomOverride ?? camera.zoom;
    final sy0 = scrollYOverride ?? camera.scrollY;
    final px0 = panXOverride ?? camera.panX;
    final scaledW = viewport.width * z;
    final norm = normCropRects[i];
    final nw = nativeWidths[i];
    final nh = nativeHeights[i];
    final fx = ((imgPt.dx / nw) - norm.left) / math.max(1e-6, norm.width);
    final fy = ((imgPt.dy / nh) - norm.top) / math.max(1e-6, norm.height);
    final sx = fx * scaledW - px0;
    final sy = (baseTops[i] + fy * baseHeights[i]) * z - sy0;
    return Offset(sx, sy);
  }

  Rect _pageRectToScreen(
    int i,
    Rect r,
    Size viewport, {
    double? zoomOverride,
    double? scrollYOverride,
    double? panXOverride,
  }) {
    final tl = _pageToScreen(
      i,
      r.topLeft,
      viewport,
      zoomOverride: zoomOverride,
      scrollYOverride: scrollYOverride,
      panXOverride: panXOverride,
    );
    final br = _pageToScreen(
      i,
      r.bottomRight,
      viewport,
      zoomOverride: zoomOverride,
      scrollYOverride: scrollYOverride,
      panXOverride: panXOverride,
    );
    return Rect.fromPoints(tl, br);
  }

  /// Paint pages, note boxes, playhead cursor, and optional Edit/Add overlays at `(zoom, scrollY, panX)`.
  /// Returns the screen top-anchor point of the active playhead cursor if drawn in this view.
  Offset? _paintSheetView(
    Canvas canvas,
    Size size, {
    required double zoom,
    required double scrollY,
    required double panX,
    int? restrictActiveCursorSegment,
    bool drawEditAndAddOverlays = true,
  }) {
    final n = baseTops.length;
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

    Offset? activeCursorTopPt;
    final showNotesBadge = showCursorDetectedNotes && detectedNotesLabel.isNotEmpty;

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

      // Dim inactive grand-staff halves when Hand Isolation is active.
      if (handIsolationMode != HandIsolationMode.both) {
        final pageSegs = segmentsByPage[i];
        if (pageSegs != null) {
          for (final seg in pageSegs) {
            if (seg.grandStaffSplitY == null) continue;
            final splitY = seg.grandStaffSplitY!;
            final nativeRect = handIsolationMode == HandIsolationMode.rightHand
                ? Rect.fromLTRB(seg.leftX, splitY, seg.rightX, seg.coreBottomY)
                : Rect.fromLTRB(seg.leftX, seg.coreTopY, seg.rightX, splitY);
            final sr = _pageRectToScreen(
              i,
              nativeRect,
              size,
              zoomOverride: zoom,
              scrollYOverride: scrollY,
              panXOverride: panX,
            );
            canvas.drawRect(sr, _handDimPaint);
          }
        }
      }

      // Draw external fingering markings on page i.
      if (showFingerings) {
        final pageFins = fingeringsByPage[i];
        if (pageFins != null && pageFins.isNotEmpty) {
          final nw = nativeWidths[i];
          final nh = nativeHeights[i];
          final fontSize = (scaledWidth * 0.022).clamp(11.0, 26.0);
          for (final f in pageFins) {
            final pt = _pageToScreen(
              i,
              Offset(f.normX * nw, f.normY * nh),
              size,
              zoomOverride: zoom,
              scrollYOverride: scrollY,
              panXOverride: panX,
            );
            if (pt.dy < -30 ||
                pt.dy > size.height + 30 ||
                pt.dx < -30 ||
                pt.dx > size.width + 30) {
              continue;
            }
            final isDragging = camera.draggingFingeringId == f.id;
            FingeringOverlayRenderer.paintFingering(
              canvas,
              screenCenter: pt,
              annotation: f,
              fontSize: fontSize,
              sizeScale: fingeringSizeScale,
              highlightEditable: isFingeringMode,
              isEraserMode: isFingeringEraserMode,
              isDragging: isDragging,
              dragAnchorScreen: isDragging ? camera.draggingFingeringFingerLocal : null,
            );
          }
        }
      }

      // Draw Mic Follow played/skipped/active note boxes when enabled
      if (showPlayedNoteBoxes && activeEventIndex != null) {
        final pageEvents = timelineByPage[i];
        if (pageEvents != null && pageEvents.isNotEmpty) {
          final viewportRect = Offset.zero & size;
          for (final ev in pageEvents) {
            if (ev.notes.isEmpty) continue;
            final eIdx = ev.index;
            final isCurrent = eIdx == activeEventIndex;
            final isMatched = matchedEventIndices.contains(eIdx);
            final isSkipped = skippedEventIndices.contains(eIdx);
            if (!isCurrent && !isMatched && !isSkipped) continue;
            if (isCurrent &&
                restrictActiveCursorSegment != null &&
                ev.segmentIndex != restrictActiveCursorSegment) {
              continue;
            }
            final paint = isCurrent
                ? _currentStrokePaint
                : (isMatched ? _playedStrokePaint : _skippedStrokePaint);
            for (final note in ev.notes) {
              final sr = _pageRectToScreen(
                i,
                note.rect,
                size,
                zoomOverride: zoom,
                scrollYOverride: scrollY,
                panXOverride: panX,
              ).inflate(2.0);
              if (!sr.overlaps(viewportRect)) continue;
              canvas.drawRRect(
                RRect.fromRectAndRadius(sr, const Radius.circular(3.0)),
                paint,
              );
            }
          }
        }
      }

      // Draw Mic Follow vertical playhead cursor on the active stave
      if ((showPlayheadCursor || showNotesBadge) &&
          activeEventIndex != null &&
          activeEventIndex! >= 0 &&
          activeEventIndex! < timeline.length) {
        final ev = timeline[activeEventIndex!];
        final matchesSplitHalf =
            restrictActiveCursorSegment == null || ev.segmentIndex == restrictActiveCursorSegment;
        if (ev.pageIndex == i && matchesSplitHalf) {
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
          final topPt = _pageToScreen(
            i,
            Offset(ev.nativeX, staveTopY),
            size,
            zoomOverride: zoom,
            scrollYOverride: scrollY,
            panXOverride: panX,
          );
          final botPt = _pageToScreen(
            i,
            Offset(ev.nativeX, staveBotY),
            size,
            zoomOverride: zoom,
            scrollYOverride: scrollY,
            panXOverride: panX,
          );
          activeCursorTopPt = topPt;
          if (showPlayheadCursor) {
            final isDragging = camera.isDraggingCursor;
            canvas.drawLine(
              topPt,
              botPt,
              isDragging ? _playheadDraggingHairlinePaint : _playheadHairlinePaint,
            );
            final topTri = Path()
              ..moveTo(topPt.dx - 5.0, topPt.dy)
              ..lineTo(topPt.dx + 5.0, topPt.dy)
              ..lineTo(topPt.dx, topPt.dy + 6.5)
              ..close();
            canvas.drawPath(topTri, _playheadTickPaint);
            final botTri = Path()
              ..moveTo(botPt.dx - 5.0, botPt.dy)
              ..lineTo(botPt.dx + 5.0, botPt.dy)
              ..lineTo(botPt.dx, botPt.dy - 6.5)
              ..close();
            canvas.drawPath(botTri, _playheadTickPaint);
          }
        }
      }

      if (!drawEditAndAddOverlays) continue;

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

    return activeCursorTopPt;
  }

  void _paintDetectedNotesBadge(Canvas canvas, Size size, Offset topPt) {
    final tp = TextPainter(
      text: TextSpan(
        text: detectedNotesLabel,
        style: const TextStyle(
          color: Color(0xFF80F4FF),
          fontSize: 12.0,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.3,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    );
    try {
      tp.layout();
      const padH = 8.0;
      const padV = 3.5;
      final pillW = tp.width + padH * 2;
      final pillH = tp.height + padV * 2;
      final pillLeft = (topPt.dx - pillW / 2)
          .clamp(8.0, math.max(8.0, size.width - pillW - 8.0))
          .toDouble();
      final preferredTop = topPt.dy - pillH - (showPlayheadCursor ? 18.0 : 6.0);
      final pillTop =
          (preferredTop < 8.0 ? topPt.dy + (showPlayheadCursor ? 14.0 : 10.0) : preferredTop)
              .clamp(8.0, math.max(8.0, size.height - pillH - 8.0))
              .toDouble();
      final pillRect = Rect.fromLTWH(pillLeft, pillTop, pillW, pillH);
      final pillRRect = RRect.fromRectAndRadius(pillRect, const Radius.circular(10));
      canvas.drawRRect(pillRRect, _detectedPillFillPaint);
      canvas.drawRRect(pillRRect, _detectedPillBorderPaint);
      tp.paint(canvas, Offset(pillLeft + padH, pillTop + padV));
    } finally {
      tp.dispose();
    }
  }

  /// Paint a single page fitted cleanly into [size] (used for top/bottom half-page turning).
  /// Returns the screen top-anchor point of the active playhead cursor if drawn on this page.
  Offset? _paintSingleFittedPage(
    Canvas canvas,
    Size size,
    int pageIndex, {
    double opacity = 1.0,
    bool drawOverlays = true,
  }) {
    if (pageIndex < 0 || pageIndex >= baseTops.length) return null;
    final norm = normCropRects[pageIndex];
    final nw = nativeWidths[pageIndex];
    final nh = nativeHeights[pageIndex];
    final dst = ContinuousSheetViewportState.computePageFitRect(
      viewport: size,
      normCropRect: norm,
      nativeWidth: nw,
      nativeHeight: nh,
    );

    final img = imageForPage(pageIndex);
    if (img == null) {
      if (opacity >= 0.999) {
        canvas.drawRect(dst, _placeholderPaint);
      }
      requestPage(pageIndex);
    } else {
      final iw = img.width.toDouble();
      final ih = img.height.toDouble();
      final src = Rect.fromLTRB(norm.left * iw, norm.top * ih, norm.right * iw, norm.bottom * ih);
      if (opacity >= 0.999) {
        canvas.drawImageRect(img, src, dst, _imgPaint);
      } else {
        final fadePaint = Paint()
          ..filterQuality = FilterQuality.low
          ..color = Color.fromRGBO(255, 255, 255, opacity.clamp(0.0, 1.0));
        canvas.drawImageRect(img, src, dst, fadePaint);
      }
    }

    if (!drawOverlays) return null;

    Offset mapNative(Offset pt) {
      final fx = ((pt.dx / nw) - norm.left) / math.max(1e-6, norm.width);
      final fy = ((pt.dy / nh) - norm.top) / math.max(1e-6, norm.height);
      return Offset(dst.left + fx * dst.width, dst.top + fy * dst.height);
    }

    if (handIsolationMode != HandIsolationMode.both) {
      final pageSegs = segmentsByPage[pageIndex];
      if (pageSegs != null) {
        for (final seg in pageSegs) {
          if (seg.grandStaffSplitY == null) continue;
          final splitY = seg.grandStaffSplitY!;
          final tl = mapNative(
            Offset(
              seg.leftX,
              handIsolationMode == HandIsolationMode.rightHand ? splitY : seg.coreTopY,
            ),
          );
          final br = mapNative(
            Offset(
              seg.rightX,
              handIsolationMode == HandIsolationMode.rightHand ? seg.coreBottomY : splitY,
            ),
          );
          canvas.drawRect(Rect.fromPoints(tl, br), _handDimPaint);
        }
      }
    }

    if (showFingerings) {
      final pageFins = fingeringsByPage[pageIndex];
      if (pageFins != null && pageFins.isNotEmpty) {
        final fontSize = (dst.width * 0.022).clamp(10.5, 24.0);
        for (final f in pageFins) {
          final pt = mapNative(Offset(f.normX * nw, f.normY * nh));
          final isDragging = camera.draggingFingeringId == f.id;
          FingeringOverlayRenderer.paintFingering(
            canvas,
            screenCenter: pt,
            annotation: f,
            fontSize: fontSize,
            sizeScale: fingeringSizeScale,
            highlightEditable: isFingeringMode,
            isEraserMode: isFingeringEraserMode,
            isDragging: isDragging,
            dragAnchorScreen: isDragging ? camera.draggingFingeringFingerLocal : null,
          );
        }
      }
    }

    if (showPlayedNoteBoxes && activeEventIndex != null) {
      final pageEvents = timelineByPage[pageIndex];
      if (pageEvents != null && pageEvents.isNotEmpty) {
        for (final ev in pageEvents) {
          if (ev.notes.isEmpty) continue;
          final eIdx = ev.index;
          final isCurrent = eIdx == activeEventIndex;
          final isMatched = matchedEventIndices.contains(eIdx);
          final isSkipped = skippedEventIndices.contains(eIdx);
          if (!isCurrent && !isMatched && !isSkipped) continue;
          final paint = isCurrent
              ? _currentStrokePaint
              : (isMatched ? _playedStrokePaint : _skippedStrokePaint);
          for (final note in ev.notes) {
            final sr = Rect.fromPoints(
              mapNative(note.rect.topLeft),
              mapNative(note.rect.bottomRight),
            ).inflate(2.0);
            canvas.drawRRect(
              RRect.fromRectAndRadius(sr, const Radius.circular(3.0)),
              paint,
            );
          }
        }
      }
    }

    Offset? activeCursorTopPt;
    final showNotesBadge = showCursorDetectedNotes && detectedNotesLabel.isNotEmpty;
    if ((showPlayheadCursor || showNotesBadge) &&
        activeEventIndex != null &&
        activeEventIndex! >= 0 &&
        activeEventIndex! < timeline.length) {
      final ev = timeline[activeEventIndex!];
      if (ev.pageIndex == pageIndex) {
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
          staveBotY = nh;
        }
        final topPt = mapNative(Offset(ev.nativeX, staveTopY));
        final botPt = mapNative(Offset(ev.nativeX, staveBotY));
        activeCursorTopPt = topPt;
        if (showPlayheadCursor) {
          final isDragging = camera.isDraggingCursor;
          canvas.drawLine(
            topPt,
            botPt,
            isDragging ? _playheadDraggingHairlinePaint : _playheadHairlinePaint,
          );
          final topTri = Path()
            ..moveTo(topPt.dx - 5.0, topPt.dy)
            ..lineTo(topPt.dx + 5.0, topPt.dy)
            ..lineTo(topPt.dx, topPt.dy + 6.5)
            ..close();
          canvas.drawPath(topTri, _playheadTickPaint);
          final botTri = Path()
            ..moveTo(botPt.dx - 5.0, botPt.dy)
            ..lineTo(botPt.dx + 5.0, botPt.dy)
            ..lineTo(botPt.dx, botPt.dy - 6.5)
            ..close();
          canvas.drawPath(botTri, _playheadTickPaint);
        }
      }
    }
    return activeCursorTopPt;
  }

  /// Paint top/bottom half-page turning view, with clean inter-stave horizontal split seam
  /// and crisp crossfade on whichever half just turned.
  Offset? _paintPageHalfView(Canvas canvas, Size size) {
    final topPage = camera.topHalfPageIndex!;
    final botPage = camera.bottomHalfPageIndex!;
    final prevTop = camera.prevTopHalfPageIndex;
    final prevBot = camera.prevBottomHalfPageIndex;
    final t = camera.pageHalfTransitionT;
    final isAnimating = t < 0.999 &&
        ((prevTop != null && prevTop != topPage) || (prevBot != null && prevBot != botPage));

    if (topPage == botPage && !isAnimating) {
      return _paintSingleFittedPage(canvas, size, topPage);
    }

    final splitRefPage = topPage != botPage ? botPage : (prevBot ?? botPage);
    final splitRect = ContinuousSheetViewportState.computePageFitRect(
      viewport: size,
      normCropRect: normCropRects[splitRefPage],
      nativeWidth: nativeWidths[splitRefPage],
      nativeHeight: nativeHeights[splitRefPage],
    );
    final splitFrac = ContinuousSheetViewportState.splitFractionForPage(
      pageIndex: splitRefPage,
      segments: segments,
      pageHeight: nativeHeights[splitRefPage],
    );
    final splitY = (splitRect.top + splitRect.height * splitFrac).clamp(0.0, size.height);

    // Top half: upcoming page (or current page when completing a turn)
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0.0, 0.0, size.width, splitY));
    if (isAnimating && prevTop != null && prevTop != topPage) {
      _paintSingleFittedPage(canvas, size, prevTop, drawOverlays: false);
    }
    final topCursorPt = _paintSingleFittedPage(
      canvas,
      size,
      topPage,
      opacity: (isAnimating && prevTop != null && prevTop != topPage) ? t : 1.0,
    );
    canvas.restore();

    // Bottom half: current page held steady while the player finishes reading it
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0.0, splitY, size.width, math.max(0.0, size.height - splitY)));
    if (isAnimating && prevBot != null && prevBot != botPage) {
      _paintSingleFittedPage(canvas, size, prevBot, drawOverlays: false);
    }
    final botCursorPt = _paintSingleFittedPage(
      canvas,
      size,
      botPage,
      opacity: (isAnimating && prevBot != null && prevBot != botPage) ? t : 1.0,
    );
    canvas.restore();

    // Crisp horizontal split seam whenever the top and bottom halves show different pages
    if (topPage != botPage) {
      final topRect = ContinuousSheetViewportState.computePageFitRect(
        viewport: size,
        normCropRect: normCropRects[topPage],
        nativeWidth: nativeWidths[topPage],
        nativeHeight: nativeHeights[topPage],
      );
      final lineLeft = math.min(topRect.left, splitRect.left);
      final lineRight = math.max(topRect.right, splitRect.right);
      canvas.drawLine(Offset(lineLeft, splitY), Offset(lineRight, splitY), _halfTurnShadowPaint);
      canvas.drawLine(Offset(lineLeft, splitY), Offset(lineRight, splitY), _halfTurnDividerPaint);
    }

    // Only expose a cursor badge anchor if the cursor actually lies inside its unclipped half.
    final visibleTopCursor =
        (topCursorPt != null && (topPage == botPage || topCursorPt.dy <= splitY))
            ? topCursorPt
            : null;
    final visibleBotCursor =
        (botCursorPt != null && (topPage == botPage || botCursorPt.dy >= splitY - 12.0))
            ? botCursorPt
            : null;
    return visibleTopCursor ?? visibleBotCursor;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final n = baseTops.length;
    if (n == 0 || size.isEmpty) return;

    Offset? activeCursorTopPt;
    if (camera.isPageHalfMode) {
      activeCursorTopPt = _paintPageHalfView(canvas, size);
    } else if (camera.isHalfPageSplit) {
      final midX = size.width * 0.5;
      // Left half: turned ahead to the next stave
      canvas.save();
      canvas.clipRect(Rect.fromLTWH(0.0, 0.0, midX, size.height));
      final leftCursorPt = _paintSheetView(
        canvas,
        size,
        zoom: 1.0,
        scrollY: camera.leftScrollY!,
        panX: 0.0,
        restrictActiveCursorSegment: camera.leftHalfSegmentIndex,
        drawEditAndAddOverlays: false,
      );
      canvas.restore();

      // Right half: holding the current stave until cursor approaches the middle
      canvas.save();
      canvas.clipRect(Rect.fromLTWH(midX, 0.0, size.width - midX, size.height));
      final rightCursorPt = _paintSheetView(
        canvas,
        size,
        zoom: 1.0,
        scrollY: camera.rightScrollY!,
        panX: 0.0,
        restrictActiveCursorSegment: camera.rightHalfSegmentIndex,
        drawEditAndAddOverlays: false,
      );
      canvas.restore();

      // Crisp, lightweight center split seam so the half-page turn boundary is immediately clear
      canvas.drawLine(Offset(midX, 0.0), Offset(midX, size.height), _halfTurnShadowPaint);
      canvas.drawLine(Offset(midX, 0.0), Offset(midX, size.height), _halfTurnDividerPaint);

      activeCursorTopPt = leftCursorPt ?? rightCursorPt;
    } else {
      activeCursorTopPt = _paintSheetView(
        canvas,
        size,
        zoom: camera.zoom,
        scrollY: camera.scrollY,
        panX: camera.panX,
      );
    }

    if (activeCursorTopPt != null && showCursorDetectedNotes && detectedNotesLabel.isNotEmpty) {
      _paintDetectedNotesBadge(canvas, size, activeCursorTopPt);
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
    if (pageIndex < 0 ||
        pageIndex >= nativeWidths.length ||
        pageIndex >= nativeHeights.length ||
        pageIndex >= normCropRects.length) {
      return;
    }
    final img = imageForPage(pageIndex);
    if (img == null) return;

    final maxAllowedRadius = math.min(viewport.width, viewport.height) * 0.38;
    if (maxAllowedRadius < 12.0) return;
    final radius = math.min(62.0, maxAllowedRadius);
    const loupeZoom = 3.0;
    final margin = math.min(
      10.0,
      math.max(0.0, (math.min(viewport.width, viewport.height) - radius * 2) * 0.5),
    );
    final minX = radius + margin;
    final maxX = math.max(minX, viewport.width - radius - margin);
    final minY = radius + margin;
    final maxY = math.max(minY, viewport.height - radius - margin);

    // Float above the fingertip; if too close to top edge, place below finger.
    double cx = fingerScreen.dx.clamp(minX, maxX).toDouble();
    double cy = fingerScreen.dy - (radius + 33.0);
    if (cy < minY) {
      cy = (fingerScreen.dy + (radius + 33.0)).clamp(minY, maxY).toDouble();
    } else if (cy > maxY) {
      cy = maxY;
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
        oldDelegate._selectedRectSnapshot != _selectedRectSnapshot ||
        oldDelegate._selectedCenterSnapshot != _selectedCenterSnapshot ||
        oldDelegate.activeEventIndex != activeEventIndex ||
        oldDelegate.showPlayedNoteBoxes != showPlayedNoteBoxes ||
        oldDelegate.showPlayheadCursor != showPlayheadCursor ||
        oldDelegate.showCursorDetectedNotes != showCursorDetectedNotes ||
        oldDelegate.detectedNotesLabel != detectedNotesLabel ||
        !setEquals(oldDelegate.matchedEventIndices, matchedEventIndices) ||
        !setEquals(oldDelegate.skippedEventIndices, skippedEventIndices) ||
        !identical(oldDelegate.segments, segments) ||
        !identical(oldDelegate.timeline, timeline) ||
        oldDelegate.handIsolationMode != handIsolationMode ||
        !identical(oldDelegate.fingerings, fingerings) ||
        oldDelegate.showFingerings != showFingerings ||
        oldDelegate.isFingeringMode != isFingeringMode ||
        oldDelegate.isFingeringEraserMode != isFingeringEraserMode ||
        oldDelegate.fingeringSizeScale != fingeringSizeScale;
  }
}

