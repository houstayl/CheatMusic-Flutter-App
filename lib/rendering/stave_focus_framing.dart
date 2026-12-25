import 'dart:math' as math;

import '../models/cmusic_models.dart';
import 'barline_framing.dart';

/// A single focusable grand-staff / system area derived from a horizontal row of barlines.
class StaveFocusArea {
  final int pageIndex;
  final int rowIndex;
  final int rowsOnPage;
  final double centerY;
  final double topY;
  final double bottomY;
  final double leftX;
  final double rightX;
  final double pageWidth;
  final double pageHeight;

  const StaveFocusArea({
    required this.pageIndex,
    required this.rowIndex,
    required this.rowsOnPage,
    required this.centerY,
    required this.topY,
    required this.bottomY,
    required this.leftX,
    required this.rightX,
    required this.pageWidth,
    required this.pageHeight,
  });

  double get height => math.max(1.0, bottomY - topY);
  double get width => math.max(1.0, rightX - leftX);
}

class _BarlineRowCluster {
  final List<CmusicFeature> bars = [];
  double sumCenterY = 0;
  double minTop = double.infinity;
  double maxBottom = double.negativeInfinity;

  void add(CmusicFeature bar) {
    bars.add(bar);
    sumCenterY += bar.center.y;
    final r = bar.rect;
    if (r.top < minTop) minTop = r.top;
    if (r.bottom > maxBottom) maxBottom = r.bottom;
  }

  double get meanCenterY => sumCenterY / bars.length;
  double get spanHeight => math.max(1.0, maxBottom - minTop);
}

/// Breaks each `.cmusic` page into focusable grand-staff rows using the center
/// coordinates of each horizontal row of barlines.
class StaveFocusFraming {
  /// Extract ordered top-to-bottom focus areas for a single [page].
  static List<StaveFocusArea> extractForPage(
    CmusicPage page, {
    double? imageWidth,
    double? imageHeight,
  }) {
    final w = imageWidth ?? (page.width > 0 ? page.width.toDouble() : 1654.0);
    final h = imageHeight ?? (page.height > 0 ? page.height.toDouble() : 2339.0);
    final hBounds = MusicHorizontalBounds.fromPage(page, imageWidth: w, imageHeight: h);

    final rawBars = page.barlines;
    if (rawBars == null || rawBars.isEmpty) {
      return [
        StaveFocusArea(
          pageIndex: page.index,
          rowIndex: 0,
          rowsOnPage: 1,
          centerY: h / 2.0,
          topY: 0,
          bottomY: h,
          leftX: hBounds.left,
          rightX: hBounds.right,
          pageWidth: w,
          pageHeight: h,
        ),
      ];
    }

    // Compute median barline height to set a scale-adaptive vertical clustering tolerance.
    final heights = rawBars.map((b) => b.height).where((v) => v > 1.0).toList()..sort();
    final medianBarH = heights.isNotEmpty ? heights[heights.length ~/ 2] : h * 0.12;
    final yTolerance = math.max(20.0, medianBarH * 0.55);

    final sortedBars = List<CmusicFeature>.from(rawBars)
      ..sort((a, b) => a.center.y.compareTo(b.center.y));

    final clusters = <_BarlineRowCluster>[];
    for (final bar in sortedBars) {
      final r = bar.rect;
      _BarlineRowCluster? match;
      for (final cluster in clusters) {
        final overlapsVertically = r.top <= cluster.maxBottom && r.bottom >= cluster.minTop;
        final closeCenter = (bar.center.y - cluster.meanCenterY).abs() <= yTolerance;
        if (overlapsVertically || closeCenter) {
          match = cluster;
          break;
        }
      }
      if (match != null) {
        match.add(bar);
      } else {
        clusters.add(_BarlineRowCluster()..add(bar));
      }
    }

    // Filter out tiny stray outlier marks if real rows exist.
    final validClusters = clusters.where((c) => c.spanHeight >= medianBarH * 0.35).toList();
    final rows = validClusters.isNotEmpty ? validClusters : clusters;
    rows.sort((a, b) => a.meanCenterY.compareTo(b.meanCenterY));

    final count = rows.length;
    final edgePad = math.max(24.0, medianBarH * 0.32);
    final result = <StaveFocusArea>[];

    for (var i = 0; i < count; i++) {
      final row = rows[i];
      final topY = i == 0
          ? (row.minTop - edgePad).clamp(0.0, h)
          : ((rows[i - 1].maxBottom + row.minTop) / 2.0).clamp(0.0, h);
      final bottomY = i == count - 1
          ? (row.maxBottom + edgePad).clamp(0.0, h)
          : ((row.maxBottom + rows[i + 1].minTop) / 2.0).clamp(0.0, h);

      result.add(
        StaveFocusArea(
          pageIndex: page.index,
          rowIndex: i,
          rowsOnPage: count,
          centerY: row.meanCenterY.clamp(0.0, h),
          topY: math.min(topY, row.minTop),
          bottomY: math.max(bottomY, row.maxBottom),
          leftX: hBounds.left,
          rightX: hBounds.right,
          pageWidth: w,
          pageHeight: h,
        ),
      );
    }

    return result;
  }

