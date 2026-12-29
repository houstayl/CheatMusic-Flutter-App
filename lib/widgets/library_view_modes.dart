import 'package:material_ui/material_ui.dart';

import '../services/library_service.dart';
import '../services/settings_service.dart';
import '../theme/app_colors.dart';

/// Icon representing each [LibraryViewStyle] in menus and app-bar buttons.
IconData iconForLibraryViewStyle(LibraryViewStyle style) {
  return switch (style) {
    LibraryViewStyle.cards => Icons.view_agenda_outlined,
    LibraryViewStyle.compact => Icons.view_list_rounded,
    LibraryViewStyle.grid => Icons.grid_view_rounded,
    LibraryViewStyle.shelf => Icons.dashboard_outlined,
  };
}

String _formatFileSize(int bytes) {
  if (bytes <= 0) return '';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// Builds the active file-menu sliver(s) for [style] with zero ellipsis truncation and
/// responsive phone/tablet sizing.
List<Widget> buildLibraryItemsSlivers({
  required BuildContext context,
  required LibraryViewStyle style,
  required List<LibraryItem> items,
  required bool Function(String path) isFavorite,
  required ValueChanged<LibraryItem> onOpenItem,
  required ValueChanged<String> onToggleFavorite,
}) {
  return switch (style) {
    LibraryViewStyle.cards => [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          sliver: SliverList.separated(
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final item = items[index];
              return LibraryCardTile(
                item: item,
                isFavorite: isFavorite(item.path),
                onTap: () => onOpenItem(item),
                onToggleFavorite: item.type == LibraryItemType.folder
                    ? null
                    : () => onToggleFavorite(item.path),
              );
            },
          ),
        ),
      ],
    LibraryViewStyle.compact => [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          sliver: SliverList.separated(
            itemCount: items.length,
            separatorBuilder: (ctx, _) => Divider(
              height: 1,
              thickness: 1,
              color: Theme.of(ctx).dividerColor.withValues(alpha: 0.14),
            ),
            itemBuilder: (context, index) {
              final item = items[index];
              return _LibraryCompactRow(
                item: item,
                isFavorite: isFavorite(item.path),
                onTap: () => onOpenItem(item),
                onToggleFavorite: item.type == LibraryItemType.folder
                    ? null
                    : () => onToggleFavorite(item.path),
              );
            },
          ),
        ),
      ],
    LibraryViewStyle.grid => _buildResponsiveGridSlivers(
        context: context,
        items: items,
        isFavorite: isFavorite,
        onOpenItem: onOpenItem,
        onToggleFavorite: onToggleFavorite,
      ),
    LibraryViewStyle.shelf => _buildSplitShelfSlivers(
        context: context,
        items: items,
        isFavorite: isFavorite,
        onOpenItem: onOpenItem,
        onToggleFavorite: onToggleFavorite,
      ),
  };
}

