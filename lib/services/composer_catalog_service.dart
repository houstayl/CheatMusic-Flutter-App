import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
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

/// Fetches and caches live composer products from the CheatMusic Cloudflare Worker
/// catalog API with 5-minute local TTL caching and `ETag` / `If-None-Match` (`304`)
/// revalidation, falling back cleanly to the last cached catalog or bundled
/// [kComposerPacks] when offline.
class ComposerCatalogService {
  static const String defaultCatalogUrl =
      'https://cheatmusic-r2-downloads.cheatmusic-r2-downloads-worker.workers.dev/api/catalog';
  static const Duration defaultCacheTtl = Duration(minutes: 5);

  static const String _kCacheJsonKey = 'composer_catalog_cache_json_v4';
  static const String _kCacheEtagKey = 'composer_catalog_cache_etag_v4';
  static const String _kCacheFetchedAtMsKey = 'composer_catalog_cache_fetched_at_ms_v4';
  static const String _kCacheFileName = 'composer_catalog_compact_v5.json';

  final Uri catalogUri;
  final http.Client? httpClient;
  final Duration cacheTtl;
  final DateTime Function() _now;

  ComposerCatalogService({
    Uri? catalogUri,
    this.httpClient,
    this.cacheTtl = defaultCacheTtl,
    DateTime Function()? now,
  })  : catalogUri = catalogUri ?? Uri.parse(defaultCatalogUrl),
        _now = now ?? DateTime.now;