  /// Extract all focusable stave rows across every page in [doc], in reading order.
  static List<StaveFocusArea> extractAll(CmusicDocument doc) {
    final all = <StaveFocusArea>[];
    for (var i = 0; i < doc.pages.length; i++) {
      final page = doc.pages[i];
      final w = page.width > 0 ? page.width.toDouble() : null;
      final h = page.height > 0 ? page.height.toDouble() : null;
      final pageAreas = extractForPage(page, imageWidth: w, imageHeight: h);
      for (final a in pageAreas) {
        all.add(
          StaveFocusArea(
            pageIndex: i,
            rowIndex: a.rowIndex,
            rowsOnPage: a.rowsOnPage,
            centerY: a.centerY,
            topY: a.topY,
            bottomY: a.bottomY,
            leftX: a.leftX,
            rightX: a.rightX,
            pageWidth: a.pageWidth,
            pageHeight: a.pageHeight,
          ),
        );
      }
    }
    return all;
  }

  /// Find the closest [StaveFocusArea] index for a given [pageIndex] and native [pageY].
  static int findClosestIndex(
    List<StaveFocusArea> areas,
    int pageIndex,
    double pageY,
  ) {
    if (areas.isEmpty) return 0;
    int bestIdx = 0;
    double bestDist = double.infinity;
    for (var i = 0; i < areas.length; i++) {
      final a = areas[i];
      if (a.pageIndex != pageIndex) continue;
      final d = (a.centerY - pageY).abs();
      if (d < bestDist) {
        bestDist = d;
        bestIdx = i;
      }
    }
    if (bestDist.isFinite) return bestIdx;
    final firstOnPage = areas.indexWhere((a) => a.pageIndex >= pageIndex);
    return firstOnPage >= 0 ? firstOnPage : areas.length - 1;
  }
}

/// Deterministic left-half / right-half stave state for landscape Stave-Snap half-page turning.
///
/// As the musician plays across stave `S`:
/// 1. Starts unsplit (`leftStaveIndex == rightStaveIndex == S`).
/// 2. When the cursor nears the end of stave `S` (`fracX >= nearEndThreshold`, or at the end
///    of a short stave past `0.55`), turns the **left half** of the page to stave `S + 1`
///    while keeping the right half on stave `S`.
/// 3. Once the cursor moves onto stave `S + 1` and approaches the middle
///    (`fracX >= approachingMiddleThreshold`), turns the **right half** of the page to `S + 1`.
class HalfPageTurnState {
  static const double nearEndThreshold = 0.72;
  static const double approachingMiddleThreshold = 0.36;
  static const double backtrackResetThreshold = 0.45;

  final int leftStaveIndex;
  final int rightStaveIndex;

  const HalfPageTurnState({
    required this.leftStaveIndex,
    required this.rightStaveIndex,
  });

  const HalfPageTurnState.single(int staveIndex)
      : leftStaveIndex = staveIndex,
        rightStaveIndex = staveIndex;

  bool get isSplit => leftStaveIndex != rightStaveIndex;