List<Widget> _buildResponsiveGridSlivers({
  required BuildContext context,
  required List<LibraryItem> items,
  required bool Function(String path) isFavorite,
  required ValueChanged<LibraryItem> onOpenItem,
  required ValueChanged<String> onToggleFavorite,
}) {
  final width = MediaQuery.sizeOf(context).width;
  final columns = width >= 960 ? 4 : (width >= 600 ? 3 : 2);
  final rowCount = (items.length + columns - 1) ~/ columns;

  return [
    SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      sliver: SliverList.separated(
        itemCount: rowCount,
        separatorBuilder: (_, _) => const SizedBox(height: 10),
        itemBuilder: (context, rowIndex) {
          final start = rowIndex * columns;
          return IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var col = 0; col < columns; col++) ...[
                  if (col > 0) const SizedBox(width: 10),
                  Expanded(
                    child: (start + col) < items.length
                        ? _LibraryGridTile(
                            item: items[start + col],
                            isFavorite: isFavorite(items[start + col].path),
                            onTap: () => onOpenItem(items[start + col]),
                            onToggleFavorite: items[start + col].type == LibraryItemType.folder
                                ? null
                                : () => onToggleFavorite(items[start + col].path),
                          )
                        : const SizedBox.shrink(),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    ),
  ];
}

List<Widget> _buildSplitShelfSlivers({
  required BuildContext context,
  required List<LibraryItem> items,
  required bool Function(String path) isFavorite,
  required ValueChanged<LibraryItem> onOpenItem,
  required ValueChanged<String> onToggleFavorite,
}) {
  final theme = Theme.of(context);
  final folders = items.where((e) => e.type == LibraryItemType.folder).toList();
  final scores = items.where((e) => e.type != LibraryItemType.folder).toList();

  return [
    if (folders.isNotEmpty)
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.folder_outlined,
                    size: 15,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Folders (${folders.length})',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.4,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: folders.map((folder) {
                  return Material(
                    color: theme.colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(12),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: () => onOpenItem(folder),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: theme.colorScheme.primary.withValues(alpha: 0.30),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.folder_rounded,
                              size: 18,
                              color: theme.colorScheme.primary,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                folder.displayName,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 16,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ],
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
    if (scores.isNotEmpty) ...[
      SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, folders.isNotEmpty ? 12 : 12, 16, 6),
          child: Row(
            children: [
              const Icon(
                Icons.library_music_outlined,
                size: 15,
                color: AppColors.badgeCmusic,
              ),
              const SizedBox(width: 6),
              Text(
                'Scores (${scores.length})',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.4,
                ),
              ),
            ],
          ),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 12),
        sliver: SliverList.separated(
          itemCount: scores.length,
          separatorBuilder: (_, _) => const SizedBox(height: 6),
          itemBuilder: (context, index) {
            final item = scores[index];
            return _LibraryShelfScoreRow(
              item: item,
              isFavorite: isFavorite(item.path),
              onTap: () => onOpenItem(item),
              onToggleFavorite: () => onToggleFavorite(item.path),
            );
          },
        ),
      ),
    ],
  ];
}

/// Classic rounded card list tile (`LibraryViewStyle.cards`).
class LibraryCardTile extends StatelessWidget {
  final LibraryItem item;
  final bool isFavorite;
  final VoidCallback onTap;
  final VoidCallback? onToggleFavorite;

  const LibraryCardTile({
    super.key,
    required this.item,
    required this.isFavorite,
    required this.onTap,
    required this.onToggleFavorite,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isFolder = item.type == LibraryItemType.folder;
    final isCmusic = item.type == LibraryItemType.cmusic;
    final sizeText = _formatFileSize(item.sizeBytes);
    final subtitleParts = <String>[
      if (!isFolder) isCmusic ? '.cmusic' : 'PDF',
      if (sizeText.isNotEmpty) sizeText,
    ];

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: theme.colorScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Icon(
                isFolder
                    ? Icons.folder_rounded
                    : isCmusic
                        ? Icons.music_note_rounded
                        : Icons.picture_as_pdf_rounded,
                size: 22,
                color: isFolder
                    ? theme.colorScheme.primary
                    : isCmusic
                        ? AppColors.badgeCmusic
                        : AppColors.badgePdf,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      item.displayName,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        fontWeight: FontWeight.w500,
                        height: 1.3,
                      ),
                    ),
                    if (subtitleParts.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitleParts.join(' • '),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (onToggleFavorite != null)
                IconButton(
                  tooltip: isFavorite ? 'Remove from Favorites' : 'Add to Favorites',
                  visualDensity: VisualDensity.compact,
                  onPressed: onToggleFavorite,
                  icon: Icon(
                    isFavorite ? Icons.star_rounded : Icons.star_border_rounded,
                    size: 20,
                    color: isFavorite
                        ? AppColors.badgeFavorite
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                )
              else if (isFolder)
                Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// High-density row tile (`LibraryViewStyle.compact`).
class _LibraryCompactRow extends StatelessWidget {
  final LibraryItem item;
  final bool isFavorite;
  final VoidCallback onTap;
  final VoidCallback? onToggleFavorite;

  const _LibraryCompactRow({
    required this.item,
    required this.isFavorite,
    required this.onTap,
    required this.onToggleFavorite,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isFolder = item.type == LibraryItemType.folder;
    final isCmusic = item.type == LibraryItemType.cmusic;
    final accent = isFolder
        ? theme.colorScheme.primary
        : isCmusic
            ? AppColors.badgeCmusic
            : AppColors.badgePdf;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
        child: Row(
          children: [
            Icon(
              isFolder
                  ? Icons.folder_rounded
                  : isCmusic
                      ? Icons.music_note_rounded
                      : Icons.picture_as_pdf_rounded,
              size: 18,
              color: accent,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                item.displayName,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: isFolder ? FontWeight.w600 : FontWeight.w500,
                  height: 1.25,
                ),
              ),
            ),
            if (!isFolder) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  isCmusic ? 'CM' : 'PDF',
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
              ),
            ],
            if (onToggleFavorite != null)
              IconButton(
                tooltip: isFavorite ? 'Remove from Favorites' : 'Add to Favorites',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                onPressed: onToggleFavorite,
                icon: Icon(
                  isFavorite ? Icons.star_rounded : Icons.star_border_rounded,
                  size: 18,
                  color: isFavorite
                      ? AppColors.badgeFavorite
                      : theme.colorScheme.onSurfaceVariant,
                ),
              )
            else if (isFolder)
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: theme.colorScheme.onSurfaceVariant,
              ),
          ],
        ),
      ),
    );
  }
}

