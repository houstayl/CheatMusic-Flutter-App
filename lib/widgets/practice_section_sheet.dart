import 'package:material_ui/material_ui.dart';

import '../models/practice_section.dart';
import '../rendering/stave_strip_framing.dart';
import '../theme/app_colors.dart';
import '../services/settings_service.dart';

/// Modal bottom sheet to configure and save horizontal-scroll Practice Sections
/// (Current Page, Current Stave, or user-defined Custom Start/End loops).
class PracticeSectionSheet extends StatefulWidget {
  final AppSettings settings;
  final String filePath;
  final List<StaveStripSegment> segments;
  final int currentPage;
  final int currentStripIndex;
  final PracticeSection? activeSection;
  final int loopCount;
  final ValueChanged<PracticeSection?> onSelectSection;
  final VoidCallback onStartCustomPick;

  const PracticeSectionSheet({
    super.key,
    required this.settings,
    required this.filePath,
    required this.segments,
    required this.currentPage,
    required this.currentStripIndex,
    required this.activeSection,
    required this.loopCount,
    required this.onSelectSection,
    required this.onStartCustomPick,
  });

  @override
  State<PracticeSectionSheet> createState() => _PracticeSectionSheetState();
}

class _PracticeSectionSheetState extends State<PracticeSectionSheet> {
  PracticeSection? _activeSection;

  @override
  void initState() {
    super.initState();
    _activeSection = widget.activeSection;
  }

  @override
  void didUpdateWidget(covariant PracticeSectionSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeSection != widget.activeSection) {
      _activeSection = widget.activeSection;
    }
  }

  Future<void> _renameSection(BuildContext context, PracticeSection section) async {
    final controller = TextEditingController(text: section.name);
    String? updated;
    try {
      updated = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Rename Section'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'Section name',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (val) => Navigator.of(ctx).pop(val),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(controller.text),
              child: const Text('Save'),
            ),
          ],
        ),
      );
    } finally {
      controller.dispose();
    }
    if (!mounted) return;
    if (updated != null && updated.trim().isNotEmpty) {
      final trimmed = updated.trim();
      await widget.settings.renamePracticeSection(widget.filePath, section.id, trimmed);
      if (!mounted) return;
      if (_activeSection?.id == section.id) {
        final renamed = section.copyWith(name: trimmed);
        setState(() => _activeSection = renamed);
        widget.onSelectSection(renamed);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.settings,
      builder: (context, _) {
        final theme = Theme.of(context);
        final saved = widget.settings.savedPracticeSectionsFor(widget.filePath);
        final pagePreset = PracticeSection.forPage(widget.segments, widget.currentPage);
        final stavePreset = PracticeSection.forStave(widget.segments, widget.currentStripIndex);
        final active = _activeSection;

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.82,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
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
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Practice Sections',
                          style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (active != null)
                        TextButton.icon(
                          onPressed: () {
                            setState(() => _activeSection = null);
                            widget.onSelectSection(null);
                            Navigator.of(context).pop();
                          },
                          icon: const Icon(Icons.close_rounded, size: 18),
                          label: const Text('Loop Off'),
                        ),
                    ],
                  ),
                  Text(
                    'Automatically loops back to the beginning of the section when you reach the end in Horizontal Scroll.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (active != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      decoration: BoxDecoration(
                        color: AppColors.accentGreen.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: AppColors.accentGreen.withValues(alpha: 0.53)),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.repeat_rounded, color: AppColors.accentGreen, size: 18),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  'Active: ${active.name}',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  '${active.describeRange(widget.segments)}'
                                  '${widget.loopCount > 0 ? ' • Rep ${widget.loopCount + 1}' : ''}',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Text(
                    'Quick Presets',
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        avatar: const Icon(Icons.all_inclusive_rounded, size: 16),
                        label: const Text('Full Score (Off)'),
                        selected: active == null,
                        onSelected: (_) {
                          setState(() => _activeSection = null);
                          widget.onSelectSection(null);
                          Navigator.of(context).pop();
                        },
                      ),
                      if (pagePreset != null)
                        ChoiceChip(
                          avatar: const Icon(Icons.description_outlined, size: 16),
                          label: Text('Current Page (P${widget.currentPage + 1})'),
                          selected: active?.id == pagePreset.id,
                          onSelected: (_) {
                            setState(() => _activeSection = pagePreset);
                            widget.onSelectSection(pagePreset);
                            Navigator.of(context).pop();
                          },
                        ),
                      if (stavePreset != null)
                        ChoiceChip(
                          avatar: const Icon(Icons.view_stream_outlined, size: 16),
                          label: Text('Current Stave (${widget.currentStripIndex + 1})'),
                          selected: active?.id == stavePreset.id,
                          onSelected: (_) {
                            setState(() => _activeSection = stavePreset);
                            widget.onSelectSection(stavePreset);
                            Navigator.of(context).pop();
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Custom Sections',
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      FilledButton.icon(
                        onPressed: () {
                          Navigator.of(context).pop();
                          widget.onStartCustomPick();
                        },
                        icon: const Icon(Icons.add_location_alt_outlined, size: 18),
                        label: const Text('New Custom'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (saved.isEmpty)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        'No saved sections for this score yet. Tap "New Custom" to pick a start and end point directly on the sheet music.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  else
                    ...saved.map((sec) {
                      final isSelected = active?.id == sec.id;
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        color: isSelected
                            ? theme.colorScheme.primaryContainer.withValues(alpha: 0.35)
                            : theme.colorScheme.surfaceContainerHigh,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: BorderSide(
                            color: isSelected ? theme.colorScheme.primary : Colors.transparent,
                            width: 1.4,
                          ),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () {
                            final normalized = sec.normalizedForSegments(widget.segments.length);
                            setState(() => _activeSection = normalized);
                            widget.onSelectSection(normalized);
                            Navigator.of(context).pop();
                          },
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
                            child: Row(
                              children: [
                                Icon(
                                  isSelected ? Icons.repeat_on_rounded : Icons.bookmark_outline_rounded,
                                  size: 20,
                                  color: isSelected
                                      ? theme.colorScheme.primary
                                      : theme.colorScheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        sec.name,
                                        style: theme.textTheme.bodyMedium?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        sec.describeRange(widget.segments),
                                        style: theme.textTheme.bodySmall?.copyWith(
                                          color: theme.colorScheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Rename section',
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.edit_outlined, size: 18),
                                  onPressed: () => _renameSection(context, sec),
                                ),
                                IconButton(
                                  tooltip: 'Delete section',
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.delete_outline_rounded, size: 18),
                                  onPressed: () async {
                                    await widget.settings.deletePracticeSection(widget.filePath, sec.id);
                                    if (!mounted) return;
                                    if (_activeSection?.id == sec.id) {
                                      setState(() => _activeSection = null);
                                      widget.onSelectSection(null);
                                    }
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
