part of 'cmusic_reader_screen.dart';

extension _CmusicReaderPractice on _CmusicReaderScreenState {
  StaveFocusArea? get _activeFocusArea {
    if (!widget.settings.staveFocusMode || _mode != ReaderMode.view || _staveAreas.isEmpty) {
      return null;
    }
    return _staveAreas[_currentStaveIndex.clamp(0, _staveAreas.length - 1)];
  }

  void _focusStaveIndex(int index, {bool animate = true}) {
    if (_staveAreas.isEmpty) return;
    final clamped = index.clamp(0, _staveAreas.length - 1);
    final area = _staveAreas[clamped];
    _setState(() {
      _currentStaveIndex = clamped;
      _currentPage = area.pageIndex;
    });
    _preloadAround(area.pageIndex, bakeNow: true);
    _verticalViewportKey.currentState?.focusStaveArea(area, animate: animate);
    _scheduleSaveLastPosition();
    _imageVersion.value++;
  }

  void _stepStave(int delta) {
    if (_isStaveHalfPageTurnActive(context) && _stripSegments.isNotEmpty) {
      final nextState = _verticalViewportKey.currentState?.stepHalfPage(
        delta,
        animate: true,
        fallbackStaveIndex: _currentStaveIndex,
      );
      if (nextState != null) {
        final primarySegIdx =
            (delta >= 0 ? nextState.leftStaveIndex : nextState.rightStaveIndex)
                .clamp(0, _stripSegments.length - 1);
        final leftPage = _stripSegments[nextState.leftStaveIndex].pageIndex;
        final rightPage = _stripSegments[nextState.rightStaveIndex].pageIndex;
        final primarySeg = _stripSegments[primarySegIdx];
        final primaryPage = primarySeg.pageIndex;
        final mappedStaveIdx = _staveAreas.isNotEmpty
            ? StaveFocusFraming.findClosestIndex(
                _staveAreas,
                primaryPage,
                (primarySeg.coreTopY + primarySeg.coreBottomY) * 0.5,
              )
            : 0;
        _setState(() {
          _currentStripIndex = primarySegIdx;
          _currentStaveIndex = mappedStaveIdx;
          _currentPage = primaryPage;
        });
        _preloadAround(primaryPage, bakeNow: true);
        if (leftPage != primaryPage) unawaited(_ensureBaseDecoded(leftPage));
        if (rightPage != primaryPage) unawaited(_ensureBaseDecoded(rightPage));
        if (_musicFollowService.isActive && _scoreTimeline.isNotEmpty) {
          final curEv = _musicFollowService.currentEvent;
          final onVisibleHalf = curEv != null &&
              (curEv.segmentIndex == nextState.leftStaveIndex ||
                  curEv.segmentIndex == nextState.rightStaveIndex);
          if (!onVisibleHalf) {
            final firstOnTarget = _scoreTimeline.indexWhere((e) => e.segmentIndex == primarySegIdx);
            if (firstOnTarget >= 0) {
              _musicFollowService.syncToEventIndex(firstOnTarget);
            }
          }
        }
        _imageVersion.value++;
        return;
      }
    }
    if (_staveAreas.isEmpty) {
      _stepPage(delta);
      return;
    }
    _focusStaveIndex(_currentStaveIndex + delta, animate: true);
  }

  void _stepPageHalf(int delta) {
    final doc = _session?.document;
    if (doc == null || doc.pages.isEmpty) return;
    final nextState = _verticalViewportKey.currentState?.stepPageHalf(
      delta,
      animate: true,
      fallbackPageIndex: _currentPage,
    );
    if (nextState == null) {
      _stepPage(delta);
      return;
    }
    final primaryPage =
        (delta >= 0 ? nextState.topPageIndex : nextState.bottomPageIndex)
            .clamp(0, doc.pages.length - 1);
    _setState(() {
      _currentPage = primaryPage;
    });
    _preloadAround(primaryPage, bakeNow: true);
    if (nextState.topPageIndex != primaryPage) {
      unawaited(_ensureBaseDecoded(nextState.topPageIndex));
    }
    if (nextState.bottomPageIndex != primaryPage) {
      unawaited(_ensureBaseDecoded(nextState.bottomPageIndex));
    }
    if (_musicFollowService.isActive && _scoreTimeline.isNotEmpty) {
      final curEv = _musicFollowService.currentEvent;
      final onVisiblePage = curEv != null &&
          (curEv.pageIndex == nextState.topPageIndex ||
              curEv.pageIndex == nextState.bottomPageIndex);
      if (!onVisiblePage) {
        final firstOnTarget = _scoreTimeline.indexWhere((e) => e.pageIndex == primaryPage);
        if (firstOnTarget >= 0) {
          _musicFollowService.syncToEventIndex(firstOnTarget);
        }
      }
    }
    _imageVersion.value++;
  }

