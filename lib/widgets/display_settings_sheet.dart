import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models/color_schemes.dart';
import '../models/fingering_annotation.dart';
import '../models/hand_isolation.dart';
import '../services/external_link_service.dart';
import '../services/settings_service.dart';

/// Modal bottom sheet for display options and Default / Custom color scheme selection.
class DisplaySettingsSheet extends StatefulWidget {
  final AppSettings settings;
  final bool showReaderControls;
  final bool isMicFollowActive;
  final int initialTab;

  const DisplaySettingsSheet({
    super.key,
    required this.settings,
    this.showReaderControls = true,
    this.isMicFollowActive = false,
    this.initialTab = 0,
  });

  @override
  State<DisplaySettingsSheet> createState() => _DisplaySettingsSheetState();
}

class _DisplaySettingsSheetState extends State<DisplaySettingsSheet> {
  late int _activeTab;

  @override
  void initState() {
    super.initState();
    _activeTab = widget.showReaderControls ? widget.initialTab.clamp(0, 2) : 2;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.settings,
      builder: (context, _) {
        final theme = Theme.of(context);
        final settings = widget.settings;
        final showMicAudioSection = settings.horizontalStaveStrip ||
            (settings.continuousScroll &&
                MediaQuery.sizeOf(context).width > MediaQuery.sizeOf(context).height);

        Widget sectionHeader(String title) => Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                title,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            );

        Widget buildLayoutTab() {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              sectionHeader('Reading Layout'),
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
                _StavePaddingSliderSection(settings: settings),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Auto-Fit'),
                subtitle: const Text('Automatically trim side whitespace margins'),
                value: settings.autoCenterByBarlines,
                onChanged: settings.setAutoCenterByBarlines,
              ),
              if (!settings.horizontalStaveStrip) ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Stave-Snap'),
                  subtitle: const Text('Automatically centers the stave vertically'),
                  value: settings.staveFocusMode,
                  onChanged: settings.setStaveFocusMode,
                ),
                if (settings.continuousScroll)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Half-Page Turn'),
                    subtitle: const Text(
                      'In portrait, turns the top and bottom halves of each page; in landscape with Stave-Snap, turns the left and right halves of each stave',
                    ),
                    value: settings.halfPageTurn,
                    onChanged: (enabled) async {
                      final isLandscape = MediaQuery.sizeOf(context).width >
                          MediaQuery.sizeOf(context).height;
                      if (enabled && isLandscape && !settings.staveFocusMode) {
                        await settings.setStaveFocusMode(true);
                      }
                      await settings.setHalfPageTurn(enabled);
                    },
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
              const CheatMusicLinksSection(compact: true),
            ],
          );
        }

        Widget buildPracticeTab() {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showMicAudioSection) ...[
                sectionHeader('Mic & Audio Follow'),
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
                const Divider(height: 24),
              ] else ...[
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.graphic_eq_rounded,
                        size: 18,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Enable Horizontal Scroll or rotate to landscape for Mic & Audio Follow options.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              sectionHeader('Practice & Overlays'),
              const SizedBox(height: 4),
              Text(
                'Hand Isolation',
                style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
              ),
              Text(
                'Track and highlight Both hands, Right Hand (treble), or Left Hand (bass)',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<HandIsolationMode>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(value: HandIsolationMode.both, label: Text('Both')),
                    ButtonSegment(value: HandIsolationMode.rightHand, label: Text('Right Hand')),
                    ButtonSegment(value: HandIsolationMode.leftHand, label: Text('Left Hand')),
                  ],
                  selected: {settings.handIsolationMode},
                  onSelectionChanged: (set) => settings.setHandIsolationMode(set.first),
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Color-Coded Mini Piano'),
                subtitle: const Text(
                  'Show a scrollable color-coded piano strip synced to the score & live input',
                ),
                value: settings.showMiniPiano,
                onChanged: settings.setShowMiniPiano,
              ),
              if (settings.showMiniPiano)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Synthesia Note Strips'),
                  subtitle: const Text(
                    'Show upcoming notes as falling strips of color above the piano keys',
                  ),
                  value: settings.showPianoNoteStrips,
                  onChanged: settings.setShowPianoNoteStrips,
                ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Show Fingering Annotations'),
                subtitle: const Text(
                  'Display external fingering numbers stored separately from .cmusic files',
                ),
                value: settings.showFingerings,
                onChanged: settings.setShowFingerings,
              ),
              if (settings.showFingerings) ...[
                const SizedBox(height: 4),
                Text(
                  'Fingering Size',
                  style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<FingeringSize>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(value: FingeringSize.small, label: Text('Small')),
                      ButtonSegment(value: FingeringSize.medium, label: Text('Medium')),
                      ButtonSegment(value: FingeringSize.large, label: Text('Large')),
                    ],
                    selected: {settings.fingeringSize},
                    onSelectionChanged: (set) => settings.setFingeringSize(set.first),
                  ),
                ),
                const SizedBox(height: 4),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Snap Fingerings to Notes'),
                  subtitle: const Text(
                    'Gently align fingering taps above or below the nearest notehead',
                  ),
                  value: settings.fingeringNoteSnap,
                  onChanged: settings.setFingeringNoteSnap,
                ),
              ],
            ],
          );
        }

        Widget buildColorsTab() {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              sectionHeader('Color Scheme'),
              const SizedBox(height: 6),
              _MiniStaffColorPreview(
                preset: settings.activeScheme,
                colorsEnabled: settings.colorsEnabled,
                onToggleColors: widget.showReaderControls
                    ? () => settings.setColorsEnabled(!settings.colorsEnabled)
                    : null,
              ),
              const SizedBox(height: 12),
              ...settings.allSchemes.map((preset) {
                final isSelected = preset.id == settings.activeSchemeId;
                final isEditableCustom = preset.id == 'custom' && isSelected;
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
                              if (isEditableCustom)
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                  ),
                                  onPressed: settings.hasCustomColorOverrides
                                      ? settings.resetCustomColors
                                      : null,
                                  icon: const Icon(Icons.restart_alt_rounded, size: 16),
                                  label: const Text('Reset'),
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
                                      large: isEditableCustom,
                                      onTap: isEditableCustom
                                          ? () => _pickCustomColor(context, letter, c)
                                          : null,
                                    ),
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                          if (isEditableCustom) ...[
                            const SizedBox(height: 8),
                            Text(
                              'Tap any note above to customize its color',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              }),
              if (!widget.showReaderControls) ...[
                const Divider(height: 28),
                const CheatMusicLinksSection(compact: true),
              ],
            ],
          );
        }

        final tabContent = !widget.showReaderControls
            ? buildColorsTab()
            : switch (_activeTab) {
                0 => buildLayoutTab(),
                1 => buildPracticeTab(),
                _ => buildColorsTab(),
              };

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.85,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Center(
                        child: Container(
                          width: 40,
                          height: 4,
                          margin: const EdgeInsets.only(bottom: 14),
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
                      if (widget.showReaderControls) ...[
                        const SizedBox(height: 12),
                        _DisplaySettingsTabBar(
                          activeTab: _activeTab,
                          onSelectTab: (idx) => setState(() => _activeTab = idx),
                        ),
                      ],
                      const SizedBox(height: 12),
                    ],
                  ),
                ),
                Divider(
                  height: 1,
                  color: theme.colorScheme.outlineVariant.withValues(alpha: 0.35),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
                    child: tabContent,
                  ),
                ),
              ],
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
      await widget.settings.setCustomLetterColor(letter, chosen);
    }
  }
}

