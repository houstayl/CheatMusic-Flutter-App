import '../rendering/stave_strip_framing.dart';

enum PracticeSectionKind { currentPage, currentStave, custom }

/// Resolution- and padding-independent point along the horizontal stave strip.
class StripPosition implements Comparable<StripPosition> {
  final int segmentIndex;
  final double fracX;

  const StripPosition({
    required this.segmentIndex,
    required this.fracX,
  });

  StripPosition clampToSegments(int segmentCount) {
    if (segmentCount <= 0) {
      return const StripPosition(segmentIndex: 0, fracX: 0.0);
    }
    return StripPosition(
      segmentIndex: segmentIndex.clamp(0, segmentCount - 1),
      fracX: fracX.clamp(0.0, 1.0),
    );
  }

  @override
  int compareTo(StripPosition other) {
    if (segmentIndex != other.segmentIndex) {
      return segmentIndex.compareTo(other.segmentIndex);
    }
    return fracX.compareTo(other.fracX);
  }

  Map<String, dynamic> toJson() => {
        'segmentIndex': segmentIndex,
        'fracX': fracX,
      };

  factory StripPosition.fromJson(Map<String, dynamic> json) {
    final seg = (json['segmentIndex'] as num?)?.toInt() ?? 0;
    final fx = (json['fracX'] as num?)?.toDouble() ?? 0.0;
    return StripPosition(
      segmentIndex: seg < 0 ? 0 : seg,
      fracX: fx.clamp(0.0, 1.0),
    );
  }

  int get _quantizedFracX => (fracX * 10000).round();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StripPosition &&
          segmentIndex == other.segmentIndex &&
          _quantizedFracX == other._quantizedFracX;

  @override
  int get hashCode => Object.hash(segmentIndex, _quantizedFracX);
}

/// A loopable practice section along a score's horizontal stave strip.
class PracticeSection {
  final String id;
  final String name;
  final PracticeSectionKind kind;
  final StripPosition start;
  final StripPosition end;
  final int? pageIndex;

  const PracticeSection({
    required this.id,
    required this.name,
    required this.kind,
    required this.start,
    required this.end,
    this.pageIndex,
  });

  bool get isCustom => kind == PracticeSectionKind.custom;

  PracticeSection copyWith({
    String? id,
    String? name,
    PracticeSectionKind? kind,
    StripPosition? start,
    StripPosition? end,
    int? pageIndex,
  }) {
    return PracticeSection(
      id: id ?? this.id,
      name: name ?? this.name,
      kind: kind ?? this.kind,
      start: start ?? this.start,
      end: end ?? this.end,
      pageIndex: pageIndex ?? this.pageIndex,
    );
  }

  /// Ensure [start] <= [end] and clamped to valid segment indices.
  PracticeSection normalizedForSegments(int segmentCount) {
    if (segmentCount <= 0) return this;
    var s = start.clampToSegments(segmentCount);
    var e = end.clampToSegments(segmentCount);
    if (s.compareTo(e) > 0) {
      final tmp = s;
      s = e;
      e = tmp;
    }
    if (s.segmentIndex == e.segmentIndex && (e.fracX - s.fracX) < 0.04) {
      if (s.fracX <= 0.92) {
        e = StripPosition(segmentIndex: e.segmentIndex, fracX: (s.fracX + 0.08).clamp(0.0, 1.0));
      } else {
        s = StripPosition(segmentIndex: s.segmentIndex, fracX: (e.fracX - 0.08).clamp(0.0, 1.0));
      }
    }
    return copyWith(start: s, end: e);
  }

  /// Create a preset section spanning all staves on [pageIndex].
  static PracticeSection? forPage(List<StaveStripSegment> segments, int pageIndex) {
    int? first;
    int? last;
    for (var i = 0; i < segments.length; i++) {
      if (segments[i].pageIndex == pageIndex) {
        first ??= i;
        last = i;
      }
    }
    if (first == null || last == null) return null;
    return PracticeSection(
      id: 'preset_page_$pageIndex',
      name: 'Page ${pageIndex + 1}',
      kind: PracticeSectionKind.currentPage,
      start: StripPosition(segmentIndex: first, fracX: 0.0),
      end: StripPosition(segmentIndex: last, fracX: 1.0),
      pageIndex: pageIndex,
    );
  }

