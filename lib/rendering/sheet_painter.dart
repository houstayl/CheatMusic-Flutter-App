import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../models/cmusic_models.dart';
import '../models/color_schemes.dart';

/// GPU-accelerated CheatMusic page renderer and offscreen page baker.
///
/// Mirrors the desktop `RenderingMixin` rules:
/// - Tints black ink inside notes & accidentals using `BlendMode.screen` so white
///   sheet music paper stays pure white and antialiased edges stay crisp.
/// - Applies directional half-box shading for note accidentals:
///   - `sharp`: top half
///   - `flat`: bottom half
///   - `double_flat`: left half
///   - `double_sharp`: right half
/// - For hollow notes (`half`, `whole`) with a non-natural accidental, also fills
///   the interior oval on that directional half.
class SheetMusicPainter extends CustomPainter {
  final ui.Image pageImage;
  final CmusicPage pageData;
  final ColorSchemePreset colorScheme;
  final bool colorsEnabled;
  final CmusicFeature? selectedFeature;
  final bool showEditGuides;
  final Rect? _selectedRectSnapshot;
  final Offset? _selectedCenterSnapshot;

  SheetMusicPainter({
    required this.pageImage,
    required this.pageData,
    required this.colorScheme,
    required this.colorsEnabled,
    this.selectedFeature,
    this.showEditGuides = false,
  })  : _selectedRectSnapshot = selectedFeature?.rect,
        _selectedCenterSnapshot = selectedFeature?.center.toOffset();

  /// Compute the directional shading rect matching desktop `fill_in_feature_without_writing`.
  static Rect directionalRect(CmusicFeature feature) {
    final full = feature.rect;
    final acc = feature.accidental.toLowerCase();
    final cx = feature.center.x.clamp(full.left, full.right);
    final cy = feature.center.y.clamp(full.top, full.bottom);
    switch (acc) {
      case 'flat':
        return Rect.fromLTRB(full.left, cy, full.right, full.bottom);
      case 'sharp':
        return Rect.fromLTRB(full.left, full.top, full.right, cy);
      case 'double_flat':
        return Rect.fromLTRB(full.left, full.top, cx, full.bottom);
      case 'double_sharp':
        return Rect.fromLTRB(cx, full.top, full.right, full.bottom);
      default:
        return full;
    }
  }

  /// Paint the colored CheatMusic overlays onto [canvas] in native image pixel coordinates.
  ///
  /// Pass [isolateLayer] = `false` when already drawing into an isolated offscreen
  /// `PictureRecorder` (e.g. [bakeColoredPage]) to avoid a redundant ~14 MB GPU render target.
  static void paintColoredPageOnCanvas(
    Canvas canvas,
    ui.Image pageImage,
    CmusicPage pageData,
    ColorSchemePreset colorScheme, {
    bool isolateLayer = true,
  }) {
    final srcW = pageImage.width.toDouble();
    final srcH = pageImage.height.toDouble();
    final nativeW = pageData.width > 0 ? pageData.width.toDouble() : srcW;
    final nativeH = pageData.height > 0 ? pageData.height.toDouble() : srcH;
    final fullNativeRect = Rect.fromLTWH(0, 0, nativeW, nativeH);
    final imgPaint = Paint()..filterQuality = FilterQuality.medium;

    // Isolate page + screen-blended overlays so BlendMode.screen blends strictly
    // against the white/black page image (not any dark background behind it).
    if (isolateLayer) {
      canvas.saveLayer(fullNativeRect, Paint());
    }
    if ((srcW - nativeW).abs() > 0.5 || (srcH - nativeH).abs() > 0.5) {
      canvas.drawImageRect(
        pageImage,
        Rect.fromLTWH(0, 0, srcW, srcH),
        fullNativeRect,
        imgPaint,
      );
    } else {
      canvas.drawImage(pageImage, Offset.zero, imgPaint);
    }

    final screenPaint = Paint()..blendMode = BlendMode.screen;
    final hollowFillPaint = Paint()..style = PaintingStyle.fill;

    // 1. Accidentals (colored by their assigned letter).
    final accidentals = pageData.accidentals;
    if (accidentals != null) {
      for (final acc in accidentals) {
        if (acc.letter.isEmpty) continue;
        screenPaint.color = colorScheme.colorForLetter(acc.letter);
        final r = acc.rect;
        if (!r.isEmpty) {
          canvas.drawRect(r, screenPaint);
        }
      }
    }

    // 2. Notes (with directional shading + hollow interior fill for half/whole notes).
    final notes = pageData.notes;
    if (notes != null) {
      for (final note in notes) {
        if (note.letter.isEmpty) continue;
        final color = colorScheme.colorForLetter(note.letter);
        final dirRect = directionalRect(note);
        if (dirRect.isEmpty) continue;

        screenPaint.color = color;
        canvas.drawRect(dirRect, screenPaint);

        final acc = note.accidental.toLowerCase();
        if (note.isHollow && acc.isNotEmpty && acc != 'natural') {
          final full = note.rect;
          final insetX = math.max(1.5, full.width * 0.16);
          final insetY = math.max(1.5, full.height * 0.18);
          if (full.width > insetX * 2 + 1 && full.height > insetY * 2 + 1) {
            final innerOval = Rect.fromLTRB(
              full.left + insetX,
              full.top + insetY,
              full.right - insetX,
              full.bottom - insetY,
            );
            hollowFillPaint.color = color;
            canvas.save();
            canvas.clipRect(dirRect);
            canvas.drawOval(innerOval, hollowFillPaint);
            canvas.restore();
          }
        }
      }
    }

    if (isolateLayer) {
      canvas.restore();
    }
  }

