/// Musical era classification for grouping composer packs in the store.
enum ComposerEra {
  baroque('Baroque'),
  classical('Classical'),
  romantic('Romantic'),
  modern('Modern'),
  other('Other');

  final String label;
  const ComposerEra(this.label);

  static ComposerEra fromString(String? raw) {
    final normalized = (raw ?? '').trim().toLowerCase();
    for (final era in values) {
      if (era.name == normalized || era.label.toLowerCase() == normalized) {
        return era;
      }
    }
    if (normalized.contains('impression') || normalized.contains('20th') || normalized.contains('contemporary')) {
      return ComposerEra.modern;
    }
    return ComposerEra.other;
  }

  /// Infer a composer's musical era from Shopify product tags, title, and handle.
  static ComposerEra inferFromShopify({
    required List<String> tags,
    required String title,
    required String handle,
  }) {
    for (final tag in tags) {
      final parsed = fromString(tag);
      if (parsed != ComposerEra.other) return parsed;
    }

    final haystack = '${title.toLowerCase()} ${handle.toLowerCase()}';
    const baroqueKeys = [
      'bach', 'handel', 'vivaldi', 'scarlatti', 'couperin', 'rameau',
      'telemann', 'pachelbel', 'purcell', 'buxtehude', 'corelli', 'albinoni',
    ];
    for (final k in baroqueKeys) {
      if (haystack.contains(k)) return ComposerEra.baroque;
    }

    const classicalKeys = [
      'mozart', 'haydn', 'beethoven', 'clementi', 'czerny', 'kuhlau',
      'diabelli', 'hummel', 'dussek', 'gluck', 'boccherini', 'salieri',
    ];
    for (final k in classicalKeys) {
      if (haystack.contains(k)) return ComposerEra.classical;
    }

    const modernKeys = [
      'debussy', 'ravel', 'prokofiev', 'bartok', 'bartók', 'shostakovich',
      'satie', 'joplin', 'kabalevsky', 'scriabin', 'gershwin', 'stravinsky',
      'khachaturian', 'messiaen', 'poulenc', 'copland', 'kapustin', 'einaudi',
      'yiruma', 'schoenberg', 'webern', 'berg', 'ligeti', 'glass',
    ];
    for (final k in modernKeys) {
      if (haystack.contains(k)) return ComposerEra.modern;
    }

    const romanticKeys = [
      'chopin', 'liszt', 'schubert', 'schumann', 'brahms', 'rachmaninoff',
      'rachmaninov', 'tchaikovsky', 'mendelssohn', 'grieg', 'dvorak', 'dvořák',
      'albeniz', 'albéniz', 'granados', 'faure', 'fauré', 'saint-saens', 'saint-saëns',
      'mussorgsky', 'burgmuller', 'burgmüller', 'paganini', 'field', 'moszkowski',
      'heller', 'alkan', 'medtner', 'franck', 'elgar', 'sibelius', 'verdi', 'wagner',
      'mahler', 'puccini', 'bizet', 'rossini', 'paderewski', 'godowsky', 'busoni',
      'macdowell', 'gottschalk', 'balakirev', 'borodin', 'rimsky', 'glazunov',
      'blumenfeld', 'bonis', 'bortkiewicz', 'chaminade', 'lyadov',
    ];
    for (final k in romanticKeys) {
      if (haystack.contains(k)) return ComposerEra.romantic;
    }

    return ComposerEra.other;
  }
}

/// Metadata for a composer's `.cmusic` bundle hosted on cheatmusic.org.
///
/// Live products are fetched from the cached Cloudflare Worker catalog API via
/// [ComposerCatalogService], with [kComposerPacks] as the offline fallback.
class ComposerPack {
  final String id;
  final String name;
  final ComposerEra era;
  final String summary;
  final String productUrl;
  final String? imageUrl;
  final int? workCount;
  final int? pageCount;
  final String? priceLabel;
  final String? badge;

  const ComposerPack({
    required this.id,
    required this.name,
    required this.era,
    required this.summary,
    required this.productUrl,
    this.imageUrl,
    this.workCount,
    this.pageCount,
    this.priceLabel,
    this.badge,
  });

  /// Convenience factory that builds a default `https://cheatmusic.org/products/<id>` link.
  const ComposerPack.product({
    required this.id,
    required this.name,
    required this.era,
    required this.summary,
    String? productUrl,
    this.imageUrl,
    this.workCount,
    this.pageCount,
    this.priceLabel,
    this.badge,
  }) : productUrl = productUrl ?? 'https://cheatmusic.org/products/$id';

