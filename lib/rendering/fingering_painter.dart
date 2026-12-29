import 'dart:collection';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../models/fingering_annotation.dart';
import '../theme/app_colors.dart';

/// Shared engraving-style renderer for external fingering markings across all reader viewports.
///
/// Uses authentic italic-serif numerals with a contoured paper-matching stroke halo (instead
/// of a boxy pill) and a bounded LRU cache of laid-out [TextPainter]s so 60–120 FPS scrolling
/// stays crisp and allocation-free.
class FingeringOverlayRenderer {
  static const int _maxCacheEntries = 240;
  static const String engravingFontFamily = 'serif';
  static const List<String> engravingFontFallback = [
    'Georgia',
    'Times New Roman',
    'Noto Serif',
  ];

  static const Color lightPaperInk = Color(0xFF14171C);
  static const Color darkPaperInk = Color(0xFFF3F6FA);

  static final LinkedHashMap<String, TextPainter> _painterCache =
      LinkedHashMap<String, TextPainter>();
  static final Paint _ringStrokePaint = Paint()..style = PaintingStyle.stroke;
  static final Paint _ringFillPaint = Paint()..style = PaintingStyle.fill;
  static final Paint _tetherPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;

  /// Classic engraving ink color adapted automatically to light or dark sheet paper.
  static Color inkColorForPaper(Color paperColor) {
    return paperColor.computeLuminance() < 0.42 ? darkPaperInk : lightPaperInk;
  }

  static TextPainter _cachedFillPainter(String label, Color inkColor, double sizePx) {
    final qSize = (sizePx * 2.0).round() / 2.0; // 0.5 px buckets
    final key = 'f_${label}_${inkColor.toARGB32()}_$qSize';
    final existing = _painterCache.remove(key);
    if (existing != null) {
      _painterCache[key] = existing;
      return existing;
    }
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          fontFamily: engravingFontFamily,
          fontFamilyFallback: engravingFontFallback,
          fontStyle: FontStyle.italic,
          fontWeight: FontWeight.w700,
          color: inkColor,
          fontSize: qSize,
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    _putCached(key, tp);
    return tp;
  }

  static TextPainter _cachedHaloPainter(String label, Color haloColor, double sizePx) {
    final qSize = (sizePx * 2.0).round() / 2.0;
    final strokeW = (qSize * 0.25).clamp(2.2, 16.0);
    final key = 'h_${label}_${haloColor.toARGB32()}_$qSize';
    final existing = _painterCache.remove(key);
    if (existing != null) {
      _painterCache[key] = existing;
      return existing;
    }
    final haloPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeW
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..color = haloColor;
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          fontFamily: engravingFontFamily,
          fontFamilyFallback: engravingFontFallback,
          fontStyle: FontStyle.italic,
          fontWeight: FontWeight.w700,
          fontSize: qSize,
          height: 1.0,
          foreground: haloPaint,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    _putCached(key, tp);
    return tp;
  }

  static void _putCached(String key, TextPainter tp) {
    _painterCache[key] = tp;
    while (_painterCache.length > _maxCacheEntries) {
      final oldestKey = _painterCache.keys.first;
      _painterCache.remove(oldestKey)?.dispose();
    }
  }

  /// Paint a single engraved fingering marking centered at [screenCenter].
  static void paintFingering(
    Canvas canvas, {
    required Offset screenCenter,
    required FingeringAnnotation annotation,
    required double fontSize,
    double sizeScale = 1.0,
    Color paperColor = Colors.white,
    bool highlightEditable = false,
    bool isEraserMode = false,
    bool isDragging = false,
    Offset? dragAnchorScreen,
    double maxFontSize = 42.0,
    double borderStrokeWidth = 1.15,
  }) {
    final scaledSize = fontSize * sizeScale;
    final clampedSize = scaledSize.clamp(9.0, maxFontSize).toDouble();
    final inkColor = inkColorForPaper(paperColor);
    final haloColor = paperColor.withValues(alpha: 0.94);

    final haloTp = _cachedHaloPainter(annotation.label, haloColor, clampedSize);
    final fillTp = _cachedFillPainter(annotation.label, inkColor, clampedSize);

    // While dragging with finger lift, paint a crisp target tether down to the finger.
    if (isDragging && dragAnchorScreen != null) {
      _tetherPaint
        ..color = AppColors.accentCyan.withValues(alpha: 0.55)
        ..strokeWidth = borderStrokeWidth * 1.15;
      canvas.drawLine(dragAnchorScreen, screenCenter, _tetherPaint);
      _ringFillPaint.color = AppColors.accentCyan.withValues(alpha: 0.75);
      canvas.drawCircle(dragAnchorScreen, borderStrokeWidth * 2.4, _ringFillPaint);
    }

    if (highlightEditable || isDragging) {
      final radius = math.max(fillTp.width, fillTp.height) * 0.68;
      if (isDragging) {
        _ringFillPaint.color = AppColors.accentCyan.withValues(alpha: 0.16);
        canvas.drawCircle(screenCenter, radius * 1.12, _ringFillPaint);
        _ringStrokePaint
          ..color = AppColors.accentCyan
          ..strokeWidth = borderStrokeWidth * 1.6;
        canvas.drawCircle(screenCenter, radius * 1.12, _ringStrokePaint);
      } else if (isEraserMode) {
        _ringFillPaint.color = const Color(0x26EF5350);
        canvas.drawCircle(screenCenter, radius, _ringFillPaint);
        _ringStrokePaint
          ..color = const Color(0xCCEF5350)
          ..strokeWidth = borderStrokeWidth * 1.25;
        canvas.drawCircle(screenCenter, radius, _ringStrokePaint);
      } else {
        _ringFillPaint.color = AppColors.accentCyan.withValues(alpha: 0.08);
        canvas.drawCircle(screenCenter, radius, _ringFillPaint);
        _ringStrokePaint
          ..color = AppColors.accentCyan.withValues(alpha: 0.45)
          ..strokeWidth = borderStrokeWidth;
        canvas.drawCircle(screenCenter, radius, _ringStrokePaint);
      }
    }

    final paintOffset = Offset(
      screenCenter.dx - fillTp.width * 0.5,
      screenCenter.dy - fillTp.height * 0.5,
    );
    // Contoured paper halo keeps italic serif numerals razor-sharp over staff lines.
    haloTp.paint(canvas, paintOffset);
    fillTp.paint(canvas, paintOffset);
  }
}
