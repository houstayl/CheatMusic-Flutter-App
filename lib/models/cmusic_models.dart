import 'dart:ui';

/// 2D point matching CheatMusic `[x, y]` coordinates.
class CmusicPoint {
  double x;
  double y;

  CmusicPoint(this.x, this.y);

  factory CmusicPoint.fromJson(List<dynamic> json) {
    return CmusicPoint(
      (json[0] as num).toDouble(),
      (json[1] as num).toDouble(),
    );
  }

  List<num> toJson() => [x.round(), y.round()];

  Offset toOffset() => Offset(x, y);

  CmusicPoint copy() => CmusicPoint(x, y);
}

/// Base annotated feature (clefs, barlines, accidentals, etc.).
class CmusicFeature {
  CmusicPoint topleft;
  CmusicPoint bottomright;
  CmusicPoint center;
  String type;
  String letter;
  String accidental;

  CmusicFeature({
    required this.topleft,
    required this.bottomright,
    required this.center,
    required this.type,
    this.letter = '',
    this.accidental = '',
  });

  double get width => (bottomright.x - topleft.x).abs();
  double get height => (bottomright.y - topleft.y).abs();

  Rect get rect => Rect.fromLTRB(
        topleft.x < bottomright.x ? topleft.x : bottomright.x,
        topleft.y < bottomright.y ? topleft.y : bottomright.y,
        topleft.x > bottomright.x ? topleft.x : bottomright.x,
        topleft.y > bottomright.y ? topleft.y : bottomright.y,
      );

  void resetCenter() {
    center = CmusicPoint(
      ((topleft.x + bottomright.x) / 2.0).roundToDouble(),
      ((topleft.y + bottomright.y) / 2.0).roundToDouble(),
    );
  }