  /// Create a preset section spanning a single stave [segmentIndex].
  static PracticeSection? forStave(List<StaveStripSegment> segments, int segmentIndex) {
    if (segments.isEmpty) return null;
    final idx = segmentIndex.clamp(0, segments.length - 1);
    final seg = segments[idx];
    return PracticeSection(
      id: 'preset_stave_$idx',
      name: 'Stave ${idx + 1} (P${seg.pageIndex + 1})',
      kind: PracticeSectionKind.currentStave,
      start: StripPosition(segmentIndex: idx, fracX: 0.0),
      end: StripPosition(segmentIndex: idx, fracX: 1.0),
      pageIndex: seg.pageIndex,
    );
  }

  /// Create a normalized custom section from two user-picked points.
  static PracticeSection custom({
    required String id,
    required String name,
    required StripPosition a,
    required StripPosition b,
    required int segmentCount,
  }) {
    final raw = PracticeSection(
      id: id,
      name: name,
      kind: PracticeSectionKind.custom,
      start: a,
      end: b,
    );
    return raw.normalizedForSegments(segmentCount);
  }

  /// Resolve inclusive `[startEventIndex, endEventIndex]` within [timeline] that fall inside this section.
  (int startIndex, int endIndex)? resolveTimelineBounds(List<ScoreBeatEvent> timeline) {
    if (timeline.isEmpty) return null;
    const double eps = 0.015;
    int? first;
    int? last;
    for (var i = 0; i < timeline.length; i++) {
      final ev = timeline[i];
      final afterStart = ev.segmentIndex > start.segmentIndex ||
          (ev.segmentIndex == start.segmentIndex && ev.segmentFracX >= start.fracX - eps);
      final beforeEnd = ev.segmentIndex < end.segmentIndex ||
          (ev.segmentIndex == end.segmentIndex && ev.segmentFracX <= end.fracX + eps);
      if (afterStart && beforeEnd) {
        first ??= i;
        last = i;
      }
    }
    if (first == null || last == null) return null;
    return (first, last);
  }

  /// Human-readable range label for lists & badges.
  String describeRange(List<StaveStripSegment> segments) {
    if (segments.isEmpty) return '';
    final sIdx = start.segmentIndex.clamp(0, segments.length - 1);
    final eIdx = end.segmentIndex.clamp(0, segments.length - 1);
    final sPct = (start.fracX * 100).round();
    final ePct = (end.fracX * 100).round();
    if (sIdx == eIdx) {
      if (sPct <= 1 && ePct >= 99) {
        return 'Stave ${sIdx + 1} (P${segments[sIdx].pageIndex + 1})';
      }
      return 'Stave ${sIdx + 1} ($sPct% → $ePct%)';
    }
    if (sPct <= 1 && ePct >= 99) {
      return 'Stave ${sIdx + 1} → Stave ${eIdx + 1}';
    }
    return 'Stave ${sIdx + 1} ($sPct%) → Stave ${eIdx + 1} ($ePct%)';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind.name,
        'start': start.toJson(),
        'end': end.toJson(),
        if (pageIndex != null) 'pageIndex': pageIndex,
      };

  factory PracticeSection.fromJson(Map<String, dynamic> json) {
    final kindStr = (json['kind'] as String?) ?? 'custom';
    final kind = PracticeSectionKind.values.firstWhere(
      (k) => k.name == kindStr,
      orElse: () => PracticeSectionKind.custom,
    );
    return PracticeSection(
      id: (json['id'] as String?) ?? 'sec_${DateTime.now().microsecondsSinceEpoch}',
      name: (json['name'] as String?) ?? 'Custom Section',
      kind: kind,
      start: StripPosition.fromJson(
        (json['start'] as Map<String, dynamic>?) ?? const {},
      ),
      end: StripPosition.fromJson(
        (json['end'] as Map<String, dynamic>?) ?? const {},
      ),
      pageIndex: (json['pageIndex'] as num?)?.toInt(),
    );
  }
}