  void _jumpToStripSegment(int index, {bool animate = true}) {
    if (_stripSegments.isEmpty) return;
    final clamped = index.clamp(0, _stripSegments.length - 1);
    final seg = _stripSegments[clamped];
    _setState(() {
      _currentStripIndex = clamped;
      _currentPage = seg.pageIndex;
    });
    _preloadAround(seg.pageIndex, bakeNow: true);
    _stripViewportKey.currentState?.jumpToSegment(clamped, animate: animate);
    _scheduleSaveLastPosition();
    if (_scoreTimeline.isNotEmpty) {
      final firstEv = _scoreTimeline.indexWhere((e) => e.segmentIndex >= clamped);
      if (firstEv >= 0) {
        _musicFollowService.syncToEventIndex(firstEv);
      }
    }
  }

  void _stepStripSegment(int delta) {
    if (_stripSegments.isEmpty) return;
    final sec = _activePracticeSection;
    if (sec != null && !_pickingSectionStart && !_pickingSectionEnd) {
      final minSeg = sec.start.segmentIndex.clamp(0, _stripSegments.length - 1);
      final maxSeg = sec.end.segmentIndex.clamp(0, _stripSegments.length - 1);
      final next = _currentStripIndex + delta;
      if (delta > 0 && next > maxSeg) {
        _handleManualSectionLoopWrapped();
        _stripViewportKey.currentState?.scrollToPosition(sec.start, animate: true);
        return;
      }
      if (delta < 0 && next < minSeg) {
        _jumpToStripSegment(maxSeg, animate: true);
        return;
      }
    }
    _jumpToStripSegment(_currentStripIndex + delta, animate: true);
  }

  (int, int)? _resolveActiveLoopBounds() {
    final sec = _activePracticeSection;
    if (sec == null || _scoreTimeline.isEmpty) return null;
    return sec.resolveTimelineBounds(_scoreTimeline);
  }

  void _applyPracticeSection(PracticeSection? section) {
    final normalized = (section != null && _stripSegments.isNotEmpty)
        ? section.normalizedForSegments(_stripSegments.length)
        : null;
    _setState(() {
      _activePracticeSection = normalized;
      _sectionLoopCount = 0;
      _pickingSectionStart = false;
      _pickingSectionEnd = false;
      _draftSectionStart = null;
    });
    final loopBounds = _resolveActiveLoopBounds();
    _musicFollowService.setLoopBounds(loopBounds?.$1, loopBounds?.$2);
    _scorePlaybackService.setLoopBounds(loopBounds?.$1, loopBounds?.$2);
    _audioSyncService.setPracticeSectionLoop(normalized, _scoreTimeline);
    if (normalized != null) {
      _stripViewportKey.currentState?.scrollToPosition(normalized.start, animate: true);
      if (loopBounds != null) {
        _musicFollowService.syncToEventIndex(loopBounds.$1);
      }
    }
    _imageVersion.value++;
  }

