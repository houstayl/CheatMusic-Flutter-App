import 'dart:math' as math;

import '../models/cmusic_models.dart';

/// Horizontal ink bounds of music content on a page, derived from barlines, clefs, and notes.
class MusicHorizontalBounds {
  final double left;
  final double right;
  final double pageWidth;
  final double pageHeight;
  final bool isTight;

  const MusicHorizontalBounds({
    required this.left,
    required this.right,
    required this.pageWidth,
    required this.pageHeight,
    required this.isTight,
  });

  double get contentWidth => math.max(1.0, right - left);
  double get centerX => (left + right) / 2.0;

  /// Compute horizontal bounds for [page] using barlines, clefs, and notes.
  /// Adds [paddingFraction] of page width on each side so edge symbols aren't clipped.
  static MusicHorizontalBounds fromPage(
    CmusicPage page, {
    double? imageWidth,
    double? imageHeight,
    double paddingFraction = 0.025,
  }) {
    final w = imageWidth ?? (page.width > 0 ? page.width.toDouble() : 1.0);
    final h = imageHeight ?? (page.height > 0 ? page.height.toDouble() : 1.0);
    if (w <= 1.0) {
      return MusicHorizontalBounds(
        left: 0,
        right: w,
        pageWidth: w,
        pageHeight: h,
        isTight: false,
      );
    }

    double minX = double.infinity;
    double maxX = double.negativeInfinity;

    void includeFeatures(List<CmusicFeature>? items) {
      if (items == null) return;
      for (final f in items) {
        final r = f.rect;
        if (r.left < minX) minX = r.left;
        if (r.right > maxX) maxX = r.right;
      }
    }

    // Primary anchors: barlines, clefs, notes, and accidentals.
    includeFeatures(page.barlines);
    includeFeatures(page.trebleClefs);
    includeFeatures(page.bassClefs);
    includeFeatures(page.notes);
    includeFeatures(page.accidentals);

    if (!minX.isFinite || !maxX.isFinite || (maxX - minX) < w * 0.20) {
      return MusicHorizontalBounds(
        left: 0,
        right: w,
        pageWidth: w,
        pageHeight: h,
        isTight: false,
      );
    }

    final pad = w * paddingFraction;
    final clampedLeft = (minX - pad).clamp(0.0, w);
    final clampedRight = (maxX + pad).clamp(0.0, w);

    if (clampedRight - clampedLeft < w * 0.25) {
      return MusicHorizontalBounds(
        left: 0,
        right: w,
        pageWidth: w,
        pageHeight: h,
        isTight: false,
      );
    }

    return MusicHorizontalBounds(
      left: clampedLeft,
      right: clampedRight,
      pageWidth: w,
      pageHeight: h,
      isTight: true,
    );
  }
}
