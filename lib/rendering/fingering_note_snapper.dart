import 'dart:math' as math;

import '../models/cmusic_models.dart';
import '../models/fingering_annotation.dart';

/// Result of snapping a fingering placement point to a nearby `.cmusic` notehead.
class FingeringSnapResult {
  final double normX;
  final double normY;
  final bool snapped;
  final CmusicNote? snappedNote;

  const FingeringSnapResult({
    required this.normX,
    required this.normY,
    required this.snapped,
    this.snappedNote,
  });
}

/// Gently snaps fingering taps/drags just above or below the nearest `.cmusic` notehead
/// while stacking vertically away from existing fingerings on chords.
class FingeringNoteSnapper {
  static FingeringSnapResult snap({
    required CmusicPage? page,
    required double normX,
    required double normY,
    required List<FingeringAnnotation> existingOnPage,
    String? ignoreAnnotationId,
    double sizeScale = 1.0,
  }) {
    final clampedX = normX.clamp(0.0, 1.0);
    final clampedY = normY.clamp(0.0, 1.0);
    if (page == null) {
      return FingeringSnapResult(normX: clampedX, normY: clampedY, snapped: false);
    }
    final notes = page.notes;
    if (notes == null || notes.isEmpty || page.width <= 0 || page.height <= 0) {
      return FingeringSnapResult(normX: clampedX, normY: clampedY, snapped: false);
    }

    final pageW = page.width.toDouble();
    final pageH = page.height.toDouble();
    final tapX = clampedX * pageW;
    final tapY = clampedY * pageH;

    // Search for the nearest notehead within a forgiving capture zone around the tap.
    CmusicNote? nearest;
    double bestScore = double.infinity;

    for (final note in notes) {
      final r = note.rect;
      if (r.isEmpty) continue;
      final cx = note.center.x;
      final cy = note.center.y;
      final maxDx = math.max(r.width * 3.0, pageW * 0.036);
      final maxDy = math.max(r.height * 5.2, pageH * 0.052);
      final dx = (tapX - cx).abs();
      final dy = (tapY - cy).abs();
      if (dx > maxDx || dy > maxDy) continue;

      // Weight horizontal alignment slightly more strongly than vertical distance so
      // tapping above/below a chord picks the column of notes directly beneath the finger.
      final normDx = dx / maxDx;
      final normDy = dy / maxDy;
      final score = normDx * normDx * 1.45 + normDy * normDy;
      if (score < bestScore) {
        bestScore = score;
        nearest = note;
      }
    }

    if (nearest == null) {
      return FingeringSnapResult(normX: clampedX, normY: clampedY, snapped: false);
    }

    final noteRect = nearest.rect;
    final placeAbove = tapY <= nearest.center.y;
    final baseClearance = math.max(noteRect.height * 0.9, pageW * 0.015 * sizeScale);
    final stackStep = math.max(noteRect.height * 1.25, pageW * 0.022 * sizeScale);
    final collideRadiusX = math.max(noteRect.width * 1.15, pageW * 0.016 * sizeScale);
    final collideRadiusY = math.max(noteRect.height * 1.05, pageW * 0.018 * sizeScale);

    final targetX = nearest.center.x.clamp(0.0, pageW);
    double targetY = placeAbove
        ? (noteRect.top - baseClearance)
        : (noteRect.bottom + baseClearance);

    // If another fingering already occupies this slot on the chord, stack outward cleanly.
    for (var attempt = 0; attempt < 5; attempt++) {
      var collided = false;
      for (final other in existingOnPage) {
        if (other.id == ignoreAnnotationId) continue;
        final ox = other.normX * pageW;
        final oy = other.normY * pageH;
        if ((ox - targetX).abs() < collideRadiusX &&
            (oy - targetY).abs() < collideRadiusY) {
          collided = true;
          break;
        }
      }
      if (!collided) break;
      targetY = placeAbove ? (targetY - stackStep) : (targetY + stackStep);
    }

    return FingeringSnapResult(
      normX: (targetX / pageW).clamp(0.0, 1.0),
      normY: (targetY / pageH).clamp(0.0, 1.0),
      snapped: true,
      snappedNote: nearest,
    );
  }
}