  void _openPracticeSectionSheet() {
    if (_stripSegments.isEmpty) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => PracticeSectionSheet(
        settings: widget.settings,
        filePath: widget.filePath,
        segments: _stripSegments,
        currentPage: _currentPage,
        currentStripIndex: _currentStripIndex,
        activeSection: _activePracticeSection,
        loopCount: _sectionLoopCount,
        onSelectSection: _applyPracticeSection,
        onStartCustomPick: _beginCustomSectionPick,
      ),
    );
  }

  void _beginCustomSectionPick() {
    _setState(() {
      _pickingSectionStart = true;
      _pickingSectionEnd = false;
      _draftSectionStart = null;
    });
    _imageVersion.value++;
  }

  void _cancelCustomSectionPick() {
    _setState(() {
      _pickingSectionStart = false;
      _pickingSectionEnd = false;
      _draftSectionStart = null;
    });
    _imageVersion.value++;
  }

  void _handleStripPointPicked(StripPosition pos) {
    if (_pickingSectionStart) {
      _setState(() {
        _draftSectionStart = pos;
        _pickingSectionStart = false;
        _pickingSectionEnd = true;
      });
      _imageVersion.value++;
      return;
    }
    if (_pickingSectionEnd && _draftSectionStart != null) {
      final start = _draftSectionStart!;
      _setState(() {
        _pickingSectionEnd = false;
      });
      unawaited(_promptSaveCustomSection(start, pos));
    }
  }

  Future<void> _promptSaveCustomSection(StripPosition a, StripPosition b) async {
    final existingCount = widget.settings.savedPracticeSectionsFor(widget.filePath).length;
    final draft = PracticeSection.custom(
      id: 'sec_${DateTime.now().microsecondsSinceEpoch}',
      name: 'Section ${existingCount + 1}',
      a: a,
      b: b,
      segmentCount: _stripSegments.length,
    );
    final controller = TextEditingController(text: draft.name);
    String? action;
    String enteredName = '';
    try {
      action = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Save Practice Section'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                draft.describeRange(_stripSegments),
                style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Section Name',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => Navigator.of(ctx).pop('save'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('cancel'),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop('once'),
              child: const Text('Loop Once'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop('save'),
              child: const Text('Save & Loop'),
            ),
          ],
        ),
      );
      enteredName = controller.text.trim();
    } finally {
      controller.dispose();
    }

    if (!mounted) return;
    if (action == null || action == 'cancel') {
      _setState(() => _draftSectionStart = null);
      _imageVersion.value++;
      return;
    }
    final finalized = draft.copyWith(
      name: enteredName.isNotEmpty ? enteredName : draft.name,
    );
    if (action == 'save') {
      await widget.settings.savePracticeSection(widget.filePath, finalized);
    }
    if (mounted) {
      _applyPracticeSection(finalized);
    }
  }

  void _handleManualSectionLoopWrapped() {
    if (!mounted) return;
    _setState(() => _sectionLoopCount++);
    final bounds = _resolveActiveLoopBounds();
    if (bounds != null) {
      _musicFollowService.syncToEventIndex(bounds.$1);
    }
  }

  void _handleMusicLoopWrapped(ScoreBeatEvent startEvent) {
    if (!mounted) return;
    _setState(() => _sectionLoopCount++);
  }

  bool _isStaveHalfPageTurnActive(BuildContext context) {
    return widget.settings.halfPageTurn &&
        widget.settings.staveFocusMode &&
        !widget.settings.horizontalStaveStrip &&
        widget.settings.continuousScroll &&
        _mode == ReaderMode.view &&
        _isLandscape(context);
  }

  bool _isPageHalfTurnActive(BuildContext context) {
    return widget.settings.halfPageTurn &&
        !widget.settings.horizontalStaveStrip &&
        widget.settings.continuousScroll &&
        _mode == ReaderMode.view &&
        !_isLandscape(context);
  }

  void _openStavePaddingSheet() {
    double? dragPadding;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => ListenableBuilder(
          listenable: widget.settings,
          builder: (ctx, _) {
            final theme = Theme.of(ctx);
            final activeVal = dragPadding ?? widget.settings.staveVerticalPadding;
            final pct = (activeVal * 100).round();
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 22),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.35),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Stave Top & Bottom Padding',
                            style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                          ),
                        ),
                        Text(
                          '$pct%',
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Increase padding to keep high or low ledger-line notes visible above and below each stave.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Slider(
                      value: activeVal,
                      min: 0.0,
                      max: 1.0,
                      divisions: 20,
                      label: '$pct%',
                      onChanged: (v) => setSheetState(() => dragPadding = v),
                      onChangeEnd: (v) {
                        setSheetState(() => dragPadding = null);
                        unawaited(widget.settings.setStaveVerticalPadding(v));
                      },
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