/// Compact 3-tab pill switcher (`Layout`, `Practice`, `Colors`) pinned at the top of [DisplaySettingsSheet].
class _DisplaySettingsTabBar extends StatelessWidget {
  final int activeTab;
  final ValueChanged<int> onSelectTab;

  const _DisplaySettingsTabBar({
    required this.activeTab,
    required this.onSelectTab,
  });

  static const _tabs = [
    (label: 'Layout', icon: Icons.view_quilt_outlined),
    (label: 'Practice', icon: Icons.music_note_rounded),
    (label: 'Colors', icon: Icons.palette_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          for (var i = 0; i < _tabs.length; i++) ...[
            if (i > 0) const SizedBox(width: 4),
            Expanded(
              child: Semantics(
                button: true,
                selected: activeTab == i,
                child: Material(
                  color: activeTab == i
                      ? theme.colorScheme.primaryContainer
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(10),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => onSelectTab(i),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _tabs[i].icon,
                              size: 16,
                              color: activeTab == i
                                  ? theme.colorScheme.onPrimaryContainer
                                  : theme.colorScheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              _tabs[i].label,
                              maxLines: 1,
                              style: theme.textTheme.labelMedium?.copyWith(
                                fontWeight: activeTab == i ? FontWeight.w700 : FontWeight.w500,
                                color: activeTab == i
                                    ? theme.colorScheme.onPrimaryContainer
                                    : theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Live mini-staff sheet-paper preview showing the active note color palette on 5 staff lines.
class _MiniStaffColorPreview extends StatelessWidget {
  final ColorSchemePreset preset;
  final bool colorsEnabled;
  final VoidCallback? onToggleColors;

  const _MiniStaffColorPreview({
    required this.preset,
    required this.colorsEnabled,
    this.onToggleColors,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFFCFBF7),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.55),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.14),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.music_note_rounded,
                  size: 14,
                  color: Color(0xFF4A4A4A),
                ),
                const SizedBox(width: 4),
                const Expanded(
                  child: Text(
                    'Sheet Preview',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Color(0xFF4A4A4A),
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.2,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Material(
                  color: colorsEnabled
                      ? theme.colorScheme.primary.withValues(alpha: 0.14)
                      : const Color(0xFF1F1F1F).withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(8),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onToggleColors,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                      child: Text(
                        colorsEnabled ? preset.name : 'B&W Mode',
                        style: TextStyle(
                          color: colorsEnabled
                              ? const Color(0xFF0E5E55)
                              : const Color(0xFF4A4A4A),
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: 82,
              child: CustomPaint(
                painter: _MiniStaffPainter(
                  preset: preset,
                  colorsEnabled: colorsEnabled,
                ),
                size: Size.infinite,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniStaffPainter extends CustomPainter {
  final ColorSchemePreset preset;
  final bool colorsEnabled;

  const _MiniStaffPainter({
    required this.preset,
    required this.colorsEnabled,
  });

  // Ascending C4..B4 scale on treble clef: step 0 = C4 (ledger below), 1 = D4, 2 = E4 (bottom line)...
  static const List<({String letter, int staffStep})> _scale = [
    (letter: 'c', staffStep: 0),
    (letter: 'd', staffStep: 1),
    (letter: 'e', staffStep: 2),
    (letter: 'f', staffStep: 3),
    (letter: 'g', staffStep: 4),
    (letter: 'a', staffStep: 5),
    (letter: 'b', staffStep: 6),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 40 || size.height <= 40) return;

    const lineSpacing = 8.5;
    final topLineY = size.height * 0.22;
    final bottomLineY = topLineY + lineSpacing * 4;
    const leftPad = 6.0;
    final rightPad = size.width - 6.0;

    final staffPaint = Paint()
      ..color = const Color(0xFF2D2D2D)
      ..strokeWidth = 1.05
      ..isAntiAlias = true;

    // 5 staff lines
    for (var i = 0; i < 5; i++) {
      final y = topLineY + i * lineSpacing;
      canvas.drawLine(Offset(leftPad, y), Offset(rightPad, y), staffPaint);
    }

    // Left & right barlines
    canvas.drawLine(Offset(leftPad, topLineY), Offset(leftPad, bottomLineY), staffPaint);
    canvas.drawLine(Offset(rightPad, topLineY), Offset(rightPad, bottomLineY), staffPaint);
    canvas.drawLine(
      Offset(rightPad - 3.5, topLineY),
      Offset(rightPad - 3.5, bottomLineY),
      staffPaint..strokeWidth = 0.85,
    );

    // Stylized treble clef on left
    _paintTrebleClef(canvas, Offset(leftPad + 14, topLineY + lineSpacing * 2.0), lineSpacing);

    // 7 scale notes evenly spaced across the remaining width
    final notesLeft = leftPad + 40.0;
    final notesRight = rightPad - 16.0;
    final span = math.max(1.0, notesRight - notesLeft);
    const noteRx = 5.4;
    const noteRy = 3.9;
    final stemPaint = Paint()
      ..color = const Color(0xFF222222)
      ..strokeWidth = 1.35
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;

    for (var i = 0; i < _scale.length; i++) {
      final item = _scale[i];
      final x = notesLeft + (span * (i + 0.5) / _scale.length);
      // staffStep 2 = bottom line (E4); each step moves up by half a lineSpacing
      final y = bottomLineY - (item.staffStep - 2) * (lineSpacing * 0.5);
      final noteColor = colorsEnabled
          ? preset.colorForLetter(item.letter)
          : const Color(0xFF1F1F1F);

      // Middle C ledger line
      if (item.staffStep == 0) {
        canvas.drawLine(
          Offset(x - noteRx - 3.2, y),
          Offset(x + noteRx + 3.2, y),
          Paint()
            ..color = const Color(0xFF2D2D2D)
            ..strokeWidth = 1.05,
        );
      }

      // Stem (up for C4–A4, down for B4)
      final stemDown = item.staffStep >= 6;
      const stemLen = 22.0;
      if (stemDown) {
        canvas.drawLine(
          Offset(x - noteRx + 0.8, y + 1.0),
          Offset(x - noteRx + 0.8, y + stemLen),
          stemPaint,
        );
      } else {
        canvas.drawLine(
          Offset(x + noteRx - 0.8, y - 1.0),
          Offset(x + noteRx - 0.8, y - stemLen),
          stemPaint,
        );
      }

      // Tilted colored oval notehead with crisp subtle outline for pale colors (e.g. yellow E)
      canvas.save();
      canvas.translate(x, y);
      canvas.rotate(-0.32);
      final oval = Rect.fromCenter(center: Offset.zero, width: noteRx * 2, height: noteRy * 2);
      canvas.drawOval(
        oval,
        Paint()
          ..color = noteColor
          ..style = PaintingStyle.fill
          ..isAntiAlias = true,
      );
      canvas.drawOval(
        oval,
        Paint()
          ..color = Colors.black.withValues(alpha: noteColor.computeLuminance() > 0.65 ? 0.35 : 0.16)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.8
          ..isAntiAlias = true,
      );
      canvas.restore();

      // Letter label below staff
      final tp = TextPainter(
        text: TextSpan(
          text: item.letter.toUpperCase(),
          style: TextStyle(
            color: colorsEnabled && noteColor.computeLuminance() < 0.62
                ? noteColor
                : const Color(0xFF3A3A3A),
            fontSize: 10,
            fontWeight: FontWeight.w700,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(x - tp.width * 0.5, size.height - tp.height - 1));
    }
  }

  void _paintTrebleClef(Canvas canvas, Offset center, double ls) {
    final p = Paint()
      ..color = const Color(0xFF2B2B2B)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    final cx = center.dx;
    final cy = center.dy;
    final path = Path()
      // Vertical spine from bottom curl up through staff
      ..moveTo(cx - ls * 0.25, cy + ls * 2.55)
      ..cubicTo(
        cx + ls * 0.35,
        cy + ls * 2.75,
        cx + ls * 0.35,
        cy + ls * 1.9,
        cx + ls * 0.15,
        cy + ls * 1.2,
      )
      ..lineTo(cx - ls * 0.15, cy - ls * 2.35)
      // Upper loop
      ..cubicTo(
        cx + ls * 0.55,
        cy - ls * 2.85,
        cx + ls * 0.95,
        cy - ls * 1.55,
        cx - ls * 0.15,
        cy - ls * 0.55,
      )
      // Lower belly wrapping around G line
      ..cubicTo(
        cx - ls * 1.15,
        cy + ls * 0.35,
        cx - ls * 0.95,
        cy + ls * 1.85,
        cx + ls * 0.25,
        cy + ls * 1.75,
      )
      ..cubicTo(
        cx + ls * 1.05,
        cy + ls * 1.65,
        cx + ls * 1.05,
        cy + ls * 0.55,
        cx + ls * 0.2,
        cy + ls * 0.48,
      )
      ..cubicTo(
        cx - ls * 0.35,
        cy + ls * 0.45,
        cx - ls * 0.5,
        cy + ls * 1.0,
        cx - ls * 0.05,
        cy + ls * 1.22,
      );
    canvas.drawPath(path, p);
  }

  @override
  bool shouldRepaint(covariant _MiniStaffPainter oldDelegate) {
    return oldDelegate.preset != preset || oldDelegate.colorsEnabled != colorsEnabled;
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
                    if (boxW <= 0) return;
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
                    if (barW <= 0) return;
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

              // Hex code input (strips '#' and non-hex chars before capping at 6 chars)
              TextField(
                controller: _hexController,
                inputFormatters: [_HexColorInputFormatter()],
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

class _StavePaddingSliderSection extends StatefulWidget {
  final AppSettings settings;

  const _StavePaddingSliderSection({required this.settings});

  @override
  State<_StavePaddingSliderSection> createState() => _StavePaddingSliderSectionState();
}

class _StavePaddingSliderSectionState extends State<_StavePaddingSliderSection> {
  double? _dragValue;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final displayValue = _dragValue ?? widget.settings.staveVerticalPadding;
    return Padding(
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
                '${(displayValue * 100).round()}%',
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
            value: displayValue.clamp(0.0, 1.0),
            min: 0.0,
            max: 1.0,
            divisions: 20,
            label: '${(displayValue * 100).round()}%',
            onChanged: (v) => setState(() => _dragValue = v),
            onChangeEnd: (v) {
              setState(() => _dragValue = null);
              widget.settings.setStaveVerticalPadding(v);
            },
          ),
        ],
      ),
    );
  }
}

class _HexColorInputFormatter extends TextInputFormatter {
  static final RegExp _nonHex = RegExp(r'[^0-9A-Fa-f]');

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    final cleaned = newValue.text.replaceAll(_nonHex, '').toUpperCase();
    final truncated = cleaned.length > 6 ? cleaned.substring(0, 6) : cleaned;
    return TextEditingValue(
      text: truncated,
      selection: TextSelection.collapsed(offset: truncated.length),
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
