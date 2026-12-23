import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/composer_pack.dart';

enum ComposerCatalogSource { bundled, cached, remote }

class ComposerCatalogResult {
  final List<ComposerPack> packs;
  final ComposerCatalogSource source;
  final String? updatedAt;

  const ComposerCatalogResult({
    required this.packs,
    required this.source,
    this.updatedAt,
  });
}

/// Fetches and caches live composer products directly from Shopify's storefront JSON
/// (`https://cheatmusic.org/products.json?limit=250`), falling back cleanly to the
/// cached catalog or bundled [kComposerPacks] when offline.
class ComposerCatalogService {
  static const String defaultCatalogUrl =
      'https://cheatmusic.org/products.json?limit=250';
  static const String _kCacheJsonKey = 'composer_catalog_cache_json_v3';

  final Uri catalogUri;
  final http.Client? httpClient;

  ComposerCatalogService({
    Uri? catalogUri,
    this.httpClient,
  }) : catalogUri = catalogUri ?? Uri.parse(defaultCatalogUrl);

  /// Parse Shopify's `{"products": [...]}` JSON as well as custom `{"composers": [...]}` or `[...]` feeds.
  static ({List<ComposerPack> packs, String? updatedAt})? parseCatalogJson(
    String rawJson, {
    String storeBaseUrl = 'https://cheatmusic.org',
  }) {
    try {
      final decoded = jsonDecode(rawJson);

      // 1. Shopify storefront `/products.json` format: `{"products": [...]}`
      if (decoded is Map<String, dynamic> && decoded['products'] is List) {
        final rawProducts = decoded['products'] as List;
        final packs = <ComposerPack>[];
        final seenIds = <String>{};
        String? latestUpdated;
        for (final item in rawProducts) {
          if (item is! Map<String, dynamic>) continue;
          final upd = item['updated_at'] as String?;
          if (upd != null && (latestUpdated == null || upd.compareTo(latestUpdated) > 0)) {
            latestUpdated = upd;
          }
          final pack = ComposerPack.fromShopifyProduct(item, storeBaseUrl: storeBaseUrl);
          if (pack != null && seenIds.add(pack.id)) {
            packs.add(pack);
          }
        }
        if (packs.isEmpty) return null;
        packs.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        return (packs: List<ComposerPack>.unmodifiable(packs), updatedAt: latestUpdated);
      }

      // 2. Custom catalog JSON array `[...]` or envelope `{"composers": [...]}`
      List<dynamic>? rawList;
      String? updatedAt;
      if (decoded is List) {
        rawList = decoded;
      } else if (decoded is Map<String, dynamic>) {
        updatedAt = (decoded['updatedAt'] ?? decoded['updated_at']) as String?;
        final list = decoded['composers'] ?? decoded['packs'] ?? decoded['items'];
        if (list is List) {
          rawList = list;
        }
      }
      if (rawList == null) return null;

      final packs = <ComposerPack>[];
      final seenIds = <String>{};
      for (final item in rawList) {
        if (item is! Map<String, dynamic>) continue;
        final pack = ComposerPack.fromJson(item);
        if (pack != null && seenIds.add(pack.id)) {
          packs.add(pack);
        }
      }
      if (packs.isEmpty) return null;
      return (packs: List<ComposerPack>.unmodifiable(packs), updatedAt: updatedAt);
    } catch (_) {
      return null;
    }
  }

  String get _storeBaseUrl => '${catalogUri.scheme}://${catalogUri.host}';

  /// Return the last cached remote catalog if valid, otherwise the bundled 36-composer fallback.
  Future<ComposerCatalogResult> loadCachedOrBundled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cachedJson = prefs.getString(_kCacheJsonKey);
      if (cachedJson != null && cachedJson.isNotEmpty) {
        final parsed = parseCatalogJson(cachedJson, storeBaseUrl: _storeBaseUrl);
        if (parsed != null) {
          return ComposerCatalogResult(
            packs: parsed.packs,
            source: ComposerCatalogSource.cached,
            updatedAt: parsed.updatedAt,
          );
        }
      }
    } catch (_) {}

    return const ComposerCatalogResult(
      packs: kComposerPacks,
      source: ComposerCatalogSource.bundled,
    );
  }

  /// Fetch the latest Shopify products JSON from [catalogUri], cache it locally on success,
  /// and fall back gracefully to cached/bundled data if unreachable or invalid.
  Future<ComposerCatalogResult> fetchRemote({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final ownedClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      final response = await client.get(
        catalogUri,
        headers: const {'Accept': 'application/json'},
      ).timeout(timeout);
      if (response.statusCode == 200 && response.body.isNotEmpty) {
        final parsed = parseCatalogJson(response.body, storeBaseUrl: _storeBaseUrl);
        if (parsed != null) {
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(_kCacheJsonKey, response.body);
          } catch (_) {}
          return ComposerCatalogResult(
            packs: parsed.packs,
            source: ComposerCatalogSource.remote,
            updatedAt: parsed.updatedAt,
          );
        }
      }
    } catch (_) {
      // Offline or unreachable: fall back silently to cache/bundled catalog.
    } finally {
      if (ownedClient) {
        client.close();
      }
    }
    return loadCachedOrBundled();
  }
}
