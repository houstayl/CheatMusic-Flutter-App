import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../models/color_schemes.dart';
import '../services/external_link_service.dart';
import '../services/settings_service.dart';

/// Modal bottom sheet for display options and Default / Custom color scheme selection.
class DisplaySettingsSheet extends StatelessWidget {
  final AppSettings settings;
  final bool showReaderControls;
  final bool isMicFollowActive;

  const DisplaySettingsSheet({
    super.key,
    required this.settings,
    this.showReaderControls = true,
    this.isMicFollowActive = false,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: settings,
      builder: (context, _) {
        final theme = Theme.of(context);
        final scheme = settings.activeScheme;

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.85,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 16),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Text(
                  'Display & Color Scheme',
                  style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 16),
                if (showReaderControls) ...[
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Note & Accidental Colors'),
                    subtitle: const Text('Toggle off to view clean black-and-white sheet music'),
                    value: settings.colorsEnabled,
                    onChanged: settings.setColorsEnabled,
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Horizontal Scroll'),
                    subtitle: const Text(
                      'Split pages by staves and append them horizontally into one strip',
                    ),
                    value: settings.horizontalStaveStrip,
                    onChanged: settings.setHorizontalStaveStrip,
                  ),
                  if (settings.horizontalStaveStrip)
                    Padding(
                      padding: const EdgeInsets.only(top: 4, bottom: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'Stave Top & Bottom Padding',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              Text(
                                '${(settings.staveVerticalPadding * 100).round()}%',
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: theme.colorScheme.primary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                          Text(
                            'Add extra space above & below each stave so distant notes are not cut off',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          Slider(
                            value: settings.staveVerticalPadding,
                            min: 0.0,
                            max: 1.0,
                            divisions: 20,
                            label: '${(settings.staveVerticalPadding * 100).round()}%',
                            onChanged: settings.setStaveVerticalPadding,
                          ),
                        ],
                      ),
                    ),
                  if (settings.horizontalStaveStrip ||
                      (settings.continuousScroll &&
                          MediaQuery.sizeOf(context).width > MediaQuery.sizeOf(context).height)) ...[
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Box Played Notes'),
                      subtitle: const Text(
                        'Draw boxes around notes already played during Mic Follow & Audio Sync',
                      ),
                      value: settings.showPlayedNoteBoxes,
                      onChanged: settings.setShowPlayedNoteBoxes,
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Show Playhead Cursor'),
                      subtitle: const Text(
                        'Show the vertical cyan cursor line tracking your current position',
                      ),
                      value: settings.showPlayheadCursor,
                      onChanged: settings.setShowPlayheadCursor,
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Show Detected Notes on Cursor'),
                      subtitle: const Text(
                        'Display the note names currently heard next to the cursor during Mic & MIDI Follow',
                      ),
                      value: settings.showCursorDetectedNotes,
                      onChanged: settings.setShowCursorDetectedNotes,
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Limit Stuck Recovery to Screen'),
                      subtitle: const Text(
                        'When Mic Follow gets stuck, only search notes currently visible on screen',
                      ),
                      value: settings.limitRecoveryToScreen,
                      onChanged: settings.setLimitRecoveryToScreen,
                    ),
                  ],
                  if (!settings.horizontalStaveStrip) ...[
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Auto-Fit'),
                      subtitle: const Text('Automatically trim side whitespace margins'),
                      value: settings.autoCenterByBarlines,
                      onChanged: settings.setAutoCenterByBarlines,
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Stave-Snap'),
                      subtitle: const Text('Automatically centers the stave vertically'),
                      value: settings.staveFocusMode,
                      onChanged: settings.setStaveFocusMode,
                    ),
                    if (isMicFollowActive && settings.continuousScroll)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Half-Page Turn (Landscape)'),
                        subtitle: const Text(
                          'During landscape Mic Follow, turns the left half near the end of a stave and the right half near the middle (enables Stave-Snap)',
                        ),
                        value: settings.halfPageTurn,
                        onChanged: settings.setHalfPageTurn,
                      ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Page Flip'),
                      subtitle: const Text(
                        'Flip pages sideways instead of scrolling continuously vertically',
                      ),
                      value: !settings.continuousScroll,
                      onChanged: (flip) => settings.setContinuousScroll(!flip),
                    ),
                    if (MediaQuery.sizeOf(context).shortestSide >= 600 && !settings.continuousScroll)
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Two-Page Spread (Landscape)'),
                        subtitle: const Text('Show two pages side-by-side on wide tablets'),
                        value: settings.twoPageSpreadOnTablet,
                        onChanged: settings.setTwoPageSpreadOnTablet,
                      ),
                  ],
                  const Divider(height: 28),
                ],
                Text(
                  'Color Scheme',
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                ...settings.allSchemes.map((preset) {
                  final isSelected = preset.id == settings.activeSchemeId;
                  return Card(
                    margin: const EdgeInsets.only(bottom: 10),
                    color: isSelected
                        ? theme.colorScheme.primaryContainer.withValues(alpha: 0.35)
                        : theme.colorScheme.surfaceContainerHigh,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(
                        color: isSelected ? theme.colorScheme.primary : Colors.transparent,
                        width: 1.5,
                      ),
                    ),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => settings.setActiveScheme(preset.id),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  isSelected
                                      ? Icons.radio_button_checked
                                      : Icons.radio_button_off,
                                  size: 20,
                                  color: isSelected
                                      ? theme.colorScheme.primary
                                      : theme.colorScheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        preset.name,
                                        style: theme.textTheme.titleSmall?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        preset.description,
                                        style: theme.textTheme.bodySmall?.copyWith(
                                          color: theme.colorScheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: kNoteLetters.map((letter) {
                                final c = preset.colorForLetter(letter);
                                return Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 2),
                                    child: Center(
                                      child: _NoteColorBadge(
                                        letter: letter.toUpperCase(),
                                        color: c,
                                        onTap: (preset.id == 'custom' && isSelected)
                                            ? () => _pickCustomColor(context, letter, c)
                                            : null,
                                      ),
                                    ),
                                  ),
                                );
                              }).toList(),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
                if (settings.activeSchemeId == 'custom') ...[
                  const SizedBox(height: 8),
                  Text(
                    'Tap any note below to customize its color:',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: kNoteLetters.map((letter) {
                      final c = scheme.colorForLetter(letter);
                      return Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 2),
                          child: Center(
                            child: _NoteColorBadge(
                              letter: letter.toUpperCase(),
                              color: c,
                              large: true,
                              onTap: () => _pickCustomColor(context, letter, c),
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
                const Divider(height: 28),
                const CheatMusicLinksSection(compact: true),
              ],
            ),
          ),
          ),
        );
      },
    );
  }

  Future<void> _pickCustomColor(BuildContext context, String letter, Color current) async {
    final chosen = await showDialog<Color>(
      context: context,
      builder: (ctx) => _HsvColorPickerDialog(
        title: 'Color for Note ${letter.toUpperCase()}',
        letter: letter.toUpperCase(),
        initialColor: current,
      ),
    );
    if (chosen != null) {
      await settings.setCustomLetterColor(letter, chosen);
    }
  }
}