/// Visual multi-column tile card (`LibraryViewStyle.grid`).
class _LibraryGridTile extends StatelessWidget {
  final LibraryItem item;
  final bool isFavorite;
  final VoidCallback onTap;
  final VoidCallback? onToggleFavorite;

  const _LibraryGridTile({
    required this.item,
    required this.isFavorite,
    required this.onTap,
    required this.onToggleFavorite,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isFolder = item.type == LibraryItemType.folder;
    final isCmusic = item.type == LibraryItemType.cmusic;
    final accent = isFolder
        ? theme.colorScheme.primary
        : isCmusic
            ? AppColors.badgeCmusic
            : AppColors.badgePdf;
    final sizeText = _formatFileSize(item.sizeBytes);

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: theme.colorScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: accent.withValues(alpha: isFolder ? 0.35 : 0.18),
        ),
      ),
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.14),
              ),
              child: Row(
                children: [
                  Icon(
                    isFolder
                        ? Icons.folder_rounded
                        : isCmusic
                            ? Icons.music_note_rounded
                            : Icons.picture_as_pdf_rounded,
                    size: 20,
                    color: accent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      isFolder ? 'FOLDER' : (isCmusic ? '.CMUSIC' : 'PDF'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.5,
                        color: accent,
                      ),
                    ),
                  ),
                  if (onToggleFavorite != null)
                    InkResponse(
                      radius: 16,
                      onTap: onToggleFavorite,
                      child: Tooltip(
                        message: isFavorite ? 'Remove from Favorites' : 'Add to Favorites',
                        child: Icon(
                          isFavorite ? Icons.star_rounded : Icons.star_border_rounded,
                          size: 18,
                          color: isFavorite
                              ? AppColors.badgeFavorite
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  else if (isFolder)
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: accent,
                    ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      item.displayName,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        height: 1.28,
                      ),
                    ),
                    if (!isFolder && sizeText.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        sizeText,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Score row with colored left-edge stripe used in `LibraryViewStyle.shelf`.
class _LibraryShelfScoreRow extends StatelessWidget {
  final LibraryItem item;
  final bool isFavorite;
  final VoidCallback onTap;
  final VoidCallback onToggleFavorite;

  const _LibraryShelfScoreRow({
    required this.item,
    required this.isFavorite,
    required this.onTap,
    required this.onToggleFavorite,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isCmusic = item.type == LibraryItemType.cmusic;
    final accent = isCmusic ? AppColors.badgeCmusic : AppColors.badgePdf;
    final sizeText = _formatFileSize(item.sizeBytes);

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: theme.colorScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: InkWell(
        onTap: onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: accent, width: 4)),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 6, 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        item.displayName,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                          height: 1.3,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        [
                          isCmusic ? '.cmusic' : 'PDF',
                          if (sizeText.isNotEmpty) sizeText,
                        ].join(' • '),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: isFavorite ? 'Remove from Favorites' : 'Add to Favorites',
                  visualDensity: VisualDensity.compact,
                  onPressed: onToggleFavorite,
                  icon: Icon(
                    isFavorite ? Icons.star_rounded : Icons.star_border_rounded,
                    size: 20,
                    color: isFavorite
                        ? AppColors.badgeFavorite
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