  static String _formatInt(int value) {
    final s = value.toString();
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      final remaining = s.length - i;
      if (i > 0 && remaining % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }

  /// Concise description showing only the number of pieces and total pages when known.
  String get statsDescription {
    final parts = <String>[];
    if (workCount != null && workCount! > 0) {
      parts.add('${_formatInt(workCount!)} ${workCount == 1 ? 'piece' : 'pieces'}');
    }
    if (pageCount != null && pageCount! > 0) {
      parts.add('${_formatInt(pageCount!)} ${pageCount == 1 ? 'page' : 'pages'}');
    }
    return parts.join(' • ');
  }

  static String _stripHtml(String html) {
    final noTags = html
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</(p|li|div|tr|h[1-6])>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]*>'), ' ');
    return noTags
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&rsquo;', '’')
        .replaceAll('&lsquo;', '‘')
        .replaceAll('&ndash;', '–')
        .replaceAll('&mdash;', '—')
        .replaceAll(RegExp(r'[ \t]+'), ' ')
        .replaceAll(RegExp(r'\n+'), '\n')
        .trim();
  }

  static int? _parseIntToken(String? raw) {
    if (raw == null) return null;
    final cleaned = raw.replaceAll(',', '').trim();
    final v = int.tryParse(cleaned);
    return (v != null && v > 0) ? v : null;
  }

  static int? _extractPiecesCount(String plainText) {
    final patterns = [
      RegExp(
        r'(?:number\s+of\s+|total\s+)?(?:pieces?|works?|scores?|songs?|compositions?)\s*[:\-–=]\s*(\d[\d,]*)',
        caseSensitive: false,
      ),
      RegExp(
        r'\b(\d[\d,]*)\s*\+?\s*(?:total\s+)?(?:pieces?|works?|scores?|songs?|compositions?|studies?|sonatas?|etudes?|études?)\b',
        caseSensitive: false,
      ),
    ];
    for (final re in patterns) {
      final m = re.firstMatch(plainText);
      if (m != null) {
        final v = _parseIntToken(m.group(1));
        if (v != null) return v;
      }
    }
    return null;
  }

  static int? _extractPagesCount(String plainText) {
    final patterns = [
      RegExp(
        r'(?:total\s+pages?|pages?\s+total|number\s+of\s+pages?|pages?)\s*[:\-–=]\s*(\d[\d,]*)',
        caseSensitive: false,
      ),
      RegExp(
        r'\b(\d[\d,]*)\s*\+?\s*(?:total\s+)?pages?\b',
        caseSensitive: false,
      ),
    ];
    for (final re in patterns) {
      final m = re.firstMatch(plainText);
      if (m != null) {
        final v = _parseIntToken(m.group(1));
        if (v != null) return v;
      }
    }
    return null;
  }

