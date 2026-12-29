import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../services/external_link_service.dart';
import '../services/library_service.dart';
import '../services/settings_service.dart';
import '../theme/app_colors.dart';
import '../widgets/library_view_modes.dart';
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
  LibraryViewStyle _lastViewStyle = LibraryViewStyle.cards;
  LibraryColorTheme _lastColorTheme = LibraryColorTheme.midnightTeal;
  List<LibraryItem> _items = [];
  bool _loading = false;
  bool _importingZip = false;
  bool _exitDialogOpen = false;
  int _refreshSeq = 0;
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    _lastViewStyle = widget.settings.libraryViewStyle;
    _lastColorTheme = widget.settings.libraryColorTheme;
    widget.settings.libraryRevision.addListener(_onSettingsChanged);
    _syncInitialRoot();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    widget.settings.libraryRevision.removeListener(_onSettingsChanged);
    _searchController.dispose();
    super.dispose();
  }

  static bool _isStarterScoresDir(String path) {
    return path.endsWith('/Starter Scores') ||
        path.endsWith('\\Starter Scores') ||
        path == 'Starter Scores';
  }

  void _persistOpenFolder() {
    unawaited(
      widget.settings.setLastOpenFolder(
        rootDir: _activeRootDir,
        browseDir: _currentBrowseDir,
      ),
    );
  }

  String? _resolveInitialBrowseDir(String? activeRoot) {
    if (activeRoot == null) return null;
    final savedBrowse = widget.settings.lastBrowseDirectory;
    if (savedBrowse == null || savedBrowse.isEmpty) return activeRoot;
    if (!p.equals(savedBrowse, activeRoot) && !p.isWithin(activeRoot, savedBrowse)) {
      return activeRoot;
    }
    var candidate = savedBrowse;
    while (p.isWithin(activeRoot, candidate) && !Directory(candidate).existsSync()) {
      final parent = p.dirname(candidate);
      if (parent == candidate) break;
      candidate = parent;
    }
    if (Directory(candidate).existsSync()) return candidate;
    return activeRoot;
  }

  String? _selectPreferredRoot(List<String> roots) {
    if (roots.isEmpty) return null;
    final savedRoot = widget.settings.lastActiveRootDirectory;
    if (savedRoot != null && roots.contains(savedRoot)) {
      return savedRoot;
    }
    return roots.firstWhere(
      (d) => !_isStarterScoresDir(d),
      orElse: () => roots.first,
    );
  }

  void _onSettingsChanged() {
    final roots = widget.settings.rootDirectories;
    var rootsChanged = false;
    if (_activeRootDir == null && roots.isNotEmpty) {
      _activeRootDir = _selectPreferredRoot(roots);
      _currentBrowseDir = _resolveInitialBrowseDir(_activeRootDir);
      _persistOpenFolder();
      rootsChanged = true;
    } else if (_activeRootDir != null && !roots.contains(_activeRootDir)) {
      _activeRootDir = _selectPreferredRoot(roots);
      _currentBrowseDir = _resolveInitialBrowseDir(_activeRootDir);
      _persistOpenFolder();
      rootsChanged = true;
    }
    if (!rootsChanged &&
        (widget.settings.libraryViewStyle != _lastViewStyle ||
            widget.settings.libraryColorTheme != _lastColorTheme)) {
      _lastViewStyle = widget.settings.libraryViewStyle;
      _lastColorTheme = widget.settings.libraryColorTheme;
      if (mounted) setState(() {});
      return;
    }
    _lastViewStyle = widget.settings.libraryViewStyle;
    _lastColorTheme = widget.settings.libraryColorTheme;
    _refreshItems();
  }

  void _syncInitialRoot() {
    final roots = widget.settings.rootDirectories;
    if (roots.isNotEmpty) {
      _activeRootDir = _selectPreferredRoot(roots);
      _currentBrowseDir = _resolveInitialBrowseDir(_activeRootDir);
    }
    _refreshItems();
  }

  void _scheduleSearchRefresh() {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 180), () {
      if (mounted) unawaited(_refreshItems());
    });
  }

  Future<void> _refreshItems() async {
    final seq = ++_refreshSeq;
    if (mounted) {
      setState(() => _loading = true);
    }
    final query = _searchController.text.trim();
    final lowerQuery = query.toLowerCase();
    List<LibraryItem> loaded = [];

    try {
      if (_filter == LibraryFilter.recent) {
        final items = await Future.wait(
          widget.settings.recentFiles.map(LibraryService.itemFromFilePath),
        );
        for (final item in items) {
          if (item != null &&
              (query.isEmpty || item.name.toLowerCase().contains(lowerQuery))) {
            loaded.add(item);
          }
        }
      } else if (_filter == LibraryFilter.favorites) {
        final items = await Future.wait(
          widget.settings.favoriteFiles.map(LibraryService.itemFromFilePath),
        );
        for (final item in items) {
          if (item != null &&
              (query.isEmpty || item.name.toLowerCase().contains(lowerQuery))) {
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
      if (mounted && seq == _refreshSeq) {
        setState(() {
          _items = loaded;
          _loading = _importingZip;
        });
      }
    }
  }

  Future<void> _addRootFolder() async {
    final path = await LibraryService.pickRootDirectory();
    if (path == null || !mounted) return;
    await widget.settings.addRootDirectory(path);
    if (!mounted) return;
    setState(() {
      _activeRootDir = path;
      _currentBrowseDir = path;
      _filter = LibraryFilter.all;
    });
    _persistOpenFolder();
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

    setState(() {
      _importingZip = true;
      _loading = true;
    });
    try {
      String targetRoot;
      if (_activeRootDir != null) {
        targetRoot = _activeRootDir!;
      } else {
        final docsDir = await getApplicationDocumentsDirectory();
        if (!mounted) return;
        targetRoot = p.join(docsDir.path, 'CheatMusic Library');
        await widget.settings.addRootDirectory(targetRoot);
        if (!mounted) return;
        _activeRootDir = targetRoot;
      }

      final res = await LibraryService.extractZipBundle(
        zipPath: zipPath,
        destinationRoot: targetRoot,
      );
      if (!mounted) return;

      if (res.totalCount == 0) {
        setState(() {
          _importingZip = false;
          _loading = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No .cmusic or .pdf files were found inside that ZIP archive.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }

      setState(() {
        _importingZip = false;
        _currentBrowseDir = res.targetDirectory;
        _filter = LibraryFilter.all;
        _searchController.clear();
      });
      _persistOpenFolder();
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
        setState(() {
          _importingZip = false;
          _loading = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not import ZIP: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      _importingZip = false;
    }
  }

  void _openItem(LibraryItem item) {
    if (item.type == LibraryItemType.folder) {
      setState(() => _currentBrowseDir = item.path);
      _persistOpenFolder();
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
    _persistOpenFolder();
    _refreshItems();
  }

  void _goToRootFolder() {
    final targetRoot = _activeRootDir ?? _selectPreferredRoot(widget.settings.rootDirectories);
    final atRootAlready = targetRoot != null &&
        _currentBrowseDir != null &&
        p.equals(_currentBrowseDir!, targetRoot) &&
        _filter == LibraryFilter.all &&
        _searchController.text.isEmpty;
    if (atRootAlready) return;

    setState(() {
      _searchController.clear();
      _filter = LibraryFilter.all;
      if (targetRoot != null) {
        _activeRootDir = targetRoot;
        _currentBrowseDir = targetRoot;
      }
    });
    _persistOpenFolder();
    _refreshItems();
  }

  Future<void> _confirmExitApp() async {
    if (_exitDialogOpen || !mounted) return;
    _exitDialogOpen = true;
    try {
      final shouldExit = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Exit CheatMusic?'),
          content: const Text('Are you sure you want to close CheatMusic?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Exit'),
            ),
          ],
        ),
      );
      if (shouldExit == true && mounted) {
        if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        } else {
          await SystemNavigator.pop();
        }
      }
    } finally {
      _exitDialogOpen = false;
    }
  }

  void _openColorThemeSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => ListenableBuilder(
        listenable: widget.settings,
        builder: (ctx, _) {
          final current = widget.settings.libraryColorTheme;
          final sheetTheme = Theme.of(ctx);
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(ctx).height * 0.80,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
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
                          color: sheetTheme.colorScheme.onSurfaceVariant.withValues(alpha: 0.35),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Text(
                      'File Menu Color Scheme',
                      style: sheetTheme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Choose the color palette for your score library',
                      style: sheetTheme.textTheme.bodySmall?.copyWith(
                        color: sheetTheme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 14),
                    for (final option in LibraryColorTheme.values) ...[
                      Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        color: option == current
                            ? sheetTheme.colorScheme.primaryContainer.withValues(alpha: 0.35)
                            : sheetTheme.colorScheme.surfaceContainerHigh,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: BorderSide(
                            color: option == current
                                ? sheetTheme.colorScheme.primary
                                : Colors.transparent,
                            width: 1.5,
                          ),
                        ),
                        child: ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          leading: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: option.scaffoldBackground,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: option.seedColor,
                                width: 2.2,
                              ),
                            ),
                            child: Center(
                              child: Container(
                                width: 14,
                                height: 14,
                                decoration: BoxDecoration(
                                  color: option.seedColor,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                          ),
                          title: Text(
                            option.label,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          trailing: option == current
                              ? Icon(Icons.check_circle_rounded, color: sheetTheme.colorScheme.primary)
                              : null,
                          onTap: () => unawaited(widget.settings.setLibraryColorTheme(option)),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  void _openComposersStore() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => const ComposersStoreScreen(),
      ),
    );
  }

  void _switchRootFolder(String dir) {
    setState(() {
      _activeRootDir = dir;
      _currentBrowseDir = dir;
      _filter = LibraryFilter.all;
    });
    _persistOpenFolder();
    _refreshItems();
  }

  List<({String label, String path})> _breadcrumbSegments() {
    final current = _currentBrowseDir;
    if (current == null) return const [];
    final root = _activeRootDir;
    String nameFor(String dir) {
      final base = p.basename(dir);
      return base.isEmpty ? dir : base;
    }

    if (root == null || p.equals(current, root) || !p.isWithin(root, current)) {
      return [(label: nameFor(current), path: current)];
    }

    final rel = p.relative(current, from: root);
    final parts = p.split(rel).where((s) => s.isNotEmpty && s != '.').toList();
    final segments = <({String label, String path})>[
      (label: nameFor(root), path: root),
    ];
    var running = root;
    for (final part in parts) {
      running = p.join(running, part);
      segments.add((label: part, path: running));
    }
    return segments;
  }

  Widget _buildBreadcrumbBar(ThemeData theme, {required bool canGoUp}) {
    final segments = _breadcrumbSegments();
    final roots = widget.settings.rootDirectories;
    final hasMultipleRoots = roots.length > 1;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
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
            ),
          if (hasMultipleRoots)
            PopupMenuButton<String>(
              tooltip: 'Switch Library Folder',
              padding: EdgeInsets.zero,
              onSelected: (value) {
                if (value == '__add_folder__') {
                  _addRootFolder();
                } else {
                  _switchRootFolder(value);
                }
              },
              itemBuilder: (ctx) => [
                ...roots.map((dir) {
                  final active = dir == _activeRootDir;
                  final label = p.basename(dir).isEmpty ? dir : p.basename(dir);
                  return PopupMenuItem<String>(
                    value: dir,
                    child: Row(
                      children: [
                        Icon(
                          Icons.folder_rounded,
                          size: 18,
                          color: active
                              ? theme.colorScheme.primary
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            label,
                            style: active
                                ? const TextStyle(fontWeight: FontWeight.w600)
                                : null,
                          ),
                        ),
                        if (active)
                          Icon(
                            Icons.check_rounded,
                            size: 16,
                            color: theme.colorScheme.primary,
                          ),
                      ],
                    ),
                  );
                }),
                const PopupMenuDivider(),
                const PopupMenuItem<String>(
                  value: '__add_folder__',
                  child: Row(
                    children: [
                      Icon(Icons.create_new_folder_outlined, size: 18),
                      SizedBox(width: 10),
                      Text('Add Folder...'),
                    ],
                  ),
                ),
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.folder_open_rounded,
                      size: 18,
                      color: theme.colorScheme.primary,
                    ),
                    Icon(
                      Icons.arrow_drop_down_rounded,
                      size: 18,
                      color: theme.colorScheme.primary,
                    ),
                  ],
                ),
              ),
            )
          else if (!canGoUp)
            Padding(
              padding: const EdgeInsets.only(left: 4),
              child: Icon(
                Icons.folder_open_rounded,
                size: 18,
                color: theme.colorScheme.primary,
              ),
            ),
          const SizedBox(width: 6),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              reverse: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < segments.length; i++) ...[
                    if (i > 0)
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.65),
                      ),
                    if (i == segments.length - 1)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Text(
                          segments[i].label,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      )
                    else
                      Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () {
                            setState(() => _currentBrowseDir = segments[i].path);
                            _persistOpenFolder();
                            _refreshItems();
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                            child: Text(
                              segments[i].label,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ],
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
                          _persistOpenFolder();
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
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (canGoUp) {
          _navigateUp();
        } else {
          unawaited(_confirmExitApp());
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
              title: Tooltip(
                message: 'Go to Root Folder',
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: _goToRootFolder,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                    child: Row(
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
                  ),
                ),
              ),
              actions: [
                PopupMenuButton<LibraryViewStyle>(
                  tooltip: 'Switch File Menu Layout',
                  icon: Icon(iconForLibraryViewStyle(widget.settings.libraryViewStyle)),
                  initialValue: widget.settings.libraryViewStyle,
                  onSelected: (style) => unawaited(widget.settings.setLibraryViewStyle(style)),
                  itemBuilder: (ctx) => LibraryViewStyle.values.map((style) {
                    final active = style == widget.settings.libraryViewStyle;
                    return PopupMenuItem<LibraryViewStyle>(
                      value: style,
                      child: Row(
                        children: [
                          Icon(
                            iconForLibraryViewStyle(style),
                            size: 20,
                            color: active
                                ? theme.colorScheme.primary
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              style.label,
                              style: active
                                  ? const TextStyle(fontWeight: FontWeight.w700)
                                  : null,
                            ),
                          ),
                          if (active)
                            Icon(
                              Icons.check_rounded,
                              size: 16,
                              color: theme.colorScheme.primary,
                            ),
                        ],
                      ),
                    );
                  }).toList(),
                ),
                PopupMenuButton<String>(
                  tooltip: 'More Options',
                  icon: const Icon(Icons.more_vert_rounded),
                  onSelected: (value) {
                    switch (value) {
                      case 'color_scheme':
                        _openColorThemeSheet();
                      case 'store':
                        _openComposersStore();
                      case 'open_file':
                        _openSingleFile();
                      case 'import_zip':
                        _importZipBundle();
                      case 'folders':
                        _manageFolders();
                      case 'community':
                        ExternalLinkService.showLinksSheet(context);
                    }
                  },
                  itemBuilder: (context) => [
                    PopupMenuItem<String>(
                      value: 'color_scheme',
                      child: Row(
                        children: [
                          Icon(
                            Icons.palette_outlined,
                            size: 20,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              'Color Scheme (${widget.settings.libraryColorTheme.label})',
                            ),
                          ),
                        ],
                      ),
                    ),
                    const PopupMenuDivider(),
                    const PopupMenuItem<String>(
                      value: 'store',
                      child: Row(
                        children: [
                          Icon(Icons.storefront_outlined, size: 20),
                          SizedBox(width: 12),
                          Expanded(child: Text('Composers Store')),
                        ],
                      ),
                    ),
                    const PopupMenuItem<String>(
                      value: 'open_file',
                      child: Row(
                        children: [
                          Icon(Icons.file_open_outlined, size: 20),
                          SizedBox(width: 12),
                          Expanded(child: Text('Open Single File')),
                        ],
                      ),
                    ),
                    const PopupMenuItem<String>(
                      value: 'import_zip',
                      child: Row(
                        children: [
                          Icon(Icons.folder_zip_outlined, size: 20),
                          SizedBox(width: 12),
                          Expanded(child: Text('Import .zip')),
                        ],
                      ),
                    ),
                    const PopupMenuItem<String>(
                      value: 'folders',
                      child: Row(
                        children: [
                          Icon(Icons.folder_outlined, size: 20),
                          SizedBox(width: 12),
                          Expanded(child: Text('Library Folders')),
                        ],
                      ),
                    ),
                    const PopupMenuItem<String>(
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
                          onChanged: (_) => _scheduleSearchRefresh(),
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
                    _buildBreadcrumbBar(theme, canGoUp: canGoUp),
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
              ...buildLibraryItemsSlivers(
                context: context,
                style: widget.settings.libraryViewStyle,
                items: _items,
                isFavorite: widget.settings.isFavorite,
                onOpenItem: _openItem,
                onToggleFavorite: (path) => unawaited(widget.settings.toggleFavorite(path)),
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
