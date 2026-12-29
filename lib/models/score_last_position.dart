/// Persisted reading position for a score so reopening returns to the last page/stave.
class ScoreLastPosition {
  final int pageIndex;
  final int staveIndex;
  final int stripSegmentIndex;
  final double stripFracX;
  final double? verticalNativeY;
  final int updatedAtMs;

  const ScoreLastPosition({
    required this.pageIndex,
    this.staveIndex = 0,
    this.stripSegmentIndex = 0,
    this.stripFracX = 0.0,
    this.verticalNativeY,
    this.updatedAtMs = 0,
  });

  ScoreLastPosition copyWith({
    int? pageIndex,
    int? staveIndex,
    int? stripSegmentIndex,
    double? stripFracX,
    double? verticalNativeY,
    int? updatedAtMs,
  }) {
    return ScoreLastPosition(
      pageIndex: pageIndex ?? this.pageIndex,
      staveIndex: staveIndex ?? this.staveIndex,
      stripSegmentIndex: stripSegmentIndex ?? this.stripSegmentIndex,
      stripFracX: stripFracX ?? this.stripFracX,
      verticalNativeY: verticalNativeY ?? this.verticalNativeY,
      updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    );
  }

  Map<String, dynamic> toJson() => {
        'pageIndex': pageIndex,
        'staveIndex': staveIndex,
        'stripSegmentIndex': stripSegmentIndex,
        'stripFracX': stripFracX,
        if (verticalNativeY != null) 'verticalNativeY': verticalNativeY,
        'updatedAtMs': updatedAtMs,
      };

  factory ScoreLastPosition.fromJson(Map<String, dynamic> json) {
    final page = (json['pageIndex'] as num?)?.toInt() ?? 0;
    final stave = (json['staveIndex'] as num?)?.toInt() ?? 0;
    final seg = (json['stripSegmentIndex'] as num?)?.toInt() ?? 0;
    final frac = (json['stripFracX'] as num?)?.toDouble() ?? 0.0;
    final vY = (json['verticalNativeY'] as num?)?.toDouble();
    final ts = (json['updatedAtMs'] as num?)?.toInt() ?? 0;
    return ScoreLastPosition(
      pageIndex: page < 0 ? 0 : page,
      staveIndex: stave < 0 ? 0 : stave,
      stripSegmentIndex: seg < 0 ? 0 : seg,
      stripFracX: frac.clamp(0.0, 1.0),
      verticalNativeY: vY,
      updatedAtMs: ts,
    );
  }
}