  /// Pre-composite a colored page ONCE into a flat GPU [ui.Image] texture.
  /// Caps texture width at [maxWidth] (default 1600px) to keep GPU bake time & VRAM
  /// tiny on mobile phones while remaining razor-sharp even when zoomed in.
  static Future<ui.Image> bakeColoredPage(
    ui.Image baseImage,
    CmusicPage pageData,
    ColorSchemePreset colorScheme, {
    int maxWidth = 1400,
  }) async {
    final nativeW = pageData.width > 0 ? pageData.width : baseImage.width;
    final nativeH = pageData.height > 0 ? pageData.height : baseImage.height;
    final scale = nativeW > maxWidth ? maxWidth / nativeW : 1.0;
    final outW = math.max(1, (nativeW * scale).round());
    final outH = math.max(1, (nativeH * scale).round());

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()));
    if (scale != 1.0) {
      canvas.scale(scale, scale);
    }
    paintColoredPageOnCanvas(
      canvas,
      baseImage,
      pageData,
      colorScheme,
      isolateLayer: false,
    );
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(outW, outH);
    } finally {
      picture.dispose();
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final imgW = pageImage.width.toDouble();
    final imgH = pageImage.height.toDouble();
    if (imgW <= 0 || imgH <= 0 || size.isEmpty) return;

    final scaleX = size.width / imgW;
    final scaleY = size.height / imgH;

    canvas.save();
    canvas.scale(scaleX, scaleY);

    if (!colorsEnabled) {
      canvas.drawImage(pageImage, Offset.zero, Paint()..filterQuality = FilterQuality.medium);
    } else {
      paintColoredPageOnCanvas(canvas, pageImage, pageData, colorScheme);
    }

    if (selectedFeature != null && showEditGuides) {
      _paintSelectionOverlay(canvas, selectedFeature!, scaleX, scaleY);
    }

    canvas.restore();
  }

  static void _paintSelectionOverlay(
    Canvas canvas,
    CmusicFeature feature,
    double scaleX,
    double scaleY,
  ) {
    final selRect = feature.rect;
    final invScale = 1.0 / math.max(0.01, math.min(scaleX, scaleY));
    final stroke = Paint()
      ..color = const Color(0xFF00E5FF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5 * invScale;
    canvas.drawRect(selRect.inflate(2.0 * invScale), stroke);

    final c = feature.center.toOffset();
    final crossLen = 8.0 * invScale;
    final crossPaint = Paint()
      ..color = const Color(0xFFFF4081)
      ..strokeWidth = 2.0 * invScale;
    canvas.drawLine(Offset(c.dx - crossLen, c.dy), Offset(c.dx + crossLen, c.dy), crossPaint);
    canvas.drawLine(Offset(c.dx, c.dy - crossLen), Offset(c.dx, c.dy + crossLen), crossPaint);
  }

  @override
  bool shouldRepaint(covariant SheetMusicPainter oldDelegate) {
    return oldDelegate.pageImage != pageImage ||
        oldDelegate.pageData != pageData ||
        oldDelegate.colorScheme.id != colorScheme.id ||
        !mapEquals(oldDelegate.colorScheme.colors, colorScheme.colors) ||
        oldDelegate.colorsEnabled != colorsEnabled ||
        oldDelegate.selectedFeature != selectedFeature ||
        oldDelegate._selectedRectSnapshot != _selectedRectSnapshot ||
        oldDelegate._selectedCenterSnapshot != _selectedCenterSnapshot ||
        oldDelegate.showEditGuides != showEditGuides;
  }
}

/// Ultra-fast 1-quad painter for pre-baked GPU page images (with optional horizontal auto-center crop).
class PrebakedSheetPainter extends CustomPainter {
  final ui.Image image;
  final Rect sourceRect;

  PrebakedSheetPainter({
    required this.image,
    required this.sourceRect,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || sourceRect.isEmpty) return;
    final dst = Offset.zero & size;
    final paint = Paint()..filterQuality = FilterQuality.low;
    canvas.drawImageRect(image, sourceRect, dst, paint);
  }

  @override
  bool shouldRepaint(covariant PrebakedSheetPainter oldDelegate) {
    return oldDelegate.image != image || oldDelegate.sourceRect != sourceRect;
  }
}