  factory CmusicFeature.fromJson(Map<String, dynamic> json) {
    final tl = CmusicPoint.fromJson(json['topleft'] as List<dynamic>);
    final br = CmusicPoint.fromJson(json['bottomright'] as List<dynamic>);
    final c = json['center'] != null
        ? CmusicPoint.fromJson(json['center'] as List<dynamic>)
        : CmusicPoint(((tl.x + br.x) / 2).roundToDouble(), ((tl.y + br.y) / 2).roundToDouble());
    return CmusicFeature(
      topleft: tl,
      bottomright: br,
      center: c,
      type: (json['type'] ?? '').toString(),
      letter: (json['letter'] ?? '').toString(),
      accidental: (json['accidental'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'topleft': topleft.toJson(),
        'bottomright': bottomright.toJson(),
        'center': center.toJson(),
        'type': type,
        'letter': letter,
        'accidental': accidental,
      };
}

/// Annotated musical note (`quarter`, `half`, or `whole`).
class CmusicNote extends CmusicFeature {
  String noteType;
  bool autoExtended;
  bool? isOnLine;

  CmusicNote({
    required super.topleft,
    required super.bottomright,
    required super.center,
    super.letter = '',
    super.accidental = '',
    this.noteType = 'quarter',
    this.autoExtended = false,
    this.isOnLine,
  }) : super(type: 'note');

  bool get isHollow => noteType == 'half' || noteType == 'whole';

  factory CmusicNote.fromJson(Map<String, dynamic> json) {
    final tl = CmusicPoint.fromJson(json['topleft'] as List<dynamic>);
    final br = CmusicPoint.fromJson(json['bottomright'] as List<dynamic>);
    final c = json['center'] != null
        ? CmusicPoint.fromJson(json['center'] as List<dynamic>)
        : CmusicPoint(((tl.x + br.x) / 2).roundToDouble(), ((tl.y + br.y) / 2).roundToDouble());
    final rawType = json['note_type'] ?? json['is_half_note'] ?? 'quarter';
    final String parsedType;
    if (rawType is String && rawType.isNotEmpty) {
      parsedType = rawType;
    } else if (rawType == true) {
      parsedType = 'half';
    } else {
      parsedType = 'quarter';
    }
    return CmusicNote(
      topleft: tl,
      bottomright: br,
      center: c,
      letter: (json['letter'] ?? '').toString(),
      accidental: (json['accidental'] ?? '').toString(),
      noteType: parsedType,
      autoExtended: json['auto_extended'] == true,
      isOnLine: json['is_on_line'] is bool ? json['is_on_line'] as bool : null,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
        'topleft': topleft.toJson(),
        'bottomright': bottomright.toJson(),
        'center': center.toJson(),
        'letter': letter,
        'accidental': accidental,
        'note_type': noteType,
        'auto_extended': autoExtended,
        'is_on_line': isOnLine,
      };
}

/// Annotated staff line.
class CmusicStaffLine {
  CmusicPoint topleft;
  CmusicPoint bottomright;
  CmusicPoint center;
  double slope;
  double yIntercept;
  bool isOnLine;
  String letter;
  String accidental;

  CmusicStaffLine({
    required this.topleft,
    required this.bottomright,
    required this.center,
    this.slope = 0,
    this.yIntercept = 0,
    this.isOnLine = false,
    this.letter = '',
    this.accidental = '',
  });

  factory CmusicStaffLine.fromJson(Map<String, dynamic> json) {
    final tl = CmusicPoint.fromJson(json['topleft'] as List<dynamic>);
    final br = CmusicPoint.fromJson(json['bottomright'] as List<dynamic>);
    final c = json['center'] != null
        ? CmusicPoint.fromJson(json['center'] as List<dynamic>)
        : CmusicPoint(((tl.x + br.x) / 2).roundToDouble(), ((tl.y + br.y) / 2).roundToDouble());
    return CmusicStaffLine(
      topleft: tl,
      bottomright: br,
      center: c,
      slope: (json['slope'] as num? ?? 0).toDouble(),
      yIntercept: (json['y_intercept'] as num? ?? 0).toDouble(),
      isOnLine: json['is_on_line'] == true,
      letter: (json['letter'] ?? '').toString(),
      accidental: (json['accidental'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'topleft': topleft.toJson(),
        'bottomright': bottomright.toJson(),
        'center': center.toJson(),
        'slope': slope,
        'y_intercept': yIntercept,
        'is_on_line': isOnLine,
        'letter': letter,
        'accidental': accidental,
      };
}

/// Clef / barline measure region stored in annotations.json.
class CmusicRegion {
  CmusicPoint topleft;
  CmusicPoint bottomright;
  String clef;
  List<int> noteIndices;
  List<int> accidentalIndices;
  dynamic staffLineGroups;

  CmusicRegion({
    required this.topleft,
    required this.bottomright,
    required this.clef,
    required this.noteIndices,
    required this.accidentalIndices,
    this.staffLineGroups,
  });

  factory CmusicRegion.fromJson(Map<String, dynamic> json) {
    return CmusicRegion(
      topleft: CmusicPoint.fromJson(json['topleft'] as List<dynamic>),
      bottomright: CmusicPoint.fromJson(json['bottomright'] as List<dynamic>),
      clef: (json['clef'] ?? '').toString(),
      noteIndices: (json['note_indices'] as List<dynamic>? ?? const [])
          .map((e) => (e as num).toInt())
          .toList(),
      accidentalIndices: (json['accidental_indices'] as List<dynamic>? ?? const [])
          .map((e) => (e as num).toInt())
          .toList(),
      staffLineGroups: json['staff_line_groups'],
    );
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{
      'topleft': topleft.toJson(),
      'bottomright': bottomright.toJson(),
      'clef': clef,
      'note_indices': noteIndices,
      'accidental_indices': accidentalIndices,
    };
    if (staffLineGroups != null) {
      map['staff_line_groups'] = staffLineGroups;
    }
    return map;
  }
}

/// One page inside a `.cmusic` archive.
class CmusicPage {
  final int index;
  final String? imageEntry;
  final String? bwImageEntry;
  final int width;
  final int height;
  final List<CmusicStaffLine>? staffLines;
  final List<CmusicFeature>? trebleClefs;
  final List<CmusicFeature>? bassClefs;
  final List<CmusicFeature>? barlines;
  final List<CmusicFeature>? accidentals;
  final List<CmusicNote>? notes;
  final List<CmusicRegion>? regions;

  CmusicPage({
    required this.index,
    required this.imageEntry,
    required this.bwImageEntry,
    required this.width,
    required this.height,
    this.staffLines,
    this.trebleClefs,
    this.bassClefs,
    this.barlines,
    this.accidentals,
    this.notes,
    this.regions,
  });

  factory CmusicPage.fromJson(Map<String, dynamic> json, int width, int height) {
    List<T>? parseList<T>(dynamic raw, T Function(Map<String, dynamic>) fn) {
      if (raw == null) return null;
      return (raw as List<dynamic>)
          .map((e) => fn(e as Map<String, dynamic>))
          .toList();
    }

    return CmusicPage(
      index: (json['index'] as num? ?? 0).toInt(),
      imageEntry: json['image'] as String?,
      bwImageEntry: json['bw_image'] as String?,
      width: width,
      height: height,
      staffLines: parseList(json['staff_lines'], CmusicStaffLine.fromJson),
      trebleClefs: parseList(json['treble_clefs'], CmusicFeature.fromJson),
      bassClefs: parseList(json['bass_clefs'], CmusicFeature.fromJson),
      barlines: parseList(json['barlines'], CmusicFeature.fromJson),
      accidentals: parseList(json['accidentals'], CmusicFeature.fromJson),
      notes: parseList(json['notes'], CmusicNote.fromJson),
      regions: parseList(json['regions'], CmusicRegion.fromJson),
    );
  }

  Map<String, dynamic> toJson() => {
        'index': index,
        'image': imageEntry,
        'bw_image': bwImageEntry,
        'staff_lines': staffLines?.map((e) => e.toJson()).toList(),
        'treble_clefs': trebleClefs?.map((e) => e.toJson()).toList(),
        'bass_clefs': bassClefs?.map((e) => e.toJson()).toList(),
        'barlines': barlines?.map((e) => e.toJson()).toList(),
        'accidentals': accidentals?.map((e) => e.toJson()).toList(),
        'notes': notes?.map((e) => e.toJson()).toList(),
        'regions': regions?.map((e) => e.toJson()).toList(),
      };
}

/// Full parsed `.cmusic` document (annotations.json).
class CmusicDocument {
  final int formatVersion;
  String fileName;
  final int numPages;
  final List<int> imageWidths;
  final List<int> imageHeights;
  final Map<String, List<int>> letterColorsBgr;
  final Map<String, List<int>> typeColorsBgr;
  final bool interpretTrebleAsAlto;
  final bool interpretBassAsTenor;
  final List<CmusicPage> pages;
  final String sourcePath;

  CmusicDocument({
    required this.formatVersion,
    required this.fileName,
    required this.numPages,
    required this.imageWidths,
    required this.imageHeights,
    required this.letterColorsBgr,
    required this.typeColorsBgr,
    required this.interpretTrebleAsAlto,
    required this.interpretBassAsTenor,
    required this.pages,
    required this.sourcePath,
  });

  factory CmusicDocument.fromJson(Map<String, dynamic> json, String sourcePath) {
    final numPages = (json['num_pages'] as num? ?? 0).toInt();
    final widths = (json['image_widths'] as List<dynamic>? ?? const [])
        .map((e) => (e as num).toInt())
        .toList();
    final heights = (json['image_heights'] as List<dynamic>? ?? const [])
        .map((e) => (e as num).toInt())
        .toList();

    Map<String, List<int>> parseColorMap(dynamic raw) {
      if (raw is! Map) return {};
      return raw.map((k, v) => MapEntry(
            k.toString().toLowerCase(),
            (v as List<dynamic>).map((c) => (c as num).toInt()).toList(),
          ));
    }

    final rawPages = json['pages'] as List<dynamic>? ?? const [];
    final pages = <CmusicPage>[];
    for (var i = 0; i < rawPages.length; i++) {
      final w = i < widths.length ? widths[i] : 0;
      final h = i < heights.length ? heights[i] : 0;
      pages.add(CmusicPage.fromJson(rawPages[i] as Map<String, dynamic>, w, h));
    }

    return CmusicDocument(
      formatVersion: (json['format_version'] as num? ?? 1).toInt(),
      fileName: (json['file_name'] ?? '').toString(),
      numPages: numPages > 0 ? numPages : pages.length,
      imageWidths: widths,
      imageHeights: heights,
      letterColorsBgr: parseColorMap(json['letter_colors']),
      typeColorsBgr: parseColorMap(json['type_colors']),
      interpretTrebleAsAlto: json['interpret_treble_as_alto'] == true,
      interpretBassAsTenor: json['interpret_bass_as_tenor'] == true,
      pages: pages,
      sourcePath: sourcePath,
    );
  }

  Map<String, dynamic> toJson() => {
        'format_version': formatVersion,
        'file_name': fileName,
        'num_pages': pages.length,
        'image_widths': imageWidths,
        'image_heights': imageHeights,
        'letter_colors': letterColorsBgr,
        'type_colors': typeColorsBgr,
        'interpret_treble_as_alto': interpretTrebleAsAlto,
        'interpret_bass_as_tenor': interpretBassAsTenor,
        'pages': pages.map((p) => p.toJson()).toList(),
      };
}