/// Full continuous HSV color picker dialog (2D Saturation/Value area + Hue bar + Hex input).
class _HsvColorPickerDialog extends StatefulWidget {
  final String title;
  final String letter;
  final Color initialColor;

  const _HsvColorPickerDialog({
    required this.title,
    required this.letter,
    required this.initialColor,
  });

  @override
  State<_HsvColorPickerDialog> createState() => _HsvColorPickerDialogState();
}

class _HsvColorPickerDialogState extends State<_HsvColorPickerDialog> {
  late HSVColor _hsv;
  late TextEditingController _hexController;

  @override
  void initState() {
    super.initState();
    _hsv = HSVColor.fromColor(widget.initialColor);
    _hexController = TextEditingController(text: _formatHex(_hsv.toColor()));
  }

  @override
  void dispose() {
    _hexController.dispose();
    super.dispose();
  }

  String _formatHex(Color c) {
    final rgb = c.toARGB32() & 0x00FFFFFF;
    return rgb.toRadixString(16).toUpperCase().padLeft(6, '0');
  }

  void _updateHsv(HSVColor next, {bool syncHex = true}) {
    setState(() {
      _hsv = next;
      if (syncHex) {
        final hex = _formatHex(next.toColor());
        if (_hexController.text != hex) {
          _hexController.text = hex;
        }
      }
    });
  }

  void _onHexSubmitted(String value) {
    final cleaned = value.trim().replaceAll('#', '').toUpperCase();
    if (cleaned.length != 6) return;
    final parsed = int.tryParse(cleaned, radix: 16);
    if (parsed == null) return;
    _updateHsv(HSVColor.fromColor(Color(0xFF000000 | parsed)), syncHex: false);
  }

