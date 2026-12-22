import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import '../models/cmusic_models.dart';
import 'barline_framing.dart';

/// A single stave/system slice extracted from a `.cmusic` page for continuous
/// horizontal appending.
class StaveStripSegment {
  final int globalIndex;
  final int pageIndex;
  final int rowIndex;
  final int rowsOnPage;
  final double leftX;
  final double rightX;
  final double coreTopY;
  final double coreBottomY;
  final double cropTopY;
  final double cropBottomY;
  final double pageWidth;
  final double pageHeight;

  const StaveStripSegment({
    required this.globalIndex,
    required this.pageIndex,
    required this.rowIndex,
    required this.rowsOnPage,
    required this.leftX,
    required this.rightX,
    required this.coreTopY,
    required this.coreBottomY,
    required this.cropTopY,
    required this.cropBottomY,
    required this.pageWidth,
    required this.pageHeight,
  });

  double get coreHeight => math.max(1.0, coreBottomY - coreTopY);
  double get cropWidth => math.max(1.0, rightX - leftX);
  double get cropHeight => math.max(1.0, cropBottomY - cropTopY);

  /// Normalized `[0..1]` source rectangle on the native page image.
  Rect get normalizedSourceRect => Rect.fromLTRB(
        (leftX / math.max(1.0, pageWidth)).clamp(0.0, 1.0),
        (cropTopY / math.max(1.0, pageHeight)).clamp(0.0, 1.0),
        (rightX / math.max(1.0, pageWidth)).clamp(0.0, 1.0),
        (cropBottomY / math.max(1.0, pageHeight)).clamp(0.0, 1.0),
      );
}

/// One simultaneous musical event (single note or chord) along the horizontal stave strip.
class ScoreBeatEvent {
  final int index;
  final int segmentIndex;
  final int pageIndex;

  /// Horizontal position normalized `[0..1]` within its [StaveStripSegment].
  final double segmentFracX;

  /// Native page X coordinate (average of notes in this beat/chord).
  final double nativeX;

  /// Exact MIDI note numbers (`21 = A0 .. 60 = C4 .. 108 = C8`) derived from
  /// note letter, accidental, vertical position relative to stafflines, and clef.
  final Set<int> midiNotes;

  /// Pitch classes (`0 = C, 1 = C#, ..., 11 = B`) present in this beat/chord.
  final Set<int> pitchClasses;

  /// L2-normalized 12-bin chroma template (fallback when octave is unavailable).
  final Float64List chromaTemplate;

  /// Original annotated notes belonging to this beat/chord (used to draw played-note boxes).
  final List<CmusicNote> notes;

  const ScoreBeatEvent({
    required this.index,
    required this.segmentIndex,
    required this.pageIndex,
    required this.segmentFracX,
    required this.nativeX,
    required this.midiNotes,
    required this.pitchClasses,
    required this.chromaTemplate,
    this.notes = const [],
  });
}

enum _StaffClefKind { treble, bass, alto, tenor }

class _FiveLineStaff {
  final double topY;
  final double bottomY;
  final double middleY;
  final double lineSpace;
  final double stepY; // half a line space = 1 diatonic step
  final List<(double x, _StaffClefKind kind)> clefs;
  final _StaffClefKind defaultClef;

  const _FiveLineStaff({
    required this.topY,
    required this.bottomY,
    required this.middleY,
    required this.lineSpace,
    required this.stepY,
    required this.clefs,
    required this.defaultClef,
  });

  _StaffClefKind clefAtX(double x) {
    _StaffClefKind active = defaultClef;
    for (final c in clefs) {
      if (c.$1 <= x + lineSpace) {
        active = c.$2;
      } else {
        break;
      }
    }
    return active;
  }
}

class _RowCluster {
  double sumCenterY = 0;
  int count = 0;
  double minTop = double.infinity;
  double maxBottom = double.negativeInfinity;
  double minX = double.infinity;
  double maxX = double.negativeInfinity;

  void addRect(Rect r, double centerY) {
    sumCenterY += centerY;
    count++;
    if (r.top < minTop) minTop = r.top;
    if (r.bottom > maxBottom) maxBottom = r.bottom;
    if (r.left < minX) minX = r.left;
    if (r.right > maxX) maxX = r.right;
  }

