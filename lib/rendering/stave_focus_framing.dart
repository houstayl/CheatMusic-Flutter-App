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

/// Deterministic top-half / bottom-half page state for vertical-scroll half-page turning.
///
/// As the musician reads down page `P`:
/// 1. Starts unsplit (`topPageIndex == bottomPageIndex == P`).
/// 2. Stepping forward (+1) — or reaching the lower half of page `P` during Mic Follow —
///    turns the **top half** of the screen ahead to page `P + 1` while keeping the
///    **bottom half** on page `P` (`topPageIndex == P + 1, bottomPageIndex == P`).
/// 3. Stepping forward again (+1) — or advancing into page `P + 1` during Mic Follow —
///    turns the **bottom half** to page `P + 1`, showing full page `P + 1` seamlessly.
class PageHalfTurnState {
  static const double lowerHalfTurnThreshold = 0.58;
  static const double upperHalfCompleteThreshold = 0.25;
  static const double backtrackResetThreshold = 0.35;

  final int topPageIndex;
  final int bottomPageIndex;

  const PageHalfTurnState({
    required this.topPageIndex,
    required this.bottomPageIndex,
  });

  const PageHalfTurnState.single(int pageIndex)
      : topPageIndex = pageIndex,
        bottomPageIndex = pageIndex;

  bool get isSplit => topPageIndex != bottomPageIndex;

  /// Choose a clean horizontal split fraction (`0..1`) for a page, snapping to the
  /// inter-stave gap closest to `0.50` within `[0.35, 0.65]` so a grand staff is
  /// never sliced in half between treble and bass clefs.
  static double splitFractionForStaves({
    required List<(double coreTopY, double coreBottomY)> staveVerticalBounds,
    required double pageHeight,
  }) {
    if (staveVerticalBounds.length < 2 || pageHeight <= 1.0) return 0.50;
    final sorted = List<(double, double)>.from(staveVerticalBounds)
      ..sort((a, b) => a.$1.compareTo(b.$1));
    double bestFrac = 0.50;
    double bestDist = double.infinity;
    for (var i = 0; i < sorted.length - 1; i++) {
      final gapY = (sorted[i].$2 + sorted[i + 1].$1) * 0.5;
      final frac = (gapY / pageHeight).clamp(0.0, 1.0);
      if (frac < 0.35 || frac > 0.65) continue;
      final dist = (frac - 0.50).abs();
      if (dist < bestDist) {
        bestDist = dist;
        bestFrac = frac;
      }
    }
    return bestDist.isFinite ? bestFrac : 0.50;
  }

  /// Advance the top/bottom page half-turn state based on the active Mic Follow event's
  /// page and vertical fraction [fracY] (`0.0` = top of page, `1.0` = bottom of page).
  /// Pass [splitFraction] from [splitFractionForStaves] so a stave still in the top half
  /// (e.g. on page 1 with a title) is never hidden prematurely.
  PageHalfTurnState advance({
    required int eventPageIndex,
    required double fracY,
    required int totalPages,
    double? splitFraction,
  }) {
    if (totalPages <= 0) return const PageHalfTurnState.single(0);
    final page = eventPageIndex.clamp(0, totalPages - 1);
    final f = fracY.clamp(0.0, 1.0);
    final hasNext = page + 1 < totalPages;
    final effectiveLowerThreshold = splitFraction != null
        ? math.max(lowerHalfTurnThreshold, splitFraction + 0.02)
        : lowerHalfTurnThreshold;
    final inLowerHalf = hasNext && f >= effectiveLowerThreshold;

    if (!isSplit) {
      final cur = bottomPageIndex;
      if (page == cur) {
        if (inLowerHalf) {
          return PageHalfTurnState(topPageIndex: page + 1, bottomPageIndex: page);
        }
        return PageHalfTurnState.single(page);
      }
      if (page == cur + 1) {
        if (f < upperHalfCompleteThreshold) {
          return PageHalfTurnState(topPageIndex: page, bottomPageIndex: cur);
        }
        if (inLowerHalf) {
          return PageHalfTurnState(topPageIndex: page + 1, bottomPageIndex: page);
        }
        return PageHalfTurnState.single(page);
      }
      if (inLowerHalf) {
        return PageHalfTurnState(topPageIndex: page + 1, bottomPageIndex: page);
      }
      return PageHalfTurnState.single(page);
    }

    // Currently split (typically topPageIndex == bottomPageIndex + 1).
    if (page == bottomPageIndex) {
      if (f < backtrackResetThreshold) {
        return PageHalfTurnState.single(page);
      }
      return this;
    }
    if (page == topPageIndex) {
      if (f < upperHalfCompleteThreshold) {
        return this;
      }
      if (inLowerHalf) {
        return PageHalfTurnState(topPageIndex: page + 1, bottomPageIndex: page);
      }
      return PageHalfTurnState.single(page);
    }
    if (inLowerHalf) {
      return PageHalfTurnState(topPageIndex: page + 1, bottomPageIndex: page);
    }
    return PageHalfTurnState.single(page);
  }

  /// Step the top/bottom half-page split manually forward (`delta > 0`) or backward (`delta < 0`).
  ///
  /// Forward (`+1`) cycle across pages `0..N-1`:
  /// `(0, 0) -> (1, 0) -> (1, 1) -> (2, 1) -> (2, 2) -> ... -> (N-1, N-1)`.
  /// Backward (`-1`) is the exact inverse.
  PageHalfTurnState step(int delta, {required int totalPages}) {
    if (totalPages <= 0) return const PageHalfTurnState.single(0);
    final maxIdx = totalPages - 1;
    var cur = PageHalfTurnState(
      topPageIndex: topPageIndex.clamp(0, maxIdx),
      bottomPageIndex: bottomPageIndex.clamp(0, maxIdx),
    );
    if (delta == 0 || totalPages == 1) return cur;

    final steps = delta.abs();
    final forward = delta > 0;
    for (var i = 0; i < steps; i++) {
      if (forward) {
        if (!cur.isSplit) {
          if (cur.topPageIndex < maxIdx) {
            cur = PageHalfTurnState(
              topPageIndex: cur.topPageIndex + 1,
              bottomPageIndex: cur.bottomPageIndex,
            );
          }
        } else if (cur.topPageIndex > cur.bottomPageIndex) {
          cur = PageHalfTurnState.single(cur.topPageIndex);
        } else {
          cur = PageHalfTurnState.single(cur.bottomPageIndex);
        }
      } else {
        if (!cur.isSplit) {
          if (cur.bottomPageIndex > 0) {
            cur = PageHalfTurnState(
              topPageIndex: cur.topPageIndex,
              bottomPageIndex: cur.bottomPageIndex - 1,
            );
          }
        } else if (cur.topPageIndex > cur.bottomPageIndex) {
          cur = PageHalfTurnState.single(cur.bottomPageIndex);
        } else {
          cur = PageHalfTurnState.single(cur.topPageIndex);
        }
      }
    }
    return cur;
  }

  @override
  bool operator ==(Object other) =>
      other is PageHalfTurnState &&
      other.topPageIndex == topPageIndex &&
      other.bottomPageIndex == bottomPageIndex;

  @override
  int get hashCode => Object.hash(topPageIndex, bottomPageIndex);

  @override
  String toString() => 'PageHalfTurnState(T=$topPageIndex, B=$bottomPageIndex)';
}