  @override
  Widget build(BuildContext context) {
    final color = _hsv.toColor();
    final fg = color.computeLuminance() > 0.55 ? Colors.black87 : Colors.white;

    return AlertDialog(
      title: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Text(
              widget.letter,
              style: TextStyle(color: fg, fontWeight: FontWeight.w700, fontSize: 16),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(child: Text(widget.title, style: const TextStyle(fontSize: 18))),
        ],
      ),
      content: SizedBox(
        width: 300,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 2D Saturation / Value gradient square
              LayoutBuilder(
                builder: (context, constraints) {
                  final boxW = constraints.maxWidth;
                  const boxH = 185.0;

                  void pickAt(Offset local) {
                    final s = (local.dx / boxW).clamp(0.0, 1.0);
                    final v = (1.0 - local.dy / boxH).clamp(0.0, 1.0);
                    _updateHsv(_hsv.withSaturation(s).withValue(v));
                  }

                  return GestureDetector(
                    onPanDown: (d) => pickAt(d.localPosition),
                    onPanUpdate: (d) => pickAt(d.localPosition),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: SizedBox(
                        width: boxW,
                        height: boxH,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            ColoredBox(
                              color: HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor(),
                            ),
                            const DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  colors: [Colors.white, Color(0x00FFFFFF)],
                                ),
                              ),
                            ),
                            const DecoratedBox(
                              decoration: BoxDecoration(
                                gradient: LinearGradient(
                                  begin: Alignment.topCenter,
                                  end: Alignment.bottomCenter,
                                  colors: [Color(0x00000000), Colors.black],
                                ),
                              ),
                            ),
                            Positioned(
                              left: (_hsv.saturation * boxW - 11)
                                  .clamp(0.0, math.max(0.0, boxW - 22)),
                              top: ((1.0 - _hsv.value) * boxH - 11)
                                  .clamp(0.0, math.max(0.0, boxH - 22)),
                              child: Container(
                                width: 22,
                                height: 22,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: color,
                                  border: Border.all(color: Colors.white, width: 2.5),
                                  boxShadow: const [
                                    BoxShadow(color: Colors.black54, blurRadius: 4),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: 16),

              // Hue rainbow slider
              LayoutBuilder(
                builder: (context, constraints) {
                  final barW = constraints.maxWidth;
                  void pickHue(double dx) {
                    final h = ((dx / barW).clamp(0.0, 1.0)) * 360.0;
                    _updateHsv(_hsv.withHue(h == 360.0 ? 359.9 : h));
                  }

                  return GestureDetector(
                    onPanDown: (d) => pickHue(d.localPosition.dx),
                    onPanUpdate: (d) => pickHue(d.localPosition.dx),
                    child: SizedBox(
                      height: 28,
                      child: Stack(
                        alignment: Alignment.centerLeft,
                        children: [
                          Container(
                            height: 16,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              gradient: const LinearGradient(
                                colors: [
                                  Color(0xFFFF0000),
                                  Color(0xFFFFFF00),
                                  Color(0xFF00FF00),
                                  Color(0xFF00FFFF),
                                  Color(0xFF0000FF),
                                  Color(0xFFFF00FF),
                                  Color(0xFFFF0000),
                                ],
                              ),
                            ),
                          ),
                          Positioned(
                            left: ((_hsv.hue / 360.0) * barW - 12)
                                .clamp(0.0, math.max(0.0, barW - 24)),
                            child: Container(
                              width: 24,
                              height: 24,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor(),
                                border: Border.all(color: Colors.white, width: 2.5),
                                boxShadow: const [
                                  BoxShadow(color: Colors.black54, blurRadius: 4),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: 14),

              // Hex code input
              TextField(
                controller: _hexController,
                maxLength: 6,
                onChanged: _onHexSubmitted,
                decoration: InputDecoration(
                  prefixText: '#',
                  labelText: 'Hex Color',
                  counterText: '',
                  isDense: true,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(color),
          child: const Text('Apply'),
        ),
      ],
    );
  }
}

class _NoteColorBadge extends StatelessWidget {
  final String letter;
  final Color color;
  final bool large;
  final VoidCallback? onTap;

  const _NoteColorBadge({
    required this.letter,
    required this.color,
    this.large = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final luminance = color.computeLuminance();
    final fg = luminance > 0.55 ? Colors.black87 : Colors.white;
    final size = large ? 38.0 : 30.0;

    return GestureDetector(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: size, maxHeight: size),
        child: AspectRatio(
          aspectRatio: 1,
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(large ? 10 : 8),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.2),
                  blurRadius: 3,
                  offset: const Offset(0, 1),
                ),
              ],
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Text(
                  letter,
                  maxLines: 1,
                  style: TextStyle(
                    color: fg,
                    fontWeight: FontWeight.w700,
                    fontSize: large ? 15 : 13,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