  double get meanCenterY => count > 0 ? sumCenterY / count : 0.0;
  double get spanHeight => math.max(1.0, maxBottom - minTop);
}

/// Breaks `.cmusic` pages into stave/system slices with configurable vertical padding
/// and extracts a chronological timeline of annotated notes/chords for mic auto-scroll.
class StaveStripFraming {
  static const Map<String, int> _letterToSemitone = {
    'c': 0,
    'd': 2,
    'e': 4,
    'f': 5,
    'g': 7,
    'a': 9,
    'b': 11,
  };

  static const Map<String, int> _letterToDiatonic = {
    'c': 0,
    'd': 1,
    'e': 2,
    'f': 3,
    'g': 4,
    'a': 5,
    'b': 6,
  };

  static int _accidentalOffset(String accidental) {
    switch (accidental.trim().toLowerCase()) {
      case 'sharp':
        return 1;
      case 'flat':
        return -1;
      case 'double_sharp':
        return 2;
      case 'double_flat':
        return -2;
      default:
        return 0;
    }
  }

  /// Convert a CheatMusic note letter (`a`–`g`) + accidental into a pitch class `0..11`
  /// (`0 = C, 1 = C#, ..., 11 = B`), or `null` if unlabeled.
  static int? pitchClassForNote(String letter, String accidental) {
    final base = _letterToSemitone[letter.trim().toLowerCase()];
    if (base == null) return null;
    final offset = _accidentalOffset(accidental);
    return ((base + offset) % 12 + 12) % 12;
  }

  /// Derive the exact MIDI note number (`21 = A0 .. 60 = C4 .. 108 = C8`) from a note's
  /// letter, accidental, vertical position relative to the 5-line staff, and clef.
  static int? midiForNoteOnStaff({
    required String letter,
    required String accidental,
    required double noteCenterY,
    required double middleLineY,
    required double diatonicStepY,
    required String clef,
  }) {
    final l = letter.trim().toLowerCase();
    final diatonicIdx = _letterToDiatonic[l];
    final semitone = _letterToSemitone[l];
    if (diatonicIdx == null || semitone == null || diatonicStepY <= 0.1) return null;

    // Reference diatonic index (`octave * 7 + letterIdx`, C0 = 0) of the middle staff line:
    // Treble = B4 (34), Bass = D3 (22), Alto = C4 (28), Tenor = A3 (26).
    final int middleDiatonic;
    switch (clef.toLowerCase()) {
      case 'bass':
        middleDiatonic = 22;
      case 'alto':
        middleDiatonic = 28;
      case 'tenor':
        middleDiatonic = 26;
      default:
        middleDiatonic = 34; // treble
    }

    final stepsAboveMiddle = ((middleLineY - noteCenterY) / diatonicStepY).round();
    final estDiatonic = middleDiatonic + stepsAboveMiddle;
    final octave = ((estDiatonic - diatonicIdx) / 7.0).round();
    final midi = 12 * (octave + 1) + semitone + _accidentalOffset(accidental);
    return midi.clamp(21, 108);
  }

