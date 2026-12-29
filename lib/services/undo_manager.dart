import 'dart:convert';

import '../models/cmusic_models.dart';

class _PageSnapshot {
  final int pageIndex;
  final String label;
  final int stateId;
  final String? notesJson;
  final String? accidentalsJson;

  const _PageSnapshot({
    required this.pageIndex,
    required this.label,
    required this.stateId,
    required this.notesJson,
    required this.accidentalsJson,
  });

  static _PageSnapshot capture(
    CmusicDocument doc,
    int pageIndex,
    String label,
    int stateId,
  ) {
    final page = doc.pages[pageIndex];
    return _PageSnapshot(
      pageIndex: pageIndex,
      label: label,
      stateId: stateId,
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

/// Lightweight per-page undo/redo stack with unique state-ID dirty tracking.
class CmusicUndoManager {
  final int maxDepth;
  final List<_PageSnapshot> _undoStack = [];
  final List<_PageSnapshot> _redoStack = [];
  int _nextStateId = 1;
  int _currentStateId = 0;
  int _savedStateId = 0;

  CmusicUndoManager({this.maxDepth = 60});

  bool get canUndo => _undoStack.isNotEmpty;
  bool get canRedo => _redoStack.isNotEmpty;
  bool get isDirty => _currentStateId != _savedStateId;

  void markSaved() {
    _savedStateId = _currentStateId;
  }

  void clear() {
    _undoStack.clear();
    _redoStack.clear();
    _nextStateId = 1;
    _currentStateId = 0;
    _savedStateId = 0;
  }

  /// Capture the current state of [pageIndex] before applying a mutation.
  void pushSnapshot(CmusicDocument doc, int pageIndex, String label) {
    _undoStack.add(_PageSnapshot.capture(doc, pageIndex, label, _currentStateId));
    if (_undoStack.length > maxDepth) {
      _undoStack.removeAt(0);
    }
    _redoStack.clear();
    _currentStateId = _nextStateId++;
  }

  /// Undo the most recent edit and return the affected page index (or null).
  int? undo(CmusicDocument doc) {
    if (_undoStack.isEmpty) return null;
    final prev = _undoStack.removeLast();
    _redoStack.add(_PageSnapshot.capture(doc, prev.pageIndex, prev.label, _currentStateId));
    prev.restoreTo(doc);
    _currentStateId = prev.stateId;
    return prev.pageIndex;
  }

  /// Redo the most recently undone edit and return the affected page index (or null).
  int? redo(CmusicDocument doc) {
    if (_redoStack.isEmpty) return null;
    final next = _redoStack.removeLast();
    _undoStack.add(_PageSnapshot.capture(doc, next.pageIndex, next.label, _currentStateId));
    next.restoreTo(doc);
    _currentStateId = next.stateId;
    return next.pageIndex;
  }
}
