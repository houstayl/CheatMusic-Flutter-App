import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../models/cmusic_models.dart';
import '../models/color_schemes.dart';
import '../theme/app_colors.dart';

/// Responsive Edit Inspector:
/// - Compact bottom sheet on phones (`isSideRail == false`)
/// - Docked right side rail on tablets (`isSideRail == true`)
class EditInspector extends StatefulWidget {
  final CmusicFeature feature;
  final ColorSchemePreset colorScheme;
  final bool isSideRail;
  final bool dockOnLeft;
  final ValueChanged<String> onSetLetter;
  final ValueChanged<String> onSetAccidental;
  final void Function({double dLeft, double dTop, double dRight, double dBottom}) onNudgeBorder;
  final void Function({double dx, double dy}) onNudgeCenter;
  final VoidCallback onResetCenter;
  final VoidCallback onDelete;
  final VoidCallback onClose;

  const EditInspector({
    super.key,
    required this.feature,
    required this.colorScheme,
    required this.isSideRail,
    this.dockOnLeft = false,
    required this.onSetLetter,
    required this.onSetAccidental,
    required this.onNudgeBorder,
    required this.onNudgeCenter,
    required this.onResetCenter,
    required this.onDelete,
    required this.onClose,
  });

  @override
  State<EditInspector> createState() => _EditInspectorState();
}

class _EditInspectorState extends State<EditInspector> {
  // Phone compact tab: 0 = Border ±1px, 1 = Center D-pad
  int _fineTab = 0;

  bool get _isNote => widget.feature is CmusicNote;

  String _featureTitle() {
    final f = widget.feature;
    if (f is CmusicNote) {
      switch (f.noteType) {
        case 'half':
          return 'Half Note';
        case 'whole':
          return 'Whole Note';
        default:
          return 'Quarter Note';
      }
    }
    switch (f.type) {
      case 'double_flat':
        return 'Double Flat (♭♭)';
      case 'flat':
        return 'Flat (♭)';
      case 'natural':
        return 'Natural (♮)';
      case 'sharp':
        return 'Sharp (♯)';
      case 'double_sharp':
        return 'Double Sharp (♯♯)';
      default:
        return 'Accidental';
    }
  }

  @override
  Widget build(BuildContext context) {
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(context),
        const SizedBox(height: 10),
        _buildLetterRow(context),
        if (_isNote) ...[
          const SizedBox(height: 10),
          _buildAccidentalRow(context),
        ],
        const SizedBox(height: 12),
        if (widget.isSideRail) ...[
          _sectionLabel(context, 'Border (±1 px)'),
          const SizedBox(height: 6),
          _buildBorderNudgeGrid(context),
          const SizedBox(height: 14),
          _sectionLabel(context, 'Center'),
          const SizedBox(height: 6),
          _buildCenterPad(context),
        ] else ...[
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: [
                SegmentedButton<int>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  segments: const [
                    ButtonSegment(value: 0, label: Text('Border ±1px', style: TextStyle(fontSize: 12))),
                    ButtonSegment(value: 1, label: Text('Center', style: TextStyle(fontSize: 12))),
                  ],
                  selected: {_fineTab},
                  onSelectionChanged: (s) => setState(() => _fineTab = s.first),
                ),
                if (_fineTab == 1)
                  TextButton.icon(
                    onPressed: widget.onResetCenter,
                    icon: const Icon(Icons.center_focus_weak_rounded, size: 16),
                    label: const Text('Reset', style: TextStyle(fontSize: 12)),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          if (_fineTab == 0) _buildBorderNudgeGrid(context, compact: true) else _buildCenterPadCompact(context),
        ],
      ],
    );