  /// Extract ordered top-to-bottom stave segments for [page].
  ///
  /// [verticalPaddingFraction] adds extra space above and below each stave's core
  /// vertical span (as a fraction of the stave's core height, e.g. `0.35` = 35% top
  /// and 35% bottom padding) so high/low ledger-line notes are never cut off.
  static List<StaveStripSegment> extractForPage(
    CmusicPage page, {
    required int pageIndex,
    required int startingGlobalIndex,
    double verticalPaddingFraction = 0.35,
    double? imageWidth,
    double? imageHeight,
  }) {
    final w = imageWidth ?? (page.width > 0 ? page.width.toDouble() : 1654.0);
    final h = imageHeight ?? (page.height > 0 ? page.height.toDouble() : 2339.0);
    final hBounds = MusicHorizontalBounds.fromPage(page, imageWidth: w, imageHeight: h);
    final padFrac = verticalPaddingFraction.clamp(0.0, 1.5);

    List<_RowCluster> rows = _clusterFromBarlines(page, h);
    if (rows.isEmpty) {
      rows = _clusterFromStaffLines(page, h);
    }

    if (rows.isEmpty) {
      return [
        StaveStripSegment(
          globalIndex: startingGlobalIndex,
          pageIndex: pageIndex,
          rowIndex: 0,
          rowsOnPage: 1,
          leftX: hBounds.left,
          rightX: hBounds.right,
          coreTopY: 0,
          coreBottomY: h,
          cropTopY: 0,
          cropBottomY: h,
          pageWidth: w,
          pageHeight: h,
        ),
      ];
    }

    // Refine horizontal bounds per row using clefs, notes, and staff lines on that row
    // so short final systems don't leave huge blank gaps when appended horizontally.
    final rowMinX = List<double>.generate(rows.length, (i) => rows[i].minX);
    final rowMaxX = List<double>.generate(rows.length, (i) => rows[i].maxX);

    void expandRowX(Rect r, double cy) {
      int best = 0;
      double bestDist = double.infinity;
      for (var i = 0; i < rows.length; i++) {
        final d = (cy - rows[i].meanCenterY).abs();
        if (d < bestDist) {
          bestDist = d;
          best = i;
        }
      }
      // Only include features reasonably close to this stave row.
      if (bestDist <= rows[best].spanHeight * 1.4) {
        if (r.left < rowMinX[best]) rowMinX[best] = r.left;
        if (r.right > rowMaxX[best]) rowMaxX[best] = r.right;
      }
    }

    for (final c in page.trebleClefs ?? const <CmusicFeature>[]) {
      expandRowX(c.rect, c.center.y);
    }
    for (final c in page.bassClefs ?? const <CmusicFeature>[]) {
      expandRowX(c.rect, c.center.y);
    }
    for (final n in page.notes ?? const <CmusicNote>[]) {
      expandRowX(n.rect, n.center.y);
    }
    for (final a in page.accidentals ?? const <CmusicFeature>[]) {
      expandRowX(a.rect, a.center.y);
    }
    for (final s in page.staffLines ?? const <CmusicStaffLine>[]) {
      final r = Rect.fromLTRB(
        math.min(s.topleft.x, s.bottomright.x),
        math.min(s.topleft.y, s.bottomright.y),
        math.max(s.topleft.x, s.bottomright.x),
        math.max(s.topleft.y, s.bottomright.y),
      );
      expandRowX(r, s.center.y);
    }

    final sideMargin = w * 0.015;
    final segments = <StaveStripSegment>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final coreTop = row.minTop.clamp(0.0, h);
      final coreBottom = row.maxBottom.clamp(coreTop + 1.0, h);
      final coreH = coreBottom - coreTop;

      final padPx = coreH * padFrac;
      final cropTop = (coreTop - padPx).clamp(0.0, h).toDouble();
      final cropBottom = (coreBottom + padPx).clamp(math.min(h, cropTop + 10.0), h).toDouble();

      double left = hBounds.left;
      double right = hBounds.right;
      if (rowMinX[i].isFinite && rowMaxX[i].isFinite && (rowMaxX[i] - rowMinX[i]) >= w * 0.15) {
        left = (rowMinX[i] - sideMargin).clamp(0.0, w);
        right = (rowMaxX[i] + sideMargin).clamp(left + 10.0, w);
      }

      segments.add(
        StaveStripSegment(
          globalIndex: startingGlobalIndex + i,
          pageIndex: pageIndex,
          rowIndex: i,
          rowsOnPage: rows.length,
          leftX: left,
          rightX: right,
          coreTopY: coreTop,
          coreBottomY: coreBottom,
          cropTopY: cropTop,
          cropBottomY: cropBottom,
          pageWidth: w,
          pageHeight: h,
        ),
      );
    }
    return segments;
  }

  /// Extract all horizontally-appendable stave segments across every page in [doc].
  static List<StaveStripSegment> extractAll(
    CmusicDocument doc, {
    double verticalPaddingFraction = 0.35,
  }) {
    final all = <StaveStripSegment>[];
    for (var i = 0; i < doc.pages.length; i++) {
      final page = doc.pages[i];
      final w = page.width > 0 ? page.width.toDouble() : null;
      final h = page.height > 0 ? page.height.toDouble() : null;
      final pageSegs = extractForPage(
        page,
        pageIndex: i,
        startingGlobalIndex: all.length,
        verticalPaddingFraction: verticalPaddingFraction,
        imageWidth: w,
        imageHeight: h,
      );
      all.addAll(pageSegs);
    }
    return all;
  }

  /// Build an ordered timeline of playable [ScoreBeatEvent]s (notes & chords)
  /// mapped onto [segments] for real-time microphone score-following.
  static List<ScoreBeatEvent> buildScoreTimeline(
    CmusicDocument doc,
    List<StaveStripSegment> segments,
  ) {
    if (segments.isEmpty) return const [];

    // Group segments by pageIndex and extract 5-line staffs + clefs per page.
    final segsByPage = <int, List<StaveStripSegment>>{};
    final staffsByPage = <int, List<_FiveLineStaff>>{};
    for (final seg in segments) {
      segsByPage.putIfAbsent(seg.pageIndex, () => []).add(seg);
      if (!staffsByPage.containsKey(seg.pageIndex) &&
          seg.pageIndex >= 0 &&
          seg.pageIndex < doc.pages.length) {
        staffsByPage[seg.pageIndex] = _extractFiveLineStaffs(
          doc.pages[seg.pageIndex],
          interpretTrebleAsAlto: doc.interpretTrebleAsAlto,
          interpretBassAsTenor: doc.interpretBassAsTenor,
        );
      }
    }

    final events = <ScoreBeatEvent>[];

    for (final seg in segments) {
      if (seg.pageIndex < 0 || seg.pageIndex >= doc.pages.length) continue;
      final page = doc.pages[seg.pageIndex];
      final notes = page.notes;
      if (notes == null || notes.isEmpty) continue;

      final pageSegs = segsByPage[seg.pageIndex]!;
      final pageStaffs = staffsByPage[seg.pageIndex] ?? const <_FiveLineStaff>[];

      // Collect labeled notes belonging to this stave segment, resolving exact MIDI octave.
      final segNotes = <(CmusicNote note, int pc, int? midi)>[];
      final widths = <double>[];

      for (final note in notes) {
        final pc = pitchClassForNote(note.letter, note.accidental);
        if (pc == null) continue;
        final cy = note.center.y;

        // Assign each note to the closest stave row on this page.
        StaveStripSegment closest = pageSegs.first;
        double bestDist = double.infinity;
        for (final candidate in pageSegs) {
          final midY = (candidate.coreTopY + candidate.coreBottomY) / 2.0;
          final d = (cy - midY).abs();
          if (d < bestDist) {
            bestDist = d;
            closest = candidate;
          }
        }
        if (closest.globalIndex != seg.globalIndex) continue;

        int? midi;
        if (pageStaffs.isNotEmpty) {
          _FiveLineStaff nearestStaff = pageStaffs.first;
          double bestStaffDist = double.infinity;
          for (final st in pageStaffs) {
            final d = (cy - st.middleY).abs();
            if (d < bestStaffDist) {
              bestStaffDist = d;
              nearestStaff = st;
            }
          }
          final clefKind = nearestStaff.clefAtX(note.center.x);
          midi = midiForNoteOnStaff(
            letter: note.letter,
            accidental: note.accidental,
            noteCenterY: cy,
            middleLineY: nearestStaff.middleY,
            diatonicStepY: nearestStaff.stepY,
            clef: clefKind.name,
          );
        }

        segNotes.add((note, pc, midi));
        if (note.width > 1.0) widths.add(note.width);
      }

      if (segNotes.isEmpty) continue;
      segNotes.sort((a, b) => a.$1.center.x.compareTo(b.$1.center.x));
      widths.sort();
      final medianNoteW = widths.isNotEmpty ? widths[widths.length ~/ 2] : 16.0;
      final chordClusterX = math.max(18.0, medianNoteW * 1.45);

      // Group vertically aligned notes into simultaneous chords/beats.
      var clusterStart = 0;
      while (clusterStart < segNotes.length) {
        var clusterEnd = clusterStart + 1;
        final anchorX = segNotes[clusterStart].$1.center.x;
        while (clusterEnd < segNotes.length &&
            (segNotes[clusterEnd].$1.center.x - anchorX) <= chordClusterX) {
          clusterEnd++;
        }

        double sumX = 0;
        final midis = <int>{};
        final pcs = <int>{};
        final beatNotes = <CmusicNote>[];
        final template = Float64List(12);
        for (var k = clusterStart; k < clusterEnd; k++) {
          final n = segNotes[k].$1;
          beatNotes.add(n);
          sumX += n.center.x;
          final pc = segNotes[k].$2;
          final midi = segNotes[k].$3;
          pcs.add(pc);
          if (midi != null) midis.add(midi);
          template[pc] += 1.0;
        }
        // L2-normalize template for fallback matching.
        double normSq = 0;
        for (var b = 0; b < 12; b++) {
          normSq += template[b] * template[b];
        }
        final norm = math.sqrt(normSq);
        if (norm > 0) {
          for (var b = 0; b < 12; b++) {
            template[b] /= norm;
          }
        }

        final meanX = sumX / (clusterEnd - clusterStart);
        final fracX = ((meanX - seg.leftX) / seg.cropWidth).clamp(0.0, 1.0);
        events.add(
          ScoreBeatEvent(
            index: events.length,
            segmentIndex: seg.globalIndex,
            pageIndex: seg.pageIndex,
            segmentFracX: fracX,
            nativeX: meanX,
            midiNotes: midis,
            pitchClasses: pcs,
            chromaTemplate: template,
            notes: beatNotes,
          ),
        );

        clusterStart = clusterEnd;
      }
    }

    return events;
  }

  /// Group a page's `staffLines` into individual 5-line staffs and attach `trebleClefs`
  /// and `bassClefs` so each note's exact octave can be derived from its Y position.
  static List<_FiveLineStaff> _extractFiveLineStaffs(
    CmusicPage page, {
    required bool interpretTrebleAsAlto,
    required bool interpretBassAsTenor,
  }) {
    final lines = page.staffLines;
    if (lines == null || lines.isEmpty) return const [];

    final sorted = List<CmusicStaffLine>.from(lines)
      ..sort((a, b) => a.center.y.compareTo(b.center.y));

    // Estimate the standard spacing between adjacent lines within a single 5-line staff.
    final positiveGaps = <double>[];
    for (var i = 1; i < sorted.length; i++) {
      final dy = sorted[i].center.y - sorted[i - 1].center.y;
      if (dy > 2.0) positiveGaps.add(dy);
    }
    if (positiveGaps.isEmpty) return const [];
    positiveGaps.sort();
    // 4 out of 5 gaps are intra-staff line spacings, so the ~30th percentile is lineSpace.
    final lineSpace = positiveGaps[(positiveGaps.length * 0.30).floor().clamp(0, positiveGaps.length - 1)];
    final intraStaffMaxGap = math.max(8.0, lineSpace * 1.9);
    final dupLineMinGap = lineSpace * 0.35;

    // Group into individual staffs (deduplicating nearly-coincident lines).
    final rawGroups = <List<double>>[];
    for (final s in sorted) {
      final y = s.center.y;
      if (rawGroups.isEmpty || (y - rawGroups.last.last) > intraStaffMaxGap) {
        rawGroups.add([y]);
      } else if ((y - rawGroups.last.last) >= dupLineMinGap) {
        rawGroups.last.add(y);
      }
    }

    // Keep valid staffs (at least 3 lines, ideally 5).
    final validGroups = rawGroups.where((g) => g.length >= 3).toList();
    if (validGroups.isEmpty) return const [];

    final trebleKind = interpretTrebleAsAlto ? _StaffClefKind.alto : _StaffClefKind.treble;
    final bassKind = interpretBassAsTenor ? _StaffClefKind.tenor : _StaffClefKind.bass;

    // Collect all clefs on this page.
    final allClefs = <(double x, double y, _StaffClefKind kind)>[];
    for (final c in page.trebleClefs ?? const <CmusicFeature>[]) {
      allClefs.add((c.center.x, c.center.y, trebleKind));
    }
    for (final c in page.bassClefs ?? const <CmusicFeature>[]) {
      allClefs.add((c.center.x, c.center.y, bassKind));
    }

    // Assign each clef to its vertically closest staff within reasonable distance.
    final clefsPerStaff = List<List<(double x, _StaffClefKind kind)>>.generate(
      validGroups.length,
      (_) => [],
    );
    for (final clef in allClefs) {
      int bestIdx = -1;
      double bestDist = double.infinity;
      for (var i = 0; i < validGroups.length; i++) {
        final g = validGroups[i];
        final mid = (g.first + g.last) / 2.0;
        final span = math.max(lineSpace * 4.0, g.last - g.first);
        final d = (clef.$2 - mid).abs();
        if (d < bestDist && d <= span * 1.2) {
          bestDist = d;
          bestIdx = i;
        }
      }
      if (bestIdx >= 0) {
        clefsPerStaff[bestIdx].add((clef.$1, clef.$3));
      }
    }

    final result = <_FiveLineStaff>[];
    for (var i = 0; i < validGroups.length; i++) {
      final g = validGroups[i];
      final topY = g.first;
      final bottomY = g.last;
      final span = math.max(lineSpace * 2.0, bottomY - topY);
      final actualLineSpace = span / math.max(1, g.length - 1);
      final middleY = g.length == 5 ? g[2] : (topY + bottomY) / 2.0;

      final staffClefs = clefsPerStaff[i]..sort((a, b) => a.$1.compareTo(b.$1));
      final defaultClef = staffClefs.isNotEmpty
          ? staffClefs.first.$2
          : (validGroups.length >= 2 && i.isOdd ? bassKind : trebleKind);

      result.add(
        _FiveLineStaff(
          topY: topY,
          bottomY: bottomY,
          middleY: middleY,
          lineSpace: actualLineSpace,
          stepY: actualLineSpace / 2.0,
          clefs: staffClefs,
          defaultClef: defaultClef,
        ),
      );
    }

    return result;
  }

  static List<_RowCluster> _clusterFromBarlines(CmusicPage page, double pageH) {
    final rawBars = page.barlines;
    if (rawBars == null || rawBars.isEmpty) return const [];

    final heights = rawBars.map((b) => b.height).where((v) => v > 1.0).toList()..sort();
    final medianBarH = heights.isNotEmpty ? heights[heights.length ~/ 2] : pageH * 0.12;
    final yTolerance = math.max(20.0, medianBarH * 0.55);

    final sortedBars = List<CmusicFeature>.from(rawBars)
      ..sort((a, b) => a.center.y.compareTo(b.center.y));

    final clusters = <_RowCluster>[];
    for (final bar in sortedBars) {
      final r = bar.rect;
      _RowCluster? match;
      for (final cluster in clusters) {
        final overlaps = r.top <= cluster.maxBottom && r.bottom >= cluster.minTop;
        final closeCenter = (bar.center.y - cluster.meanCenterY).abs() <= yTolerance;
        if (overlaps || closeCenter) {
          match = cluster;
          break;
        }
      }
      if (match != null) {
        match.addRect(r, bar.center.y);
      } else {
        clusters.add(_RowCluster()..addRect(r, bar.center.y));
      }
    }

    final valid = clusters.where((c) => c.spanHeight >= medianBarH * 0.35).toList();
    final rows = valid.isNotEmpty ? valid : clusters;
    rows.sort((a, b) => a.meanCenterY.compareTo(b.meanCenterY));
    return rows;
  }

  static List<_RowCluster> _clusterFromStaffLines(CmusicPage page, double pageH) {
    final lines = page.staffLines;
    if (lines == null || lines.isEmpty) return const [];

    final sorted = List<CmusicStaffLine>.from(lines)
      ..sort((a, b) => a.center.y.compareTo(b.center.y));

    // Estimate intra-staff spacing from small consecutive Y gaps.
    final gaps = <double>[];
    for (var i = 1; i < sorted.length; i++) {
      final dy = sorted[i].center.y - sorted[i - 1].center.y;
      if (dy > 1.0) gaps.add(dy);
    }
    if (gaps.isEmpty) return const [];
    gaps.sort();
    final staffLineGap = gaps[gaps.length ~/ 4];
    final breakThreshold = math.max(28.0, staffLineGap * 3.5);

    final clusters = <_RowCluster>[];
    for (var i = 0; i < sorted.length; i++) {
      final s = sorted[i];
      final r = Rect.fromLTRB(
        math.min(s.topleft.x, s.bottomright.x),
        math.min(s.topleft.y, s.bottomright.y),
        math.max(s.topleft.x, s.bottomright.x),
        math.max(s.topleft.y, s.bottomright.y),
      );
      if (clusters.isEmpty || (s.center.y - clusters.last.maxBottom) > breakThreshold) {
        clusters.add(_RowCluster()..addRect(r, s.center.y));
      } else {
        clusters.last.addRect(r, s.center.y);
      }
    }
    return clusters;
  }
}
