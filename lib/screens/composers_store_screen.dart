import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../models/composer_pack.dart';
import '../services/composer_catalog_service.dart';
import '../services/external_link_service.dart';

/// Browse composer `.cmusic` bundles and open their product pages on cheatmusic.org.
///
/// Loads cached/bundled composers immediately and silently refreshes from the remote JSON
/// catalog at [ComposerCatalogService.defaultCatalogUrl] (with pull-to-refresh support).
class ComposersStoreScreen extends StatefulWidget {
  final List<ComposerPack>? packs;
  final ComposerCatalogService? catalogService;
  final bool autoFetchRemote;

  const ComposersStoreScreen({
    super.key,
    this.packs,
    this.catalogService,
    this.autoFetchRemote = true,
  });

  @override
  State<ComposersStoreScreen> createState() => _ComposersStoreScreenState();
}

class _ComposersStoreScreenState extends State<ComposersStoreScreen> {
  final TextEditingController _searchController = TextEditingController();
  late final ComposerCatalogService _catalogService;
  late List<ComposerPack> _packs;
  ComposerCatalogSource _source = ComposerCatalogSource.bundled;
  bool _refreshing = false;
  ComposerEra? _selectedEra;

  @override
  void initState() {
    super.initState();
    _catalogService = widget.catalogService ?? ComposerCatalogService();
    _packs = widget.packs ?? kComposerPacks;
    if (widget.packs == null) {
      unawaited(_loadCatalog());
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog() async {
    final cached = await _catalogService.loadCachedOrBundled();
    if (mounted) {
      setState(() {
        _packs = cached.packs;
        _source = cached.source;
      });
    }
    if (widget.autoFetchRemote) {
      await _refreshRemote();
    }
  }

  Future<void> _refreshRemote() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      final fresh = await _catalogService.fetchRemote();
      if (mounted) {
        setState(() {
          _packs = fresh.packs;
          _source = fresh.source;
        });
      }
    } finally {
      if (mounted) {
        setState(() => _refreshing = false);
      }
    }
  }

  List<ComposerPack> get _filteredPacks {
    final query = _searchController.text.trim().toLowerCase();
    return _packs.where((pack) {
      if (_selectedEra != null && pack.era != _selectedEra) {
        return false;
      }
      if (query.isEmpty) return true;
      return pack.name.toLowerCase().contains(query) ||
          pack.summary.toLowerCase().contains(query) ||
          pack.era.label.toLowerCase().contains(query);
    }).toList(growable: false);
  }

  Color _eraAccent(ComposerEra era) {
    switch (era) {
      case ComposerEra.baroque:
        return const Color(0xFFFFB74D);
      case ComposerEra.classical:
        return const Color(0xFF4FC3F7);
      case ComposerEra.romantic:
        return const Color(0xFFBA68C8);
      case ComposerEra.modern:
        return const Color(0xFF4DB6AC);
      case ComposerEra.other:
        return const Color(0xFF90A4AE);
    }
  }

  String _initials(String name) {
    final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
    return '${parts.first[0]}${parts.last[0]}'.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final visiblePacks = _filteredPacks;

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: _refreshRemote,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverAppBar(
              floating: true,
              snap: true,
              title: const Text(
                'Composers Store',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              actions: [
                if (_refreshing)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 12),
                    child: Center(
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  )
                else
                  IconButton(
                    tooltip: 'Refresh Catalog',
                    icon: const Icon(Icons.refresh_rounded),
                    onPressed: _refreshRemote,
                  ),
                IconButton(
                  tooltip: 'Visit cheatmusic.org',
                  icon: const Icon(Icons.open_in_browser_rounded),
                  onPressed: () =>
                      ExternalLinkService.openUrl(context, ExternalLinkService.websiteUrl),
                ),
                const SizedBox(width: 4),
              ],
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: theme.colorScheme.primary.withValues(alpha: 0.25),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.storefront_rounded,
                            color: theme.colorScheme.primary,
                            size: 22,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      '${_packs.length} Composer Collections',
                                      style: theme.textTheme.titleSmall?.copyWith(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    if (_source == ComposerCatalogSource.remote)
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 1.5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: const Color(0x2600E676),
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                        child: const Text(
                                          'Live',
                                          style: TextStyle(
                                            color: Color(0xFF00E676),
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'Pick a composer to view their complete .cmusic bundle on cheatmusic.org. '
                                  'Use Import .zip in your Library to unpack downloads straight into the app.',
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
                    const SizedBox(height: 12),
                    TextField(
                      controller: _searchController,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        hintText: 'Search composers...',
                        prefixIcon: const Icon(Icons.search_rounded),
                        suffixIcon: _searchController.text.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear_rounded),
                                onPressed: () {
                                  _searchController.clear();
                                  setState(() {});
                                },
                              )
                            : null,
                        filled: true,
                        fillColor: theme.colorScheme.surfaceContainerHigh,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: BorderSide.none,
                        ),
                        contentPadding: const EdgeInsets.symmetric(vertical: 0, horizontal: 16),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _eraChip('All (${_packs.length})', null),
                            for (final era in ComposerEra.values)
                              if (_packs.any((p) => p.era == era)) _eraChip(era.label, era),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (visiblePacks.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.music_off_rounded,
                          size: 48,
                          color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'No composers match your filter',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 8),
                        TextButton(
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _selectedEra = null);
                          },
                          child: const Text('Reset Filters'),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                sliver: SliverList.separated(
                  itemCount: visiblePacks.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final pack = visiblePacks[index];
                    final accent = _eraAccent(pack.era);
                    return _ComposerPackCard(
                      pack: pack,
                      initials: _initials(pack.name),
                      accentColor: accent,
                      onOpen: () => ExternalLinkService.openUrl(context, pack.productUrl),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _eraChip(String label, ComposerEra? era) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: _selectedEra == era,
        onSelected: (_) => setState(() => _selectedEra = era),
        visualDensity: VisualDensity.compact,
      ),
    );
  }
}

class _ComposerPackCard extends StatelessWidget {
  final ComposerPack pack;
  final String initials;
  final Color accentColor;
  final VoidCallback onOpen;

  const _ComposerPackCard({
    required this.pack,
    required this.initials,
    required this.accentColor,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final description =
        pack.statsDescription.isNotEmpty ? pack.statsDescription : pack.summary;

    final initialsPlaceholder = Container(
      width: 52,
      height: 66,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: accentColor.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        initials,
        style: theme.textTheme.titleSmall?.copyWith(
          color: accentColor,
          fontWeight: FontWeight.w700,
        ),
      ),
    );

    final leadingCover = pack.imageUrl != null
        ? ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.network(
              pack.imageUrl!,
              width: 52,
              height: 66,
              fit: BoxFit.cover,
              cacheWidth: 180,
              errorBuilder: (_, _, _) => initialsPlaceholder,
              loadingBuilder: (ctx, child, progress) {
                if (progress == null) return child;
                return initialsPlaceholder;
              },
            ),
          )
        : initialsPlaceholder;

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      color: theme.colorScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              leadingCover,
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          pack.name,
                          style: theme.textTheme.bodyLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (pack.badge != null)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.primary.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              pack.badge!,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: theme.colorScheme.primary,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                      ],
                    ),
                    if (description.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        description,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (pack.priceLabel != null) ...[
                Text(
                  pack.priceLabel!,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Icon(
                Icons.open_in_new_rounded,
                size: 18,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
