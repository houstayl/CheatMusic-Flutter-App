import 'dart:convert';

import '../models/cmusic_models.dart';

class _PageSnapshot {
  final int pageIndex;
  final String label;
  final String? notesJson;
  final String? accidentalsJson;

  const _PageSnapshot({
    required this.pageIndex,
    required this.label,
    required this.notesJson,
    required this.accidentalsJson,
  });

  static _PageSnapshot capture(CmusicDocument doc, int pageIndex, String label) {
    final page = doc.pages[pageIndex];
    return _PageSnapshot(
      pageIndex: pageIndex,
      label: label,
      notesJson: page.notes == null
          ? null
          : jsonEncode(page.notes!.map((n) => n.toJson()).toList()),
      accidentalsJson: page.accidentals == null
          ? null
          : jsonEncode(page.accidentals!.map((a) => a.toJson()).toList()),
    );
  }

  void restoreTo(CmusicDocument doc) {
    final oldPage = doc.pages[pageIndex];
    final restoredNotes = notesJson == null
        ? null
        : (jsonDecode(notesJson!) as List<dynamic>)
            .map((e) => CmusicNote.fromJson(e as Map<String, dynamic>))
            .toList();
    final restoredAccs = accidentalsJson == null
        ? null
        : (jsonDecode(accidentalsJson!) as List<dynamic>)
            .map((e) => CmusicFeature.fromJson(e as Map<String, dynamic>))
            .toList();

    doc.pages[pageIndex] = CmusicPage(
      index: oldPage.index,
      imageEntry: oldPage.imageEntry,
      bwImageEntry: oldPage.bwImageEntry,
      width: oldPage.width,
      height: oldPage.height,
      staffLines: oldPage.staffLines,
      trebleClefs: oldPage.trebleClefs,
      bassClefs: oldPage.bassClefs,
      barlines: oldPage.barlines,
      accidentals: restoredAccs,
      notes: restoredNotes,
      regions: oldPage.regions,
    );
  }
}

/// Lightweight per-page undo/redo stack with dirty-state tracking.
class CmusicUndoManager {
  final int maxDepth;
  final List<_PageSnapshot> _undoStack = [];
  final List<_PageSnapshot> _redoStack = [];
  int _revision = 0;
  int _savedRevision = 0;

  CmusicUndoManager({this.maxDepth = 60});

  bool get canUndo => _undoStack.isNotEmpty;
  bool get canRedo => _redoStack.isNotEmpty;
  bool get isDirty => _revision != _savedRevision;

  void markSaved() {
    _savedRevision = _revision;
  }

  void clear() {
    _undoStack.clear();
    _redoStack.clear();
    _revision = 0;
    _savedRevision = 0;
  }

  /// Capture the current state of [pageIndex] before applying a mutation.
  void pushSnapshot(CmusicDocument doc, int pageIndex, String label) {
    _undoStack.add(_PageSnapshot.capture(doc, pageIndex, label));
    if (_undoStack.length > maxDepth) {
      _undoStack.removeAt(0);
    }
    _redoStack.clear();
    _revision++;
  }

  /// Undo the most recent edit and return the affected page index (or null).
  int? undo(CmusicDocument doc) {
    if (_undoStack.isEmpty) return null;
    final prev = _undoStack.removeLast();
    _redoStack.add(_PageSnapshot.capture(doc, prev.pageIndex, prev.label));
    prev.restoreTo(doc);
    _revision--;
    return prev.pageIndex;
  }

  /// Redo the most recently undone edit and return the affected page index (or null).
  int? redo(CmusicDocument doc) {
    if (_redoStack.isEmpty) return null;
    final next = _redoStack.removeLast();
    _undoStack.add(_PageSnapshot.capture(doc, next.pageIndex, next.label));
    next.restoreTo(doc);
    _revision++;
    return next.pageIndex;
  }
}
