part of 'cmusic_reader_screen.dart';

extension _CmusicReaderEdit on _CmusicReaderScreenState {
  // ── Edit Mode & Add Mode Operations ───────────────────────────────────────

  void _clearSelection() {
    if (_selectedFeature == null) return;
    _setState(() {
      _selectedPageIndex = null;
      _selectedFeature = null;
    });
    _imageVersion.value++;
  }

  void _handleCanvasTapInEditMode(int pageIndex, Offset imgPos, double hitPadImg, double screenFracX) {
    final doc = _session?.document;
    if (doc == null || pageIndex < 0 || pageIndex >= doc.pages.length) return;
    final page = doc.pages[pageIndex];

    CmusicFeature? best;
    double bestDistSq = double.infinity;

    void checkList(List<CmusicFeature>? items) {
      if (items == null) return;
      for (final f in items) {
        final expanded = f.rect.inflate(hitPadImg);
        if (!expanded.contains(imgPos)) continue;
        final dx = f.center.x - imgPos.dx;
        final dy = f.center.y - imgPos.dy;
        final d2 = dx * dx + dy * dy;
        if (d2 < bestDistSq) {
          bestDistSq = d2;
          best = f;
        }
      }
    }

    checkList(page.notes);
    checkList(page.accidentals);

    _setState(() {
      _selectedPageIndex = best != null ? pageIndex : null;
      _selectedFeature = best;
      if (best != null) {
        _inspectorOnLeft = screenFracX >= 0.5;
      }
    });
    _imageVersion.value++;
  }

  void _mutateSelected(
    String label,
    void Function(CmusicPage page, CmusicFeature feature) fn, {
    String? coalesceKind,
  }) {
    final doc = _session?.document;
    final pageIdx = _selectedPageIndex;
    final feat = _selectedFeature;
    if (doc == null || pageIdx == null || feat == null) return;

    final now = DateTime.now();
    final canCoalesce = coalesceKind != null &&
        _lastNudgeKind == coalesceKind &&
        identical(_lastNudgeTarget, feat) &&
        _lastNudgeAt != null &&
        now.difference(_lastNudgeAt!).inMilliseconds <= 650 &&
        _undoManager.canUndo;
    if (!canCoalesce) {
      _undoManager.pushSnapshot(doc, pageIdx, label);
    }
    _lastNudgeKind = coalesceKind;
    _lastNudgeTarget = coalesceKind != null ? feat : null;
    _lastNudgeAt = coalesceKind != null ? now : null;

    fn(doc.pages[pageIdx], feat);
    _setState(() {});
    unawaited(_rebakePageNow(pageIdx));
  }

  void _onSetLetter(String letter) {
    _mutateSelected('Set letter', (_, f) {
      f.letter = letter;
    });
  }

  void _onSetAccidental(String accidental) {
    _mutateSelected('Set accidental', (_, f) {
      f.accidental = accidental;
    });
  }

  void _onNudgeBorder({
    double dLeft = 0,
    double dTop = 0,
    double dRight = 0,
    double dBottom = 0,
  }) {
    _mutateSelected(
      'Adjust border',
      (page, f) {
        final maxW = page.width > 0 ? page.width.toDouble() - 1 : 10000.0;
        final maxH = page.height > 0 ? page.height.toDouble() - 1 : 10000.0;
        final maxL = math.max(0.0, math.min(maxW, f.bottomright.x - 2));
        final maxT = math.max(0.0, math.min(maxH, f.bottomright.y - 2));
        final newL = (f.topleft.x + dLeft).clamp(0.0, maxL).toDouble();
        final newT = (f.topleft.y + dTop).clamp(0.0, maxT).toDouble();
        final minR = math.min(maxW, newL + 2);
        final minB = math.min(maxH, newT + 2);
        final newR = (f.bottomright.x + dRight).clamp(minR, maxW).toDouble();
        final newB = (f.bottomright.y + dBottom).clamp(minB, maxH).toDouble();
        f.topleft.x = newL;
        f.topleft.y = newT;
        f.bottomright.x = newR;
        f.bottomright.y = newB;
      },
      coalesceKind: 'nudge_border',
    );
  }

  void _onNudgeCenter({double dx = 0, double dy = 0}) {
    _mutateSelected(
      'Move center',
      (page, f) {
        final maxW = page.width > 0 ? page.width.toDouble() - 1 : 10000.0;
        final maxH = page.height > 0 ? page.height.toDouble() - 1 : 10000.0;
        f.center.x = (f.center.x + dx).clamp(0.0, maxW).toDouble();
        f.center.y = (f.center.y + dy).clamp(0.0, maxH).toDouble();
      },
      coalesceKind: 'nudge_center',
    );
  }

  void _onResetCenter() {
    _mutateSelected('Reset center', (_, f) {
      f.resetCenter();
    });
  }

