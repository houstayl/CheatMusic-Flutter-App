import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../services/external_link_service.dart';
import '../services/library_service.dart';
import '../services/settings_service.dart';
import 'cmusic_reader_screen.dart';
import 'composers_store_screen.dart';
import 'pdf_reader_screen.dart';

enum LibraryFilter { all, recent, favorites, cmusicOnly, pdfOnly }

/// Main sheet music library screen with root folder browsing, search, and filters.
class LibraryScreen extends StatefulWidget {
  final AppSettings settings;

  const LibraryScreen({super.key, required this.settings});

  @override
  State<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends State<LibraryScreen> {
  final TextEditingController _searchController = TextEditingController();
  LibraryFilter _filter = LibraryFilter.all;
  String? _activeRootDir;
  String? _currentBrowseDir;
  List<LibraryItem> _items = [];
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    widget.settings.addListener(_onSettingsChanged);
    _syncInitialRoot();
  }

  @override
  void dispose() {
    widget.settings.removeListener(_onSettingsChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onSettingsChanged() {
    if (_activeRootDir == null && widget.settings.rootDirectories.isNotEmpty) {
      _activeRootDir = widget.settings.rootDirectories.first;
      _currentBrowseDir = _activeRootDir;
    } else if (_activeRootDir != null &&
        !widget.settings.rootDirectories.contains(_activeRootDir)) {
      _activeRootDir = widget.settings.rootDirectories.isNotEmpty
          ? widget.settings.rootDirectories.first
          : null;
      _currentBrowseDir = _activeRootDir;
    }
    _refreshItems();
  }

  void _syncInitialRoot() {
    if (widget.settings.rootDirectories.isNotEmpty) {
      _activeRootDir = widget.settings.rootDirectories.first;
      _currentBrowseDir = _activeRootDir;
    }
    _refreshItems();
  }

  Future<void> _refreshItems() async {
    setState(() => _loading = true);
    final query = _searchController.text.trim();
    List<LibraryItem> loaded = [];

    try {
      if (_filter == LibraryFilter.recent) {
        for (final path in widget.settings.recentFiles) {
          final item = await LibraryService.itemFromFilePath(path);
          if (item != null &&
              (query.isEmpty ||
                  item.name.toLowerCase().contains(query.toLowerCase()))) {
            loaded.add(item);
          }
        }
      } else if (_filter == LibraryFilter.favorites) {
        for (final path in widget.settings.favoriteFiles) {
          final item = await LibraryService.itemFromFilePath(path);
          if (item != null &&
              (query.isEmpty ||
                  item.name.toLowerCase().contains(query.toLowerCase()))) {
            loaded.add(item);
          }
        }
        loaded.sort((a, b) => LibraryService.compareItems(a, b, foldersFirst: false));
      } else if (query.isNotEmpty ||
          _filter == LibraryFilter.cmusicOnly ||
          _filter == LibraryFilter.pdfOnly) {
        final roots = _activeRootDir != null
            ? [_activeRootDir!]
            : widget.settings.rootDirectories;
        loaded = await LibraryService.scanAllFiles(roots, query: query);
        if (_filter == LibraryFilter.cmusicOnly) {
          loaded = loaded.where((e) => e.type == LibraryItemType.cmusic).toList();
        } else if (_filter == LibraryFilter.pdfOnly) {
          loaded = loaded.where((e) => e.type == LibraryItemType.pdf).toList();
        }
      } else if (_currentBrowseDir != null) {
        loaded = await LibraryService.listDirectory(_currentBrowseDir!);
      }
    } finally {
      if (mounted) {
        setState(() {
          _items = loaded;
          _loading = false;
        });
      }
    }
  }

  Future<void> _addRootFolder() async {
    final path = await LibraryService.pickRootDirectory();
    if (path == null) return;
    await widget.settings.addRootDirectory(path);
    setState(() {
      _activeRootDir = path;
      _currentBrowseDir = path;
      _filter = LibraryFilter.all;
    });
    await _refreshItems();
  }

  Future<void> _openSingleFile() async {
    final path = await LibraryService.pickSingleFile();
    if (path == null || !mounted) return;
    _openFilePath(path);
  }

  Future<void> _importZipBundle() async {
    final zipPath = await LibraryService.pickZipFile();
    if (zipPath == null || !mounted) return;

    setState(() => _loading = true);
    try {
      String targetRoot;
      if (_activeRootDir != null) {
        targetRoot = _activeRootDir!;
      } else {
        final docsDir = await getApplicationDocumentsDirectory();
        targetRoot = p.join(docsDir.path, 'CheatMusic Library');
        await widget.settings.addRootDirectory(targetRoot);
        _activeRootDir = targetRoot;
      }

      final res = await LibraryService.extractZipBundle(
        zipPath: zipPath,
        destinationRoot: targetRoot,
      );
      if (!mounted) return;

      if (res.totalCount == 0) {
        setState(() => _loading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No .cmusic or .pdf files were found inside that ZIP archive.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }

      setState(() {
        _currentBrowseDir = res.targetDirectory;
        _filter = LibraryFilter.all;
        _searchController.clear();
      });
      await _refreshItems();
      if (mounted) {
        final packName = p.basename(res.targetDirectory);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Imported ${res.totalCount} score${res.totalCount == 1 ? '' : 's'} into "$packName".',
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _loading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not import ZIP: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  void _openItem(LibraryItem item) {
    if (item.type == LibraryItemType.folder) {
      setState(() => _currentBrowseDir = item.path);
      _refreshItems();
      return;
    }
    final siblingScores = _items
        .where((e) => e.type != LibraryItemType.folder)
        .map((e) => e.path)
        .toList();
    _openFilePath(item.path, siblingPaths: siblingScores);
  }

  void _openFilePath(String path, {List<String>? siblingPaths}) {
    final ext = p.extension(path).toLowerCase();
    if (ext == '.cmusic') {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => CmusicReaderScreen(
            filePath: path,
            settings: widget.settings,
            siblingPaths: siblingPaths,
          ),
        ),
      );
    } else if (ext == '.pdf') {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => PdfReaderScreen(
            filePath: path,
            settings: widget.settings,
            siblingPaths: siblingPaths,
          ),
        ),
      );
    }
  }

  void _navigateUp() {
    if (_currentBrowseDir == null || _activeRootDir == null) return;
    if (p.equals(_currentBrowseDir!, _activeRootDir!)) return;
    setState(() => _currentBrowseDir = p.dirname(_currentBrowseDir!));
    _refreshItems();
  }

  void _openComposersStore() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => const ComposersStoreScreen(),
      ),
    );
  }

  void _manageFolders() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => ListenableBuilder(
        listenable: widget.settings,
        builder: (ctx, _) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.75,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Library Folders',
                          style: Theme.of(ctx)
                              .textTheme
                              .titleLarge
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: () async {
                          Navigator.of(ctx).pop();
                          await _addRootFolder();
                        },
                        icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                        label: const Text('Add Folder'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (widget.settings.rootDirectories.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 16),
                      child: Text('No folders added yet.'),
                    )
                  else
                    ...widget.settings.rootDirectories.map((dir) {
                      final active = dir == _activeRootDir;
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.folder_rounded,
                          color: active
                              ? Theme.of(ctx).colorScheme.primary
                              : Theme.of(ctx).colorScheme.onSurfaceVariant,
                        ),
                        title: Text(p.basename(dir)),
                        subtitle: Text(dir),
                        selected: active,
                        onTap: () {
                          setState(() {
                            _activeRootDir = dir;
                            _currentBrowseDir = dir;
                            _filter = LibraryFilter.all;
                          });
                          Navigator.of(ctx).pop();
                          _refreshItems();
                        },
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => widget.settings.removeRootDirectory(dir),
                        ),
                      );
                    }),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final hasRoots = widget.settings.rootDirectories.isNotEmpty;
    final canGoUp = _filter == LibraryFilter.all &&
        _searchController.text.trim().isEmpty &&
        _currentBrowseDir != null &&
        _activeRootDir != null &&
        !p.equals(_currentBrowseDir!, _activeRootDir!);

    return PopScope(
      canPop: !canGoUp,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && canGoUp) {
          _navigateUp();
        }
      },
      child: Scaffold(
      body: RefreshIndicator(
        onRefresh: _refreshItems,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverAppBar(
              floating: true,
              snap: true,
              title: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Image.asset(
                    'assets/images/cheatmusic_app_icon.png',
                    width: 26,
                    height: 26,
                    filterQuality: FilterQuality.medium,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                  const SizedBox(width: 8),
                  const Flexible(
                    child: Text(
                      'CheatMusic',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              actions: [
                PopupMenuButton<String>(
                  tooltip: 'More Options',
                  icon: const Icon(Icons.more_vert_rounded),
                  onSelected: (value) {
                    switch (value) {
                      case 'store':
                        _openComposersStore();
                      case 'open_file':
                        _openSingleFile();
                      case 'folders':
                        _manageFolders();
                      case 'community':
                        ExternalLinkService.showLinksSheet(context);
                    }
                  },
                  itemBuilder: (context) => const [
                    PopupMenuItem<String>(
                      value: 'store',
                      child: Row(
                        children: [
                          Icon(Icons.storefront_outlined, size: 20),
                          SizedBox(width: 12),
                          Expanded(child: Text('Composers Store')),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'open_file',
                      child: Row(
                        children: [
                          Icon(Icons.file_open_outlined, size: 20),
                          SizedBox(width: 12),
                          Expanded(child: Text('Open Single File')),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'folders',
                      child: Row(
                        children: [
                          Icon(Icons.folder_outlined, size: 20),
                          SizedBox(width: 12),
                          Expanded(child: Text('Library Folders')),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'community',
                      child: Row(
                        children: [
                          Icon(Icons.favorite_outline_rounded, size: 20),
                          SizedBox(width: 12),
                          Expanded(child: Text('CheatMusic Community')),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(width: 4),
              ],
            ),

            // First-launch prompt + Search, Filter chips, and Folder breadcrumb collapse smoothly on scroll
            SliverToBoxAdapter(
              child: Column(
                children: [
                  if (hasRoots && !widget.settings.hasSelectedUserRootDirectory)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      child: _buildSelectRootDirectoryBanner(context),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: Column(
                      children: [
                        TextField(
                          controller: _searchController,
                          onChanged: (_) => _refreshItems(),
                          decoration: InputDecoration(
                            hintText: 'Search scores by title...',
                            prefixIcon: const Icon(Icons.search_rounded),
                            suffixIcon: _searchController.text.isNotEmpty
                                ? IconButton(
                                    icon: const Icon(Icons.clear_rounded),
                                    onPressed: () {
                                      _searchController.clear();
                                      _refreshItems();
                                    },
                                  )
                                : null,
                            filled: true,
                            fillColor: theme.colorScheme.surfaceContainerHigh,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(14),
                              borderSide: BorderSide.none,
                            ),
                            contentPadding:
                                const EdgeInsets.symmetric(vertical: 0, horizontal: 16),
                          ),
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                _filterChip('All', LibraryFilter.all),
                                _filterChip('Recent', LibraryFilter.recent),
                                _filterChip('Favorites', LibraryFilter.favorites),
                                _filterChip('.cmusic', LibraryFilter.cmusicOnly),
                                _filterChip('.pdf', LibraryFilter.pdfOnly),
                                ActionChip(
                                  avatar: const Icon(Icons.folder_zip_outlined, size: 16),
                                  label: const Text('Import .zip'),
                                  visualDensity: VisualDensity.compact,
                                  onPressed: _importZipBundle,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_filter == LibraryFilter.all &&
                      _searchController.text.trim().isEmpty &&
                      _currentBrowseDir != null)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerLow,
                        border: Border(
                          top: BorderSide(color: theme.dividerColor.withValues(alpha: 0.15)),
                          bottom: BorderSide(color: theme.dividerColor.withValues(alpha: 0.15)),
                        ),
                      ),
                      child: Row(
                        children: [
                          if (canGoUp)
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              tooltip: 'Up one folder',
                              icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                              onPressed: _navigateUp,
                            )
                          else
                            Icon(
                              Icons.folder_open_rounded,
                              size: 18,
                              color: theme.colorScheme.primary,
                            ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _currentBrowseDir!,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: 'Refresh folder',
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            onPressed: _refreshItems,
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),

            // Main content sliver
            if (!hasRoots &&
                _filter != LibraryFilter.recent &&
                _filter != LibraryFilter.favorites)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _buildEmptyOnboarding(context),
              )
            else if (_loading)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_items.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.library_music_outlined,
                          size: 52,
                          color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'No matching .cmusic or .pdf files',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 8),
                        TextButton.icon(
                          onPressed: _openSingleFile,
                          icon: const Icon(Icons.file_open_outlined),
                          label: const Text('Open a file directly'),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else ...[
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                sliver: SliverList.separated(
                  itemCount: _items.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final item = _items[index];
                    return _LibraryListTile(
                      item: item,
                      isFavorite: widget.settings.isFavorite(item.path),
                      onTap: () => _openItem(item),
                      onToggleFavorite: item.type == LibraryItemType.folder
                          ? null
                          : () => widget.settings.toggleFavorite(item.path),
                    );
                  },
                ),
              ),
              const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(16, 8, 16, 28),
                  child: CheatMusicLinksSection(compact: true),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
    );
  }

  Widget _filterChip(String label, LibraryFilter value) {
    final selected = _filter == value;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        onSelected: (_) {
          setState(() => _filter = value);
          _refreshItems();
        },
        visualDensity: VisualDensity.compact,
      ),
    );
  }

  Widget _buildSelectRootDirectoryBanner(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer.withValues(alpha: 0.28),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: theme.colorScheme.primary.withValues(alpha: 0.75),
          width: 1.5,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.create_new_folder_rounded,
                  color: theme.colorScheme.primary,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Select Your Root Directory',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Choose the folder on your device containing your .cmusic and .pdf sheet music. '
            'You are currently viewing the 8 included starter scores.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _addRootFolder,
              icon: const Icon(Icons.folder_open_rounded),
              label: const Text('Select Root Directory'),
              style: FilledButton.styleFrom(
                minimumSize: const Size(double.infinity, 44),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyOnboarding(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: Image.asset(
                  'assets/images/cheatmusic_app_icon.png',
                  width: 72,
                  height: 72,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (_, _, _) => Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primaryContainer.withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Icon(
                      Icons.library_music_rounded,
                      size: 38,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Text(
                'Select Your Root Directory',
                textAlign: TextAlign.center,
                style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 10),
              Text(
                'Choose the root directory containing your .cmusic and .pdf scores. '
                'Subfolders and search are indexed automatically offline.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _addRootFolder,
                icon: const Icon(Icons.folder_open_rounded),
                label: const Text('Select Root Directory'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(220, 48),
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _openSingleFile,
                icon: const Icon(Icons.file_open_outlined),
                label: const Text('Open Single File'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(220, 44),
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _importZipBundle,
                icon: const Icon(Icons.folder_zip_outlined),
                label: const Text('Import .zip Pack'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(220, 44),
                ),
              ),
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: _openComposersStore,
                icon: const Icon(Icons.storefront_outlined),
                label: const Text('Composers Store'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(220, 44),
                ),
              ),
              const SizedBox(height: 24),
              const CheatMusicLinksSection(compact: true),
            ],
          ),
        ),
      ),
    );
  }
}

class _LibraryListTile extends StatelessWidget {
  final LibraryItem item;
  final bool isFavorite;
  final VoidCallback onTap;
  final VoidCallback? onToggleFavorite;

  const _LibraryListTile({
    required this.item,
    required this.isFavorite,
    required this.onTap,
    required this.onToggleFavorite,
  });

  String _formatSize(int bytes) {
    if (bytes <= 0) return '';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isFolder = item.type == LibraryItemType.folder;
    final isCmusic = item.type == LibraryItemType.cmusic;
    final sizeText = _formatSize(item.sizeBytes);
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
                        ? const Color(0xFF4DB6AC)
                        : const Color(0xFFE57373),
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
                        ? const Color(0xFFFFD54F)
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
