import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../theme/app_colors.dart';

/// Lightweight modal bottom sheet opened by tapping the score title in the reader,
/// allowing instant navigation to adjacent or nearby scores without returning to the library.
class ScoreSwitcherSheet extends StatefulWidget {
  final List<String> scorePaths;
  final String currentPath;
  final ValueChanged<String> onSelectPath;

  const ScoreSwitcherSheet({
    super.key,
    required this.scorePaths,
    required this.currentPath,
    required this.onSelectPath,
  });

  @override
  State<ScoreSwitcherSheet> createState() => _ScoreSwitcherSheetState();
}

class _ScoreSwitcherSheetState extends State<ScoreSwitcherSheet> {
  final ScrollController _scrollController = ScrollController();

  int get _currentIndex =>
      widget.scorePaths.indexWhere((path) => p.equals(path, widget.currentPath));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final idx = _currentIndex;
      if (idx > 2) {
        // Approximate item height ~56px so the active score opens near the top.
        final target = ((idx - 2) * 56.0).clamp(
          0.0,
          _scrollController.position.maxScrollExtent,
        );
        _scrollController.jumpTo(target);
      }
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _select(String path) {
    Navigator.of(context).pop();
    if (!p.equals(path, widget.currentPath)) {
      widget.onSelectPath(path);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final idx = _currentIndex;
    final hasPrev = idx > 0;
    final hasNext = idx >= 0 && idx < widget.scorePaths.length - 1;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.72;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 10),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Switch Score',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (idx >= 0)
                          Text(
                            '${idx + 1} of ${widget.scorePaths.length}',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Previous Score',
                    visualDensity: VisualDensity.compact,
                    onPressed: hasPrev ? () => _select(widget.scorePaths[idx - 1]) : null,
                    icon: const Icon(Icons.skip_previous_rounded),
                  ),
                  IconButton(
                    tooltip: 'Next Score',
                    visualDensity: VisualDensity.compact,
                    onPressed: hasNext ? () => _select(widget.scorePaths[idx + 1]) : null,
                    icon: const Icon(Icons.skip_next_rounded),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: ListView.separated(
                controller: _scrollController,
                shrinkWrap: widget.scorePaths.length <= 12,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                itemCount: widget.scorePaths.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (context, index) {
                  final path = widget.scorePaths[index];
                  final isCurrent = index == idx;
                  final ext = p.extension(path).toLowerCase();
                  final isCmusic = ext == '.cmusic';
                  final name = p.basenameWithoutExtension(path);

                  return Material(
                    color: isCurrent
                        ? theme.colorScheme.primaryContainer.withValues(alpha: 0.38)
                        : theme.colorScheme.surfaceContainerHigh,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                      side: BorderSide(
                        color: isCurrent ? theme.colorScheme.primary : Colors.transparent,
                        width: 1.3,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () => _select(path),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        child: Row(
                          children: [
                            Icon(
                              isCmusic
                                  ? Icons.music_note_rounded
                                  : Icons.picture_as_pdf_rounded,
                              size: 20,
                              color: isCurrent
                                  ? theme.colorScheme.primary
                                  : isCmusic
                                      ? AppColors.badgeCmusic
                                      : AppColors.badgePdf,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                name,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w500,
                                  color: isCurrent
                                      ? theme.colorScheme.onSurface
                                      : theme.colorScheme.onSurface.withValues(alpha: 0.9),
                                  height: 1.25,
                                ),
                              ),
                            ),
                            if (isCurrent) ...[
                              const SizedBox(width: 8),
                              Icon(
                                Icons.check_circle_rounded,
                                size: 18,
                                color: theme.colorScheme.primary,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