  void _onDeleteSelected() {
    final doc = _session?.document;
    final pageIdx = _selectedPageIndex;
    final feat = _selectedFeature;
    if (doc == null || pageIdx == null || feat == null) return;

    _undoManager.pushSnapshot(doc, pageIdx, 'Delete feature');
    _lastNudgeKind = null;
    _lastNudgeTarget = null;
    final page = doc.pages[pageIdx];
    if (feat is CmusicNote) {
      final removedIdx = page.notes?.indexOf(feat) ?? -1;
      if (removedIdx >= 0) {
        page.notes!.removeAt(removedIdx);
        // Keep region.noteIndices consistent after deleting a note.
        final regions = page.regions;
        if (regions != null) {
          for (final reg in regions) {
            reg.noteIndices = [
              for (final idx in reg.noteIndices)
                if (idx < removedIdx)
                  idx
                else if (idx > removedIdx)
                  idx - 1,
            ];
          }
        }
      }
    } else {
      final removedIdx = page.accidentals?.indexOf(feat) ?? -1;
      if (removedIdx >= 0) {
        page.accidentals!.removeAt(removedIdx);
        final regions = page.regions;
        if (regions != null) {
          for (final reg in regions) {
            reg.accidentalIndices = [
              for (final idx in reg.accidentalIndices)
                if (idx < removedIdx)
                  idx
                else if (idx > removedIdx)
                  idx - 1,
            ];
          }
        }
      }
    }
    _setState(() {
      _selectedPageIndex = null;
      _selectedFeature = null;
    });
    unawaited(_rebakePageNow(pageIdx));
  }

  void _onAddBoxDrawn(int pageIndex, Rect imgRect, double screenFracX) {
    final doc = _session?.document;
    if (doc == null || pageIndex < 0 || pageIndex >= doc.pages.length) return;
    if (imgRect.width < 4 || imgRect.height < 4) return;

    _undoManager.pushSnapshot(doc, pageIndex, 'Add feature');
    final oldPage = doc.pages[pageIndex];
    final tl = CmusicPoint(imgRect.left.roundToDouble(), imgRect.top.roundToDouble());
    final br = CmusicPoint(imgRect.right.roundToDouble(), imgRect.bottom.roundToDouble());
    final center = CmusicPoint(
      ((tl.x + br.x) / 2).roundToDouble(),
      ((tl.y + br.y) / 2).roundToDouble(),
    );

    CmusicFeature created;
    if (_addCategory == AddCategory.note) {
      final note = CmusicNote(
        topleft: tl,
        bottomright: br,
        center: center,
        noteType: _addNoteType,
        autoExtended: true,
      );
      final notes = oldPage.notes ?? <CmusicNote>[];
      notes.add(note);
      if (oldPage.notes == null) {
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
          accidentals: oldPage.accidentals,
          notes: notes,
          regions: oldPage.regions,
        );
      }
      created = note;
    } else {
      final acc = CmusicFeature(
        topleft: tl,
        bottomright: br,
        center: center,
        type: _addAccidentalType,
      );
      final accs = oldPage.accidentals ?? <CmusicFeature>[];
      accs.add(acc);
      if (oldPage.accidentals == null) {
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
          accidentals: accs,
          notes: oldPage.notes,
          regions: oldPage.regions,
        );
      }
      created = acc;
    }

    _setState(() {
      _selectedPageIndex = pageIndex;
      _selectedFeature = created;
      _inspectorOnLeft = screenFracX >= 0.5;
    });
    unawaited(_rebakePageNow(pageIndex));
  }

  void _undo() {
    final doc = _session?.document;
    if (doc == null || !_undoManager.canUndo) return;
    _lastNudgeKind = null;
    _lastNudgeTarget = null;
    final pageIdx = _undoManager.undo(doc);
    if (pageIdx == null) return;
    if (_mode == ReaderMode.view) {
      _rebuildStaveStrip(doc);
    }
    _setState(() {
      _selectedPageIndex = null;
      _selectedFeature = null;
    });
    unawaited(_rebakePageNow(pageIdx));
  }

  void _redo() {
    final doc = _session?.document;
    if (doc == null || !_undoManager.canRedo) return;
    _lastNudgeKind = null;
    _lastNudgeTarget = null;
    final pageIdx = _undoManager.redo(doc);
    if (pageIdx == null) return;
    if (_mode == ReaderMode.view) {
      _rebuildStaveStrip(doc);
    }
    _setState(() {
      _selectedPageIndex = null;
      _selectedFeature = null;
    });
    unawaited(_rebakePageNow(pageIdx));
  }

  Future<bool> _saveDocument() async {
    final session = _session;
    if (session == null || _saving) return false;
    _setState(() => _saving = true);
    try {
      await session.save();
      _undoManager.markSaved();
      if (mounted) {
        _setState(() => _saving = false);
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Saved ${session.document.fileName}.cmusic'),
            duration: const Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return true;
    } catch (e) {
      if (mounted) {
        _setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Save failed: $e'),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return false;
    }
  }

  Future<bool> _confirmCanLeave() async {
    if (_musicFollowService.isRecording) {
      final recChoice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Recording in Progress'),
          content: const Text(
            'Stop and review your active sight-reading recording, or discard it and leave?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('cancel'),
              child: const Text('Keep Recording'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('discard'),
              child: const Text('Discard & Leave', style: TextStyle(color: AppColors.accentRedSoft)),
            ),
          ],
        ),
      );
      if (recChoice != 'discard' || !mounted) return false;
      final discarded = await _musicFollowService.stopRecording();
      if (discarded != null) {
        unawaited(File(discarded.audioPath).delete().catchError((_) => File(discarded.audioPath)));
      }
      if (!mounted) return false;
    }

    if (!_undoManager.isDirty) return true;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unsaved Changes'),
        content: const Text('Save your edits to this .cmusic file before leaving?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('cancel'),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop('discard'),
            child: const Text('Discard', style: TextStyle(color: AppColors.accentRedSoft)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop('save'),
            child: const Text('Save & Continue'),
          ),
        ],
      ),
    );
    if (choice == 'discard') return true;
    if (choice == 'save') return await _saveDocument();
    return false;
  }

  Future<void> _confirmAndExit() async {
    final ok = await _confirmCanLeave();
    if (ok && mounted) {
      Navigator.of(context).pop();
    }
  }
}
