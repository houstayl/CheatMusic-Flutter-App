import 'package:material_ui/material_ui.dart';

import '../models/fingering_annotation.dart';
import '../rendering/fingering_painter.dart';
import '../theme/app_colors.dart';

/// Docked bottom toolbar for placing, dragging, snapping, and erasing external fingerings (`1`–`5`).
class FingeringToolbar extends StatelessWidget {
  static const List<String> digits = ['1', '2', '3', '4', '5'];

  final String activeFinger;
  final bool eraserMode;
  final FingeringSize fingeringSize;
  final bool noteSnapEnabled;
  final bool showFingerings;
  final bool canUndo;
  final int pageFingeringCount;
  final ValueChanged<String> onSelectFinger;
  final ValueChanged<bool> onSetEraserMode;
  final VoidCallback onCycleFingeringSize;
  final ValueChanged<bool> onToggleNoteSnap;
  final ValueChanged<bool> onToggleShowFingerings;
  final VoidCallback onUndo;
  final VoidCallback onClearPage;
  final VoidCallback onDone;

  const FingeringToolbar({
    super.key,
    required this.activeFinger,
    required this.eraserMode,
    required this.fingeringSize,
    required this.noteSnapEnabled,
    required this.showFingerings,
    required this.canUndo,
    required this.pageFingeringCount,
    required this.onSelectFinger,
    required this.onSetEraserMode,
    required this.onCycleFingeringSize,
    required this.onToggleNoteSnap,
    required this.onToggleShowFingerings,
    required this.onUndo,
    required this.onClearPage,
    required this.onDone,
  });

  @override
  Widget build(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: chrome.barBackground,
        border: Border(
          top: BorderSide(color: chrome.border),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Row 1: status hint + Undo + Visibility + Clear Page + Done
              Row(
                children: [
                  Icon(
                    eraserMode ? Icons.auto_fix_normal_rounded : Icons.pan_tool_alt_outlined,
                    size: 16,
                    color: eraserMode ? chrome.dangerAccent : chrome.accent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      eraserMode
                          ? 'Tap any fingering to erase'
                          : 'Tap to place $activeFinger • Drag to move • Hold for wheel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: eraserMode ? chrome.dangerAccent : chrome.foregroundMuted,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Undo Fingering',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      Icons.undo_rounded,
                      size: 19,
                      color: canUndo ? chrome.foreground : chrome.foregroundDisabled,
                    ),
                    onPressed: canUndo ? onUndo : null,
                  ),
                  IconButton(
                    tooltip: showFingerings ? 'Hide Fingerings' : 'Show Fingerings',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      showFingerings ? Icons.visibility_rounded : Icons.visibility_off_rounded,
                      size: 19,
                      color: showFingerings ? chrome.foreground : chrome.foregroundMuted,
                    ),
                    onPressed: () => onToggleShowFingerings(!showFingerings),
                  ),
                  if (pageFingeringCount > 0)
                    IconButton(
                      tooltip: 'Clear Fingerings on Page',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.delete_sweep_outlined, size: 19, color: chrome.foregroundMuted),
                      onPressed: onClearPage,
                    ),
                  const SizedBox(width: 4),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    ),
                    onPressed: onDone,
                    child: const Text('Done', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              // Row 2: 1–5 engraved digits + Erase + Note Snap + Size (S/M/L)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final d in digits) ...[
                      ChoiceChip(
                        label: Text(
                          d,
                          style: const TextStyle(
                            fontFamily: FingeringOverlayRenderer.engravingFontFamily,
                            fontFamilyFallback: FingeringOverlayRenderer.engravingFontFallback,
                            fontStyle: FontStyle.italic,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        selected: !eraserMode && activeFinger == d,
                        showCheckmark: false,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) {
                          onSetEraserMode(false);
                          onSelectFinger(d);
                        },
                      ),
                      const SizedBox(width: 6),
                    ],
                    ChoiceChip(
                      avatar: Icon(
                        Icons.auto_fix_normal_rounded,
                        size: 15,
                        color: eraserMode ? chrome.dangerAccent : chrome.foregroundMuted,
                      ),
                      label: Text(
                        'Erase',
                        style: TextStyle(
                          fontSize: 12,
                          color: eraserMode ? chrome.dangerAccent : null,
                        ),
                      ),
                      selected: eraserMode,
                      selectedColor: chrome.dangerAccent.withValues(alpha: 0.20),
                      side: eraserMode
                          ? BorderSide(color: chrome.dangerAccent)
                          : null,
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => onSetEraserMode(!eraserMode),
                    ),
                    const SizedBox(width: 6),
                    FilterChip(
                      avatar: Icon(
                        Icons.gps_fixed_rounded,
                        size: 15,
                        color: noteSnapEnabled ? chrome.accent : chrome.foregroundMuted,
                      ),
                      label: const Text('Snap', style: TextStyle(fontSize: 12)),
                      selected: noteSnapEnabled,
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      onSelected: onToggleNoteSnap,
                    ),
                    const SizedBox(width: 6),
                    ActionChip(
                      avatar: Icon(
                        Icons.format_size_rounded,
                        size: 15,
                        color: chrome.foregroundMuted,
                      ),
                      label: Text(
                        'Size: ${fingeringSize.shortLabel}',
                        style: const TextStyle(fontSize: 12),
                      ),
                      visualDensity: VisualDensity.compact,
                      onPressed: onCycleFingeringSize,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