  static String? _validateHttpsUrl(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || RegExp(r'[\x00-\x1F\x7F\s]').hasMatch(trimmed)) {
      return null;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme.toLowerCase() != 'https' || uri.host.isEmpty) {
      return null;
    }
    return uri.toString();
  }

  static String? _normalizeImageUrl(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('//')) return _validateHttpsUrl('https:$trimmed');
    return _validateHttpsUrl(trimmed);
  }

  static String? _formatPrice(String? rawPrice) {
    if (rawPrice == null) return null;
    final parsed = double.tryParse(rawPrice.trim());
    if (parsed == null) return null;
    if (parsed <= 0.0) return 'Free';
    if ((parsed - parsed.roundToDouble()).abs() < 0.005) {
      return '\$${parsed.round()}';
    }
    return '\$${parsed.toStringAsFixed(2)}';
  }

  /// Parse a Cloudflare Worker `/api/catalog` product entry into a [ComposerPack].
  ///
  /// Only includes products whose title contains the word "Collection". Extracts the
  /// cover image, pricing/sale badge, page count, and piece count from the product payload.
  static ComposerPack? fromCatalogProduct(
    Map<String, dynamic> json, {
    String storeBaseUrl = 'https://cheatmusic.org',
  }) {
    final handle = (json['handle'] as String?)?.trim() ?? '';
    final title = (json['title'] as String?)?.trim() ?? '';
    if (handle.isEmpty || title.isEmpty) return null;

    // Only include products containing the word "Collection".
    if (!RegExp(r'\bcollections?\b', caseSensitive: false).hasMatch(title)) {
      return null;
    }

    final rawTags = json['tags'];
    final tags = <String>[
      if (rawTags is List)
        for (final t in rawTags) t.toString().trim()
      else if (rawTags is String)
        for (final t in rawTags.split(',')) t.trim(),
    ].where((t) => t.isNotEmpty).toList();

    String? imageUrl;
    if (json['featuredImage'] is Map) {
      imageUrl = _normalizeImageUrl((json['featuredImage'] as Map)['url']?.toString());
    }
    if (imageUrl == null) {
      final images = json['images'];
      if (images is List && images.isNotEmpty && images.first is Map) {
        final firstImg = images.first as Map;
        imageUrl = _normalizeImageUrl((firstImg['url'] ?? firstImg['src'])?.toString());
      }
    }

    String? rawPrice = json['price']?.toString();
    String? rawCompare = json['compareAtPrice']?.toString();
    final variants = json['variants'];
    if ((rawPrice == null || rawPrice.trim().isEmpty) &&
        variants is List &&
        variants.isNotEmpty &&
        variants.first is Map) {
      final v = variants.first as Map;
      rawPrice = v['price']?.toString();
      rawCompare ??= v['compareAtPrice']?.toString();
    }
    final priceLabel = _formatPrice(rawPrice);
    String? badge;
    final pVal = double.tryParse(rawPrice ?? '');
    final cVal = double.tryParse(rawCompare ?? '');
    if (pVal != null && cVal != null && cVal > pVal + 0.01) {
      badge = 'Sale';
    }

    final rawDesc = (json['description'] as String?)?.trim() ?? '';
    final plainText = rawDesc.isNotEmpty
        ? rawDesc
        : _stripHtml((json['descriptionHtml'] as String?) ?? '');
    final pieceCount = _extractPiecesCount(plainText) ?? _extractPiecesCount(tags.join(' '));
    final rawPageCount = json['pageCount'];
    final pageCount = (rawPageCount is num && rawPageCount > 0)
        ? rawPageCount.toInt()
        : (_extractPagesCount(plainText) ?? _extractPagesCount(tags.join(' ')));

    final base = storeBaseUrl.endsWith('/')
        ? storeBaseUrl.substring(0, storeBaseUrl.length - 1)
        : storeBaseUrl;
    final rawUrl = (json['url'] as String?)?.trim() ?? '';
    final productUrl = _validateHttpsUrl(rawUrl) ?? '$base/products/$handle';

    final pack = ComposerPack(
      id: handle,
      name: title,
      era: ComposerEra.inferFromShopify(tags: tags, title: title, handle: handle),
      summary: '',
      productUrl: productUrl,
      imageUrl: imageUrl,
      workCount: pieceCount,
      pageCount: pageCount,
      priceLabel: priceLabel,
      badge: badge,
    );
    return ComposerPack(
      id: pack.id,
      name: pack.name,
      era: pack.era,
      summary: pack.statsDescription,
      productUrl: pack.productUrl,
      imageUrl: pack.imageUrl,
      workCount: pack.workCount,
      pageCount: pack.pageCount,
      priceLabel: pack.priceLabel,
      badge: pack.badge,
    );
  }

  static ComposerPack? fromJson(Map<String, dynamic> json) {
    final id = (json['id'] as String?)?.trim() ?? '';
    final name = (json['name'] as String?)?.trim() ?? '';
    final summary = (json['summary'] as String?)?.trim() ?? '';
    final rawUrl = (json['productUrl'] ?? json['product_url'] ?? json['url']) as String?;
    final candidateUrl = (rawUrl ?? (id.isNotEmpty ? 'https://cheatmusic.org/products/$id' : '')).trim();
    final url = _validateHttpsUrl(candidateUrl);
    if (id.isEmpty || name.isEmpty || url == null) {
      return null;
    }
    final rawCount = json['workCount'] ?? json['work_count'] ?? json['pieces'];
    final workCount = rawCount is num && rawCount > 0 ? rawCount.toInt() : null;
    final rawPages = json['pageCount'] ?? json['page_count'] ?? json['pages'];
    final pageCount = rawPages is num && rawPages > 0 ? rawPages.toInt() : null;
    final imageUrl = _normalizeImageUrl((json['imageUrl'] ?? json['image_url']) as String?);
    final priceLabel = (json['priceLabel'] ?? json['price_label'] ?? json['price']) as String?;
    final badge = (json['badge'] as String?)?.trim();
    return ComposerPack(
      id: id,
      name: name,
      era: ComposerEra.fromString(json['era'] as String?),
      summary: summary,
      productUrl: url,
      imageUrl: imageUrl,
      workCount: workCount,
      pageCount: pageCount,
      priceLabel: (priceLabel != null && priceLabel.trim().isNotEmpty) ? priceLabel.trim() : null,
      badge: (badge != null && badge.isNotEmpty) ? badge : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'era': era.name,
        'summary': summary,
        'productUrl': productUrl,
        if (imageUrl != null) 'imageUrl': imageUrl,
        if (workCount != null) 'workCount': workCount,
        if (pageCount != null) 'pageCount': pageCount,
        if (priceLabel != null) 'priceLabel': priceLabel,
        if (badge != null) 'badge': badge,
      };
}

