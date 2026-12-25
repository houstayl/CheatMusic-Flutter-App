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

  static String? _normalizeImageUrl(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('//')) return 'https:$trimmed';
    if (trimmed.startsWith('https://')) return trimmed;
    return null;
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
    final productUrl = rawUrl.startsWith('https://') ? rawUrl : '$base/products/$handle';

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
    final url = (rawUrl ?? (id.isNotEmpty ? 'https://cheatmusic.org/products/$id' : '')).trim();
    if (id.isEmpty || name.isEmpty || !url.startsWith('https://')) {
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

/// Scaffold catalog of 36 composer `.cmusic` bundles.
///
/// Replace placeholder names, summaries, or [ComposerPack.productUrl] entries
/// below with your live Shopify product handles/URLs on `cheatmusic.org`.
const List<ComposerPack> kComposerPacks = [
  ComposerPack.product(
    id: 'albeniz',
    name: 'Isaac Albéniz',
    era: ComposerEra.romantic,
    summary: 'Complete piano works & Iberia collection (.cmusic)',
  ),
  ComposerPack.product(
    id: 'bach',
    name: 'Johann Sebastian Bach',
    era: ComposerEra.baroque,
    summary: 'Inventions, Well-Tempered Clavier, Partitas & more (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/bach-collection',
  ),
  ComposerPack.product(
    id: 'bartok',
    name: 'Béla Bartók',
    era: ComposerEra.modern,
    summary: 'Mikrokosmos, Romanian Folk Dances & piano works (.cmusic)',
  ),
  ComposerPack.product(
    id: 'beethoven',
    name: 'Ludwig van Beethoven',
    era: ComposerEra.classical,
    summary: 'Complete Piano Sonatas, Bagatelles & Variations (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/beethoven-collection',
  ),
  ComposerPack.product(
    id: 'brahms',
    name: 'Johannes Brahms',
    era: ComposerEra.romantic,
    summary: 'Intermezzi, Rhapsodies, Ballades & Hungarian Dances (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/brahms-collection',
  ),
  ComposerPack.product(
    id: 'burgmuller',
    name: 'Friedrich Burgmüller',
    era: ComposerEra.romantic,
    summary: 'Études Op. 100, Op. 105 & Op. 109 (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/burgmuller-collection',
  ),
  ComposerPack.product(
    id: 'chopin',
    name: 'Frédéric Chopin',
    era: ComposerEra.romantic,
    summary: 'Nocturnes, Études, Ballades, Preludes & Waltzes (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/chopin-collection',
  ),
  ComposerPack.product(
    id: 'clementi',
    name: 'Muzio Clementi',
    era: ComposerEra.classical,
    summary: 'Sonatinas, Sonatas & Gradus ad Parnassum (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/clementi-collection',
  ),
  ComposerPack.product(
    id: 'couperin',
    name: 'François Couperin',
    era: ComposerEra.baroque,
    summary: 'Pièces de clavecin & harpsichord suites (.cmusic)',
  ),
  ComposerPack.product(
    id: 'czerny',
    name: 'Carl Czerny',
    era: ComposerEra.classical,
    summary: 'School of Velocity & technical piano studies (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/czerny-collection',
  ),
  ComposerPack.product(
    id: 'debussy',
    name: 'Claude Debussy',
    era: ComposerEra.modern,
    summary: 'Préludes, Suite bergamasque, Images & Arabesques (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/debussy-collection',
  ),
  ComposerPack.product(
    id: 'dvorak',
    name: 'Antonín Dvořák',
    era: ComposerEra.romantic,
    summary: 'Humoresques, Slavonic Dances & piano cycles (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/dvorak-collection',
  ),
  ComposerPack.product(
    id: 'faure',
    name: 'Gabriel Fauré',
    era: ComposerEra.romantic,
    summary: 'Nocturnes, Barcarolles, Impromptus & Romances (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/faure-collection',
  ),
  ComposerPack.product(
    id: 'granados',
    name: 'Enrique Granados',
    era: ComposerEra.romantic,
    summary: 'Goyescas & Danzas Españolas (.cmusic)',
  ),
  ComposerPack.product(
    id: 'grieg',
    name: 'Edvard Grieg',
    era: ComposerEra.romantic,
    summary: 'Lyric Pieces, Holberg Suite & Piano Sonata (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/grieg-collection',
  ),
  ComposerPack.product(
    id: 'handel',
    name: 'George Frideric Handel',
    era: ComposerEra.baroque,
    summary: 'Keyboard Suites, Chaconnes & Fugues (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/handel-collection',
  ),
  ComposerPack.product(
    id: 'haydn',
    name: 'Joseph Haydn',
    era: ComposerEra.classical,
    summary: 'Complete Keyboard Sonatas & Variations (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/haydn-collection',
  ),
  ComposerPack.product(
    id: 'joplin',
    name: 'Scott Joplin',
    era: ComposerEra.modern,
    summary: 'Complete Piano Rags, Waltzes & Marches (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/scott-joplin-collection',
  ),
  ComposerPack.product(
    id: 'kabalevsky',
    name: 'Dmitri Kabalevsky',
    era: ComposerEra.modern,
    summary: 'Pieces for Children, Preludes & Sonatinas (.cmusic)',
  ),
  ComposerPack.product(
    id: 'liszt',
    name: 'Franz Liszt',
    era: ComposerEra.romantic,
    summary: 'Transcendental Études, Hungarian Rhapsodies & Liebesträume (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/liszt-collection',
  ),
  ComposerPack.product(
    id: 'mendelssohn',
    name: 'Felix Mendelssohn',
    era: ComposerEra.romantic,
    summary: 'Songs Without Words, Variations & Rondo Capriccioso (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/mendelssohn-collection',
  ),
  ComposerPack.product(
    id: 'mozart',
    name: 'Wolfgang Amadeus Mozart',
    era: ComposerEra.classical,
    summary: 'Complete Piano Sonatas, Fantasias & Variations (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/mozart-piano-sonatas',
  ),
  ComposerPack.product(
    id: 'mussorgsky',
    name: 'Modest Mussorgsky',
    era: ComposerEra.romantic,
    summary: 'Pictures at an Exhibition & piano miniatures (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/mussorgsky-collection',
  ),
  ComposerPack.product(
    id: 'prokofiev',
    name: 'Sergei Prokofiev',
    era: ComposerEra.modern,
    summary: 'Piano Sonatas, Visions fugitives & Toccata (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/prokofiev-collection',
  ),
  ComposerPack.product(
    id: 'rachmaninoff',
    name: 'Sergei Rachmaninoff',
    era: ComposerEra.romantic,
    summary: 'Preludes, Études-Tableaux & Moments Musicaux (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/rachmaninoff-collections',
  ),
  ComposerPack.product(
    id: 'rameau',
    name: 'Jean-Philippe Rameau',
    era: ComposerEra.baroque,
    summary: 'Pièces de clavecin & keyboard suites (.cmusic)',
  ),
  ComposerPack.product(
    id: 'ravel',
    name: 'Maurice Ravel',
    era: ComposerEra.modern,
    summary: 'Gaspard de la nuit, Miroirs, Jeux d’eau & Pavane (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/ravel-collection',
  ),
  ComposerPack.product(
    id: 'saint-saens',
    name: 'Camille Saint-Saëns',
    era: ComposerEra.romantic,
    summary: 'Études, Waltzes & solo piano transcriptions (.cmusic)',
  ),
  ComposerPack.product(
    id: 'satie',
    name: 'Erik Satie',
    era: ComposerEra.modern,
    summary: 'Gymnopédies, Gnossiennes & piano pieces (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/satie-collection',
  ),
  ComposerPack.product(
    id: 'scarlatti',
    name: 'Domenico Scarlatti',
    era: ComposerEra.baroque,
    summary: 'Keyboard Sonatas collection (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/scarlatti-collection',
  ),
  ComposerPack.product(
    id: 'schubert',
    name: 'Franz Schubert',
    era: ComposerEra.romantic,
    summary: 'Impromptus, Moments Musicaux & Piano Sonatas (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/schubert-collection',
  ),
  ComposerPack.product(
    id: 'schumann',
    name: 'Robert Schumann',
    era: ComposerEra.romantic,
    summary: 'Kinderszenen, Carnaval, Album for the Young & Fantasie (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/schumann-collection',
  ),
  ComposerPack.product(
    id: 'scriabin',
    name: 'Alexander Scriabin',
    era: ComposerEra.modern,
    summary: 'Preludes, Études & Complete Piano Sonatas (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/scriabin-collection',
  ),
  ComposerPack.product(
    id: 'shostakovich',
    name: 'Dmitri Shostakovich',
    era: ComposerEra.modern,
    summary: 'Preludes & Fugues Op. 87 and Dances of the Dolls (.cmusic)',
  ),
  ComposerPack.product(
    id: 'tchaikovsky',
    name: 'Pyotr Ilyich Tchaikovsky',
    era: ComposerEra.romantic,
    summary: 'The Seasons, Album for the Young & solo piano works (.cmusic)',
    productUrl: 'https://cheatmusic.org/products/tchaikovsky-collection',
  ),
  ComposerPack.product(
    id: 'vivaldi',
    name: 'Antonio Vivaldi',
    era: ComposerEra.baroque,
    summary: 'Keyboard transcriptions & concerti arrangements (.cmusic)',
  ),
];