  /// Advance the half-page split based on the active Mic Follow event's stave and horizontal
  /// position [fracX] (`0.0` = left edge, `0.5` = middle, `1.0` = right edge).
  HalfPageTurnState advance({
    required int eventStaveIndex,
    required double fracX,
    required int totalStaves,
    int remainingEventsOnStave = 99,
  }) {
    if (totalStaves <= 0) return const HalfPageTurnState.single(0);
    final seg = eventStaveIndex.clamp(0, totalStaves - 1);
    final f = fracX.clamp(0.0, 1.0);
    final hasNext = seg + 1 < totalStaves;
    final nearEnd = hasNext &&
        (f >= nearEndThreshold || (remainingEventsOnStave <= 1 && f >= 0.55));

    if (!isSplit) {
      final cur = rightStaveIndex;
      if (seg == cur) {
        if (nearEnd) {
          return HalfPageTurnState(leftStaveIndex: seg + 1, rightStaveIndex: seg);
        }
        return HalfPageTurnState.single(seg);
      }
      if (seg == cur + 1) {
        if (f < approachingMiddleThreshold) {
          return HalfPageTurnState(leftStaveIndex: seg, rightStaveIndex: cur);
        }
        if (nearEnd) {
          return HalfPageTurnState(leftStaveIndex: seg + 1, rightStaveIndex: seg);
        }
        return HalfPageTurnState.single(seg);
      }
      if (nearEnd) {
        return HalfPageTurnState(leftStaveIndex: seg + 1, rightStaveIndex: seg);
      }
      return HalfPageTurnState.single(seg);
    }

    // Currently split (typically leftStaveIndex == rightStaveIndex + 1).
    if (seg == rightStaveIndex) {
      if (f < backtrackResetThreshold) {
        return HalfPageTurnState.single(seg);
      }
      return this;
    }
    if (seg == leftStaveIndex) {
      if (f < approachingMiddleThreshold) {
        return this;
      }
      // Approaching the middle of the new stave -> turn the right half to match!
      if (nearEnd) {
        return HalfPageTurnState(leftStaveIndex: seg + 1, rightStaveIndex: seg);
      }
      return HalfPageTurnState.single(seg);
    }
    // Jumped to a different stave altogether -> resync cleanly.
    if (nearEnd) {
      return HalfPageTurnState(leftStaveIndex: seg + 1, rightStaveIndex: seg);
    }
    return HalfPageTurnState.single(seg);
  }

  /// Step the half-page split manually forward (`delta > 0`) or backward (`delta < 0`).
  ///
  /// Forward (`+1`) cycle across staves `0..N-1`:
  /// `(0, 0) -> (1, 0) -> (1, 1) -> (2, 1) -> (2, 2) -> ... -> (N-1, N-1)`.
  /// Backward (`-1`) is the exact inverse:
  /// `(2, 2) -> (2, 1) -> (1, 1) -> (1, 0) -> (0, 0)`.
  HalfPageTurnState step(int delta, {required int totalStaves}) {
    if (totalStaves <= 0) return const HalfPageTurnState.single(0);
    final maxIdx = totalStaves - 1;
    var cur = HalfPageTurnState(
      leftStaveIndex: leftStaveIndex.clamp(0, maxIdx),
      rightStaveIndex: rightStaveIndex.clamp(0, maxIdx),
    );
    if (delta == 0 || totalStaves == 1) return cur;

    final steps = delta.abs();
    final forward = delta > 0;
    for (var i = 0; i < steps; i++) {
      if (forward) {
        if (!cur.isSplit) {
          if (cur.leftStaveIndex < maxIdx) {
            cur = HalfPageTurnState(
              leftStaveIndex: cur.leftStaveIndex + 1,
              rightStaveIndex: cur.rightStaveIndex,
            );
          }
        } else if (cur.leftStaveIndex > cur.rightStaveIndex) {
          cur = HalfPageTurnState.single(cur.leftStaveIndex);
        } else {
          cur = HalfPageTurnState.single(cur.rightStaveIndex);
        }
      } else {
        if (!cur.isSplit) {
          if (cur.rightStaveIndex > 0) {
            cur = HalfPageTurnState(
              leftStaveIndex: cur.leftStaveIndex,
              rightStaveIndex: cur.rightStaveIndex - 1,
            );
          }
        } else if (cur.leftStaveIndex > cur.rightStaveIndex) {
          cur = HalfPageTurnState.single(cur.rightStaveIndex);
        } else {
          cur = HalfPageTurnState.single(cur.leftStaveIndex);
        }
      }
    }
    return cur;
  }

  @override
  bool operator ==(Object other) =>
      other is HalfPageTurnState &&
      other.leftStaveIndex == leftStaveIndex &&
      other.rightStaveIndex == rightStaveIndex;

  @override
  int get hashCode => Object.hash(leftStaveIndex, rightStaveIndex);

  @override
  String toString() => 'HalfPageTurnState(L=$leftStaveIndex, R=$rightStaveIndex)';
}