/// Offline bundled snapshot of the live `cheatmusic.org` Collections catalog (38 collections).
///
/// Mirrors the titles, handles, piece/page counts, pricing, and badges returned by the
/// live CheatMusic Cloudflare Worker `/api/catalog` endpoint so offline mode matches
/// `cheatmusic.org` accurately.
const List<ComposerPack> kComposerPacks = [
  ComposerPack.product(
    id: 'all-composers-collection',
    name: 'All Composers Collection',
    era: ComposerEra.other,
    summary: '2,582 pieces • 15,859 pages',
    workCount: 2582,
    pageCount: 15859,
    priceLabel: '\$49.99',
    badge: 'Sale',
  ),
  ComposerPack.product(
    id: 'bach-collection',
    name: 'Bach Collection',
    era: ComposerEra.baroque,
    summary: '188 pieces • 1,200 pages',
    workCount: 188,
    pageCount: 1200,
    priceLabel: 'Free',
    badge: 'Sale',
  ),
  ComposerPack.product(
    id: 'beethoven-collection',
    name: 'Beethoven Collection',
    era: ComposerEra.classical,
    summary: '48 pieces • 908 pages',
    workCount: 48,
    pageCount: 908,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'blumenfeld-collection',
    name: 'Blumenfeld Collection',
    era: ComposerEra.romantic,
    summary: '37 pieces • 164 pages',
    workCount: 37,
    pageCount: 164,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'bonis-collection',
    name: 'Bonis Collection',
    era: ComposerEra.romantic,
    summary: '45 pieces • 224 pages',
    workCount: 45,
    pageCount: 224,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'bortkiewicz-collection',
    name: 'Bortkiewicz Collection',
    era: ComposerEra.romantic,
    summary: '83 pieces • 376 pages',
    workCount: 83,
    pageCount: 376,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'brahms-collection',
    name: 'Brahms Collection',
    era: ComposerEra.romantic,
    summary: '42 pieces • 482 pages',
    workCount: 42,
    pageCount: 482,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'burgmuller-collection',
    name: 'Burgmuller Collection',
    era: ComposerEra.romantic,
    summary: '55 pieces • 139 pages',
    workCount: 55,
    pageCount: 139,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'chaminade-collection',
    name: 'Chaminade Collection',
    era: ComposerEra.romantic,
    summary: '103 pieces • 688 pages',
    workCount: 103,
    pageCount: 688,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'chopin-collection',
    name: 'Chopin Collection',
    era: ComposerEra.romantic,
    summary: '174 pieces • 935 pages',
    workCount: 174,
    pageCount: 935,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'clementi-collection',
    name: 'Clementi Collection',
    era: ComposerEra.classical,
    summary: '23 pieces • 287 pages',
    workCount: 23,
    pageCount: 287,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'czerny-collection',
    name: 'Czerny Collection',
    era: ComposerEra.classical,
    summary: '53 pieces • 403 pages',
    workCount: 53,
    pageCount: 403,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'debussy-collection',
    name: 'Debussy Collection',
    era: ComposerEra.modern,
    summary: '66 pieces • 420 pages',
    workCount: 66,
    pageCount: 420,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'dvorak-collection',
    name: 'Dvorak Collection',
    era: ComposerEra.romantic,
    summary: '30 pieces • 140 pages',
    workCount: 30,
    pageCount: 140,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'faure-collection',
    name: 'Faure Collection',
    era: ComposerEra.romantic,
    summary: '39 pieces • 302 pages',
    workCount: 39,
    pageCount: 302,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'free-sheet-music-collection',
    name: 'Free Sheet Music Collection',
    era: ComposerEra.other,
    summary: '15 free pieces',
    workCount: 15,
    priceLabel: 'Free',
  ),
  ComposerPack.product(
    id: 'gershwin-collection',
    name: 'Gershwin Collection',
    era: ComposerEra.modern,
    summary: '5 pieces • 43 pages',
    workCount: 5,
    pageCount: 43,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'godowsky-collection',
    name: 'Godowsky Collection',
    era: ComposerEra.romantic,
    summary: '96 pieces • 568 pages',
    workCount: 96,
    pageCount: 568,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'grieg-collection',
    name: 'Grieg Collection',
    era: ComposerEra.romantic,
    summary: '93 pieces • 345 pages',
    workCount: 93,
    pageCount: 345,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'handel-collection',
    name: 'Handel Collection',
    era: ComposerEra.baroque,
    summary: '15 pieces • 119 pages',
    workCount: 15,
    pageCount: 119,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'haydn-collection',
    name: 'Haydn Collection',
    era: ComposerEra.classical,
    summary: '39 pieces • 343 pages',
    workCount: 39,
    pageCount: 343,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'john-field-collection',
    name: 'John Field Collection',
    era: ComposerEra.romantic,
    summary: '18 pieces • 74 pages',
    workCount: 18,
    pageCount: 74,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'joplin-collection',
    name: 'Joplin Collection',
    era: ComposerEra.modern,
    summary: '47 pieces • 185 pages',
    workCount: 47,
    pageCount: 185,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'liszt-collection',
    name: 'Liszt Collection',
    era: ComposerEra.romantic,
    summary: '100 pieces • 999 pages',
    workCount: 100,
    pageCount: 999,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'lyadov-collection',
    name: 'Lyadov Collection',
    era: ComposerEra.romantic,
    summary: '36 pieces • 129 pages',
    workCount: 36,
    pageCount: 129,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'medtner-collection',
    name: 'Medtner Collection',
    era: ComposerEra.romantic,
    summary: '64 pieces • 586 pages',
    workCount: 64,
    pageCount: 586,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'mendelssohn-collection',
    name: 'Mendelssohn Collection',
    era: ComposerEra.romantic,
    summary: '71 pieces • 363 pages',
    workCount: 71,
    pageCount: 363,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'mozart-collection',
    name: 'Mozart Collection',
    era: ComposerEra.classical,
    summary: '20 pieces • 301 pages',
    workCount: 20,
    pageCount: 301,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'mussorgsky-collection',
    name: 'Mussorgsky Collection',
    era: ComposerEra.romantic,
    summary: '1 piece • 44 pages',
    workCount: 1,
    pageCount: 44,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'prokofiev-collection',
    name: 'Prokofiev Collection',
    era: ComposerEra.modern,
    summary: '63 pieces • 336 pages',
    workCount: 63,
    pageCount: 336,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'rachmaninoff-collection',
    name: 'Rachmaninoff Collection',
    era: ComposerEra.romantic,
    summary: '57 pieces • 515 pages',
    workCount: 57,
    pageCount: 515,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'ravel-collection',
    name: 'Ravel Collection',
    era: ComposerEra.modern,
    summary: '27 pieces • 185 pages',
    workCount: 27,
    pageCount: 185,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'satie-collection',
    name: 'Satie Collection',
    era: ComposerEra.modern,
    summary: '5 pieces • 31 pages',
    workCount: 5,
    pageCount: 31,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'scarlatti-collection',
    name: 'Scarlatti Collection',
    era: ComposerEra.baroque,
    summary: '500 pieces • 1,912 pages',
    workCount: 500,
    pageCount: 1912,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'schubert-collection',
    name: 'Schubert Collection',
    era: ComposerEra.romantic,
    summary: '32 pieces • 454 pages',
    workCount: 32,
    pageCount: 454,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'schumann-collection',
    name: 'Schumann Collection',
    era: ComposerEra.romantic,
    summary: '81 pieces • 538 pages',
    workCount: 81,
    pageCount: 538,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'scriabin-collection',
    name: 'Scriabin Collection',
    era: ComposerEra.modern,
    summary: '123 pieces • 492 pages',
    workCount: 123,
    pageCount: 492,
    priceLabel: '\$15',
  ),
  ComposerPack.product(
    id: 'tchaikovsky-collection',
    name: 'Tchaikovsky Collection',
    era: ComposerEra.romantic,
    summary: '103 pieces • 629 pages',
    workCount: 103,
    pageCount: 629,
    priceLabel: '\$15',
  ),
];