  /// Parse the Worker API `{"ok": true, "generatedAt": "...", "products": [...]}` JSON
  /// as well as custom `{"composers": [...]}` or `[...]` feeds.
  static ({List<ComposerPack> packs, String? updatedAt})? parseCatalogJson(
    String rawJson, {
    String storeBaseUrl = 'https://cheatmusic.org',
  }) {
    try {
      final decoded = jsonDecode(rawJson);

      // 1. Cloudflare Worker `/api/catalog` format: `{"ok": true, "products": [...]}`
      if (decoded is Map<String, dynamic> && decoded['products'] is List) {
        if (decoded['ok'] == false) return null;
        final rawProducts = decoded['products'] as List;
        final packs = <ComposerPack>[];
        final seenIds = <String>{};
        String? latestUpdated =
            decoded['generatedAt'] is String ? decoded['generatedAt'] as String : null;
        for (final item in rawProducts) {
          if (item is! Map<String, dynamic>) continue;
          try {
            final rawUpd = item['updatedAt'] ?? item['updated_at'];
            final upd = rawUpd is String ? rawUpd : null;
            if (upd != null && (latestUpdated == null || upd.compareTo(latestUpdated) > 0)) {
              latestUpdated = upd;
            }
            final pack = ComposerPack.fromCatalogProduct(item, storeBaseUrl: storeBaseUrl);
            if (pack != null && seenIds.add(pack.id)) {
              packs.add(pack);
            }
          } catch (_) {
            // Skip malformed product without discarding the entire catalog.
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
        final rawUpd = decoded['updatedAt'] ?? decoded['updated_at'];
        updatedAt = rawUpd is String ? rawUpd : null;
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
        try {
          final pack = ComposerPack.fromJson(item);
          if (pack != null && seenIds.add(pack.id)) {
            packs.add(pack);
          }
        } catch (_) {
          // Skip malformed pack entry without discarding valid entries.
        }
      }
      if (packs.isEmpty) return null;
      return (packs: List<ComposerPack>.unmodifiable(packs), updatedAt: updatedAt);
    } catch (_) {
      return null;
    }
  }

  Future<File?> _resolveCacheFile() async {
    try {
      final dir = await getTemporaryDirectory();
      return File(p.join(dir.path, _kCacheFileName));
    } catch (_) {
      return null;
    }
  }

  Future<String?> _readCachedCatalogJson(SharedPreferences? prefs) async {
    final cacheFile = await _resolveCacheFile();
    if (cacheFile != null) {
      try {
        if (await cacheFile.exists()) {
          final raw = await cacheFile.readAsString();
          if (raw.isNotEmpty) return raw;
        }
      } catch (_) {}
    }
    return prefs?.getString(_kCacheJsonKey);
  }

  Future<void> _writeCompactCache(
    SharedPreferences? prefs,
    ({List<ComposerPack> packs, String? updatedAt}) parsed,
  ) async {
    final compactJson = jsonEncode({
      if (parsed.updatedAt != null) 'updatedAt': parsed.updatedAt,
      'composers': parsed.packs.map((pack) => pack.toJson()).toList(growable: false),
    });
    final cacheFile = await _resolveCacheFile();
    if (cacheFile != null) {
      try {
        final tmp = File('${cacheFile.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
        await tmp.writeAsString(compactJson, flush: true);
        await tmp.rename(cacheFile.path);
        // Remove any legacy raw JSON blob from SharedPreferences to keep startup lean.
        await prefs?.remove(_kCacheJsonKey);
        return;
      } catch (_) {}
    }
    await prefs?.setString(_kCacheJsonKey, compactJson);
  }

  /// Return the last cached remote catalog if valid, otherwise the bundled 36-composer fallback.
  Future<ComposerCatalogResult> loadCachedOrBundled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final cachedJson = await _readCachedCatalogJson(prefs);
      if (cachedJson != null && cachedJson.isNotEmpty) {
        final parsed = parseCatalogJson(cachedJson);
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

  /// Fetch the catalog from [catalogUri] using local 5-minute TTL caching and
  /// `ETag` / `If-None-Match` (`304 Not Modified`) revalidation.
  ///
  /// When [forceRefresh] is `false` and the local cache is fresher than [cacheTtl],
  /// returns the cached catalog without making a network request.
  /// Falls back gracefully to the last cached catalog or bundled [kComposerPacks] on error.
  Future<ComposerCatalogResult> fetchRemote({
    Duration timeout = const Duration(seconds: 8),
    bool forceRefresh = false,
  }) async {
    SharedPreferences? prefs;
    ({List<ComposerPack> packs, String? updatedAt})? cachedParsed;
    String? storedEtag;
    int? fetchedAtMs;

    try {
      prefs = await SharedPreferences.getInstance();
      final cachedJson = await _readCachedCatalogJson(prefs);
      storedEtag = prefs.getString(_kCacheEtagKey);
      fetchedAtMs = prefs.getInt(_kCacheFetchedAtMsKey);
      if (cachedJson != null && cachedJson.isNotEmpty) {
        cachedParsed = parseCatalogJson(cachedJson);
      }
    } catch (_) {}

    final nowMs = _now().millisecondsSinceEpoch;
    if (!forceRefresh &&
        cachedParsed != null &&
        fetchedAtMs != null &&
        nowMs - fetchedAtMs < cacheTtl.inMilliseconds) {
      return ComposerCatalogResult(
        packs: cachedParsed.packs,
        source: ComposerCatalogSource.cached,
        updatedAt: cachedParsed.updatedAt,
      );
    }

    final ownedClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      final headers = <String, String>{
        'Accept': 'application/json',
        if (cachedParsed != null && storedEtag != null && storedEtag.isNotEmpty)
          'If-None-Match': storedEtag,
      };
      final response = await client.get(catalogUri, headers: headers).timeout(timeout);

      if (response.statusCode == 304 && cachedParsed != null) {
        try {
          await prefs?.setInt(_kCacheFetchedAtMsKey, nowMs);
          final freshEtag = response.headers['etag']?.trim();
          if (freshEtag != null && freshEtag.isNotEmpty) {
            await prefs?.setString(_kCacheEtagKey, freshEtag);
          }
        } catch (_) {}
        return ComposerCatalogResult(
          packs: cachedParsed.packs,
          source: ComposerCatalogSource.remote,
          updatedAt: cachedParsed.updatedAt,
        );
      }

      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
        final parsed = parseCatalogJson(bodyText);
        if (parsed != null) {
          try {
            await _writeCompactCache(prefs, parsed);
            await prefs?.setInt(_kCacheFetchedAtMsKey, nowMs);
            final etag = response.headers['etag']?.trim();
            if (etag != null && etag.isNotEmpty) {
              await prefs?.setString(_kCacheEtagKey, etag);
            }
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
    if (cachedParsed != null) {
      return ComposerCatalogResult(
        packs: cachedParsed.packs,
        source: ComposerCatalogSource.cached,
        updatedAt: cachedParsed.updatedAt,
      );
    }
    return const ComposerCatalogResult(
      packs: kComposerPacks,
      source: ComposerCatalogSource.bundled,
    );
  }

  /// Fetch a single product by Shopify handle via `/api/catalog?handle=<handle>`.
  /// Returns `null` if not found (HTTP 404) or unreachable.
  Future<ComposerPack?> fetchProduct(
    String handle, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final trimmed = handle.trim();
    if (trimmed.isEmpty) return null;
    final uri = catalogUri.replace(
      queryParameters: {
        ...catalogUri.queryParameters,
        'handle': trimmed,
      },
    );
    final ownedClient = httpClient == null;
    final client = httpClient ?? http.Client();
    try {
      final response = await client
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(timeout);
      if (response.statusCode == 200 && response.bodyBytes.isNotEmpty) {
        final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);
        final decoded = jsonDecode(bodyText);
        if (decoded is Map<String, dynamic> &&
            decoded['ok'] != false &&
            decoded['product'] is Map<String, dynamic>) {
          return ComposerPack.fromCatalogProduct(
            decoded['product'] as Map<String, dynamic>,
          );
        }
      }
    } catch (_) {
      return null;
    } finally {
      if (ownedClient) {
        client.close();
      }
    }
    return null;
  }
}
