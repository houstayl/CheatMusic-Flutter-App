/// User-adjustable engraving size preset for fingering markings.
enum FingeringSize {
  small('small', 'Small', 'S', 0.82),
  medium('medium', 'Medium', 'M', 1.0),
  large('large', 'Large', 'L', 1.24);

  final String id;
  final String label;
  final String shortLabel;
  final double scale;

  const FingeringSize(this.id, this.label, this.shortLabel, this.scale);

  FingeringSize get next {
    switch (this) {
      case FingeringSize.small:
        return FingeringSize.medium;
      case FingeringSize.medium:
        return FingeringSize.large;
      case FingeringSize.large:
        return FingeringSize.small;
    }
  }

  static FingeringSize fromId(String? raw) {
    for (final s in values) {
      if (s.id == raw) return s;
    }
    return FingeringSize.medium;
  }
}

/// A single fingering annotation (`1`–`5`, etc.) stored externally outside `.cmusic` files.
///
/// Coordinates [normX] and [normY] are normalized `[0.0 .. 1.0]` relative to the native page
/// dimensions so markings align identically across vertical scroll, horizontal stave strip,
/// half-page turn, and page-flip views.
class FingeringAnnotation {
  final String id;
  final int pageIndex;
  final double normX;
  final double normY;
  final String label;

  const FingeringAnnotation({
    required this.id,
    required this.pageIndex,
    required this.normX,
    required this.normY,
    required this.label,
  });

  FingeringAnnotation copyWith({
    String? id,
    int? pageIndex,
    double? normX,
    double? normY,
    String? label,
  }) {
    return FingeringAnnotation(
      id: id ?? this.id,
      pageIndex: pageIndex ?? this.pageIndex,
      normX: normX ?? this.normX,
      normY: normY ?? this.normY,
      label: label ?? this.label,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'pageIndex': pageIndex,
        'normX': normX,
        'normY': normY,
        'label': label,
      };

  /// Loads persisted JSON, ignoring legacy `hand` fields for backward compatibility.
  factory FingeringAnnotation.fromJson(Map<String, dynamic> json) {
    final page = (json['pageIndex'] as num?)?.toInt() ?? 0;
    final nx = (json['normX'] as num?)?.toDouble() ?? 0.5;
    final ny = (json['normY'] as num?)?.toDouble() ?? 0.5;
    final rawLabel = (json['label'] ?? '1').toString().trim();
    return FingeringAnnotation(
      id: (json['id'] as String?) ?? 'f_${DateTime.now().microsecondsSinceEpoch}',
      pageIndex: page < 0 ? 0 : page,
      normX: nx.clamp(0.0, 1.0),
      normY: ny.clamp(0.0, 1.0),
      label: rawLabel.isEmpty ? '1' : rawLabel,
    );
  }
}