    final chrome = ReaderChromeTheme.of(context);
    if (widget.isSideRail) {
      return Container(
        width: 300,
        decoration: BoxDecoration(
          color: chrome.inspectorBackground,
          border: Border(
            left: widget.dockOnLeft
                ? BorderSide.none
                : BorderSide(color: chrome.border),
            right: widget.dockOnLeft
                ? BorderSide(color: chrome.border)
                : BorderSide.none,
          ),
          boxShadow: [
            BoxShadow(
              color: chrome.shadow,
              blurRadius: 14,
              offset: Offset(widget.dockOnLeft ? 4 : -4, 0),
            ),
          ],
        ),
        child: SafeArea(
          left: widget.dockOnLeft,
          right: !widget.dockOnLeft,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
            child: content,
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: chrome.inspectorBackground,
        border: Border(
          top: BorderSide(color: chrome.border),
        ),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
        boxShadow: [
          BoxShadow(color: chrome.shadow, blurRadius: 16, offset: const Offset(0, -4)),
        ],
      ),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.55,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
            child: content,
          ),
        ),
      ),
    );
  }

  Widget _sectionLabel(BuildContext context, String text) {
    final chrome = ReaderChromeTheme.of(context);
    return Text(
      text,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(
            color: chrome.foregroundMuted,
            fontWeight: FontWeight.w600,
          ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final letterText = widget.feature.letter.isEmpty
        ? 'Unlabeled'
        : widget.feature.letter.toUpperCase();
    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: chrome.subtleSurface,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '${_featureTitle()} • $letterText',
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: chrome.foreground,
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        IconButton(
          tooltip: 'Delete Feature',
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
          padding: EdgeInsets.zero,
          icon: Icon(Icons.delete_outline_rounded, color: chrome.dangerAccent, size: 22),
          onPressed: widget.onDelete,
        ),
        IconButton(
          tooltip: 'Deselect',
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
          padding: EdgeInsets.zero,
          icon: Icon(Icons.close_rounded, color: chrome.foregroundMuted, size: 22),
          onPressed: widget.onClose,
        ),
      ],
    );
  }

  Widget _buildLetterRow(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final current = widget.feature.letter.toLowerCase();
    return Row(
      children: [
        ...kNoteLetters.map((letter) {
          final color = widget.colorScheme.colorForLetter(letter);
          final selected = current == letter;
          final fg = color.computeLuminance() > 0.55 ? Colors.black87 : Colors.white;
          return Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: GestureDetector(
                onTap: () => widget.onSetLetter(letter.toUpperCase()),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  height: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: selected ? chrome.foreground : Colors.transparent,
                      width: selected ? 2.5 : 0,
                    ),
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Text(
                        letter.toUpperCase(),
                        maxLines: 1,
                        style: TextStyle(
                          color: fg,
                          fontWeight: FontWeight.w800,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        }),
        Padding(
          padding: const EdgeInsets.only(left: 3),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => widget.onSetLetter(''),
              child: Container(
                width: 34,
                height: 36,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: chrome.subtleSurface,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: current.isEmpty ? chrome.foregroundMuted : Colors.transparent,
                  ),
                ),
                child: Icon(Icons.block_rounded, color: chrome.foregroundMuted, size: 17),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildAccidentalRow(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final current = widget.feature.accidental.toLowerCase();
    const options = [
      ('double_flat', '♭♭'),
      ('flat', '♭'),
      ('natural', '♮'),
      ('sharp', '♯'),
      ('double_sharp', '♯♯'),
      ('', 'None'),
    ];
    return Row(
      children: options.map((opt) {
        final value = opt.$1;
        final label = opt.$2;
        final selected = current == value;
        return Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => widget.onSetAccidental(value),
                child: Container(
                  height: 34,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: selected ? chrome.accent : chrome.subtleSurface,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: Text(
                        label,
                        maxLines: 1,
                        style: TextStyle(
                          color: selected ? chrome.onAccent : chrome.foreground,
                          fontWeight: FontWeight.w700,
                          fontSize: value.isEmpty ? 11 : 14,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _buildBorderNudgeGrid(BuildContext context, {bool compact = false}) {
    final gap = compact ? 6.0 : 8.0;
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _EdgeNudgePair(
                label: 'Left',
                compact: compact,
                minusIcon: Icons.chevron_left_rounded,
                plusIcon: Icons.chevron_right_rounded,
                onMinus: () => widget.onNudgeBorder(dLeft: -1),
                onPlus: () => widget.onNudgeBorder(dLeft: 1),
              ),
            ),
            SizedBox(width: gap),
            Expanded(
              child: _EdgeNudgePair(
                label: 'Right',
                compact: compact,
                minusIcon: Icons.chevron_left_rounded,
                plusIcon: Icons.chevron_right_rounded,
                onMinus: () => widget.onNudgeBorder(dRight: -1),
                onPlus: () => widget.onNudgeBorder(dRight: 1),
              ),
            ),
          ],
        ),
        SizedBox(height: gap),
        Row(
          children: [
            Expanded(
              child: _EdgeNudgePair(
                label: 'Top',
                compact: compact,
                minusIcon: Icons.keyboard_arrow_up_rounded,
                plusIcon: Icons.keyboard_arrow_down_rounded,
                onMinus: () => widget.onNudgeBorder(dTop: -1),
                onPlus: () => widget.onNudgeBorder(dTop: 1),
              ),
            ),
            SizedBox(width: gap),
            Expanded(
              child: _EdgeNudgePair(
                label: 'Bottom',
                compact: compact,
                minusIcon: Icons.keyboard_arrow_up_rounded,
                plusIcon: Icons.keyboard_arrow_down_rounded,
                onMinus: () => widget.onNudgeBorder(dBottom: -1),
                onPlus: () => widget.onNudgeBorder(dBottom: 1),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildCenterPad(BuildContext context) {
    return Column(
      children: [
        _RepeatIconButton(
          icon: Icons.keyboard_arrow_up_rounded,
          onStep: () => widget.onNudgeCenter(dy: -1),
        ),
        const SizedBox(height: 4),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _RepeatIconButton(
              icon: Icons.chevron_left_rounded,
              onStep: () => widget.onNudgeCenter(dx: -1),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: OutlinedButton(
                onPressed: widget.onResetCenter,
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
                child: const Text('Reset', maxLines: 1, style: TextStyle(fontSize: 12)),
              ),
            ),
            const SizedBox(width: 8),
            _RepeatIconButton(
              icon: Icons.chevron_right_rounded,
              onStep: () => widget.onNudgeCenter(dx: 1),
            ),
          ],
        ),
        const SizedBox(height: 4),
        _RepeatIconButton(
          icon: Icons.keyboard_arrow_down_rounded,
          onStep: () => widget.onNudgeCenter(dy: 1),
        ),
      ],
    );
  }

  Widget _buildCenterPadCompact(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        _RepeatIconButton(
          icon: Icons.chevron_left_rounded,
          onStep: () => widget.onNudgeCenter(dx: -1),
        ),
        _RepeatIconButton(
          icon: Icons.keyboard_arrow_up_rounded,
          onStep: () => widget.onNudgeCenter(dy: -1),
        ),
        _RepeatIconButton(
          icon: Icons.keyboard_arrow_down_rounded,
          onStep: () => widget.onNudgeCenter(dy: 1),
        ),
        _RepeatIconButton(
          icon: Icons.chevron_right_rounded,
          onStep: () => widget.onNudgeCenter(dx: 1),
        ),
      ],
    );
  }
}

class _EdgeNudgePair extends StatelessWidget {
  final String label;
  final bool compact;
  final IconData minusIcon;
  final IconData plusIcon;
  final VoidCallback onMinus;
  final VoidCallback onPlus;

  const _EdgeNudgePair({
    required this.label,
    required this.minusIcon,
    required this.plusIcon,
    required this.onMinus,
    required this.onPlus,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 8, vertical: 4),
      decoration: BoxDecoration(
        color: chrome.subtleSurface,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _RepeatIconButton(icon: minusIcon, onStep: onMinus, size: compact ? 28 : 30),
          const SizedBox(width: 2),
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  color: chrome.foregroundMuted,
                  fontSize: compact ? 11 : 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          _RepeatIconButton(icon: plusIcon, onStep: onPlus, size: compact ? 28 : 30),
        ],
      ),
    );
  }
}

/// Tactile button that fires once on tap and repeats smoothly while held down.
class _RepeatIconButton extends StatefulWidget {
  final IconData icon;
  final VoidCallback onStep;
  final double size;

  const _RepeatIconButton({
    required this.icon,
    required this.onStep,
    this.size = 34,
  });

  @override
  State<_RepeatIconButton> createState() => _RepeatIconButtonState();
}

class _RepeatIconButtonState extends State<_RepeatIconButton> {
  Timer? _initialTimer;
  Timer? _repeatTimer;

  void _startHold() {
    widget.onStep();
    _initialTimer?.cancel();
    _repeatTimer?.cancel();
    _initialTimer = Timer(const Duration(milliseconds: 280), () {
      _repeatTimer = Timer.periodic(const Duration(milliseconds: 70), (_) {
        widget.onStep();
      });
    });
  }

  void _stopHold() {
    _initialTimer?.cancel();
    _repeatTimer?.cancel();
  }

  @override
  void dispose() {
    _stopHold();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    return GestureDetector(
      onTapDown: (_) => _startHold(),
      onTapUp: (_) => _stopHold(),
      onTapCancel: _stopHold,
      child: Container(
        width: widget.size,
        height: widget.size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: chrome.subtleSurface,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(widget.icon, color: chrome.foreground, size: 20),
      ),
    );
  }
}
