import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../rendering/fingering_painter.dart';
import '../theme/app_colors.dart';

/// Ergonomic radial quick-picker shown on long-press in Fingering Mode.
///
/// Arranges `1`–`5` in an upper arc (flipping downward near the top edge) so the user's
/// hand never covers the choices. Supports both press-slide-release flicking and
/// tap-to-pick after lifting.
class FingeringRadialPicker extends StatelessWidget {
  static const List<String> digits = ['1', '2', '3', '4', '5'];
  static const String eraseChoiceId = 'erase';

  static const double ringRadius = 68.0;
  static const double buttonDiameter = 42.0;
  static const double deadZoneRadius = 22.0;

  // Ergonomic fan angles in degrees (-170° .. -10° above fingertip).
  static const List<double> _upperAnglesDeg = [-170.0, -130.0, -90.0, -50.0, -10.0];
  static const List<double> _lowerAnglesDeg = [170.0, 130.0, 90.0, 50.0, 10.0];

  final Offset anchor;
  final Size viewportSize;
  final String activeFinger;
  final bool showErase;
  final String? highlightedChoice;
  final ValueChanged<String> onSelectFinger;
  final VoidCallback? onErase;
  final VoidCallback onDismiss;

  const FingeringRadialPicker({
    super.key,
    required this.anchor,
    required this.viewportSize,
    required this.activeFinger,
    required this.showErase,
    required this.highlightedChoice,
    required this.onSelectFinger,
    this.onErase,
    required this.onDismiss,
  });

  /// Compute the clamped radial hub center and whether the 1–5 arc should open downward.
  static ({Offset center, bool flipDown}) resolveLayout(Offset anchor, Size viewportSize) {
    const padX = ringRadius + buttonDiameter * 0.5 + 12.0;
    const topThreshold = ringRadius + buttonDiameter * 0.5 + 24.0;
    final flipDown = anchor.dy < topThreshold;
    final minY = flipDown ? 54.0 : topThreshold;
    final maxY = math.max(minY, viewportSize.height - (flipDown ? topThreshold : 72.0));
    final cx = anchor.dx.clamp(padX, math.max(padX, viewportSize.width - padX)).toDouble();
    final cy = anchor.dy.clamp(minY, maxY).toDouble();
    return (center: Offset(cx, cy), flipDown: flipDown);
  }

  /// Button centers for `'1'`–`'5'` and optional `'erase'`.
  static Map<String, Offset> choiceCenters(
    Offset center, {
    required bool flipDown,
    required bool showErase,
  }) {
    final angles = flipDown ? _lowerAnglesDeg : _upperAnglesDeg;
    final map = <String, Offset>{};
    for (var i = 0; i < digits.length; i++) {
      final rad = angles[i] * math.pi / 180.0;
      map[digits[i]] = Offset(
        center.dx + math.cos(rad) * ringRadius,
        center.dy + math.sin(rad) * ringRadius,
      );
    }
    if (showErase) {
      final eraseAngleRad = (flipDown ? -90.0 : 90.0) * math.pi / 180.0;
      map[eraseChoiceId] = Offset(
        center.dx + math.cos(eraseAngleRad) * (ringRadius * 0.86),
        center.dy + math.sin(eraseAngleRad) * (ringRadius * 0.86),
      );
    }
    return map;
  }

  /// Resolve which choice (`'1'`–`'5'` or `'erase'`) a live pointer offset is pointing at,
  /// or `null` if inside the center dead-zone or too far outside the wheel.
  static String? hitTestChoice({
    required Offset anchor,
    required Size viewportSize,
    required Offset pointerPos,
    required bool showErase,
  }) {
    final layout = resolveLayout(anchor, viewportSize);
    final distFromHub = (pointerPos - layout.center).distance;
    if (distFromHub < deadZoneRadius || distFromHub > ringRadius + 88.0) {
      return null;
    }
    final centers = choiceCenters(
      layout.center,
      flipDown: layout.flipDown,
      showErase: showErase,
    );
    String? bestId;
    double bestDist = double.infinity;
    for (final entry in centers.entries) {
      final d = (pointerPos - entry.value).distance;
      if (d < bestDist) {
        bestDist = d;
        bestId = entry.key;
      }
    }
    return bestDist <= 56.0 ? bestId : null;
  }

  @override
  Widget build(BuildContext context) {
    final layout = resolveLayout(anchor, viewportSize);
    final centers = choiceCenters(
      layout.center,
      flipDown: layout.flipDown,
      showErase: showErase,
    );

    return Stack(
      children: [
        // Transparent scrim so tapping anywhere outside dismisses the wheel.
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: onDismiss,
            child: const SizedBox.expand(),
          ),
        ),
        // Subtle anchor dot showing the exact placement point on the score.
        Positioned(
          left: anchor.dx - 5,
          top: anchor.dy - 5,
          child: IgnorePointer(
            child: Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppColors.accentCyan,
                border: Border.all(color: Colors.white, width: 1.6),
                boxShadow: const [
                  BoxShadow(color: Colors.black45, blurRadius: 4),
                ],
              ),
            ),
          ),
        ),
        // Radial digit & erase buttons.
        for (final entry in centers.entries)
          _buildChoiceButton(
            id: entry.key,
            pos: entry.value,
          ),
      ],
    );
  }

  Widget _buildChoiceButton({required String id, required Offset pos}) {
    final isErase = id == eraseChoiceId;
    final isHighlighted = highlightedChoice == id;
    final isCurrentDefault = !isErase && highlightedChoice == null && activeFinger == id;

    final double size = isHighlighted ? buttonDiameter + 6 : buttonDiameter;
    final Color bgColor;
    final Color borderColor;
    final Color fgColor;

    if (isErase) {
      bgColor = isHighlighted
          ? AppColors.accentRed
          : AppColors.readerHudBar.withValues(alpha: 0.94);
      borderColor = AppColors.accentRedSoft;
      fgColor = isHighlighted ? Colors.white : AppColors.accentRedSoft;
    } else if (isHighlighted) {
      bgColor = AppColors.accentCyan;
      borderColor = Colors.white;
      fgColor = const Color(0xFF0A141A);
    } else if (isCurrentDefault) {
      bgColor = AppColors.readerHudBar.withValues(alpha: 0.96);
      borderColor = AppColors.accentCyan;
      fgColor = AppColors.accentCyan;
    } else {
      bgColor = AppColors.readerHudBar.withValues(alpha: 0.94);
      borderColor = Colors.white.withValues(alpha: 0.28);
      fgColor = Colors.white;
    }

    return Positioned(
      left: pos.dx - size * 0.5,
      top: pos.dy - size * 0.5,
      child: GestureDetector(
        onTap: () {
          if (isErase) {
            onErase?.call();
          } else {
            onSelectFinger(id);
          }
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 80),
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: bgColor,
            border: Border.all(
              color: borderColor,
              width: isHighlighted ? 2.2 : 1.4,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isHighlighted ? 0.45 : 0.32),
                blurRadius: isHighlighted ? 10 : 6,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: isErase
              ? Icon(Icons.close_rounded, size: 20, color: fgColor)
              : Text(
                  id,
                  style: TextStyle(
                    fontFamily: FingeringOverlayRenderer.engravingFontFamily,
                    fontFamilyFallback: FingeringOverlayRenderer.engravingFontFallback,
                    fontStyle: FontStyle.italic,
                    fontWeight: FontWeight.w700,
                    fontSize: isHighlighted ? 20 : 18,
                    color: fgColor,
                    height: 1.0,
                  ),
                ),
        ),
      ),
    );
  }
}
