part of 'cmusic_reader_screen.dart';

extension _CmusicReaderFollowAudio on _CmusicReaderScreenState {
  void _handleMusicEventTracked(ScoreBeatEvent event) {
    if (!mounted) return;
    final inStrip = widget.settings.horizontalStaveStrip;
    final inVertical = !inStrip && widget.settings.continuousScroll;
    if (!inStrip && !inVertical) return;

    final movedPosition =
        event.segmentIndex != _currentStripIndex || event.pageIndex != _currentPage;
    if (movedPosition) {
      _setState(() {
        _currentStripIndex = event.segmentIndex.clamp(0, math.max(0, _stripSegments.length - 1));
        _currentPage = event.pageIndex;
      });
      _scheduleSaveLastPosition();
    }

    // Drive viewport scroll first so any interrupted manual fling releases `_isActivelyScrolling`
    // before `_preloadAround` / `_drainBakeQueue` runs.
    if (inStrip) {
      _stripViewportKey.currentState?.scrollToEvent(event, animate: true);
      if (movedPosition ||
          (widget.settings.colorsEnabled && !_bakedImages.containsKey(event.pageIndex))) {
        _preloadAround(event.pageIndex, bakeNow: true);
      }
      // Proactively decode & bake the next page whenever playing on the last stave of a page.
      final nextSegIdx = event.segmentIndex + 1;
      if (nextSegIdx >= 0 && nextSegIdx < _stripSegments.length) {
        final nextPage = _stripSegments[nextSegIdx].pageIndex;
        if (nextPage != event.pageIndex && !_hasCachedDisplayImage(nextPage)) {
          unawaited(_ensureBaseDecoded(nextPage));
        }
      }
    } else if (_isStaveHalfPageTurnActive(context)) {
      _verticalViewportKey.currentState?.applyHalfPageForEvent(event, animate: true);
      if (movedPosition) {
        _preloadAround(event.pageIndex, bakeNow: true);
      }
      final halfState = _verticalViewportKey.currentState?.halfPageTurnState;
      if (halfState != null &&
          halfState.leftStaveIndex >= 0 &&
          halfState.leftStaveIndex < _stripSegments.length) {
        final leftPage = _stripSegments[halfState.leftStaveIndex].pageIndex;
        if (leftPage != event.pageIndex) {
          _preloadAround(leftPage, bakeNow: true);
        }
      }
    } else if (_isPageHalfTurnActive(context)) {
      _verticalViewportKey.currentState?.applyPageHalfForEvent(event, animate: true);
      if (movedPosition) {
        _preloadAround(event.pageIndex, bakeNow: true);
      }
      final pageHalf = _verticalViewportKey.currentState?.pageHalfTurnState;
      if (pageHalf != null && pageHalf.topPageIndex != event.pageIndex) {
        _preloadAround(pageHalf.topPageIndex, bakeNow: true);
      }
    } else {
      _verticalViewportKey.currentState?.scrollToEvent(event, _stripSegments, animate: true);
      if (movedPosition) {
        _preloadAround(event.pageIndex, bakeNow: true);
      }
    }
    _imageVersion.value++;
  }

  int _findStartEventIndexForCurrentViewport() {
    if (_musicFollowService.isActive) {
      return _musicFollowService.currentEventIndex;
    }
    if (widget.settings.horizontalStaveStrip) {
      final stripIdx = _stripViewportKey.currentState?.findClosestEventAtPlayhead();
      if (stripIdx != null) return stripIdx;
      final fallbackSeg = _pendingHorizontalPosition?.segmentIndex ?? _currentStripIndex;
      final firstInSeg = _scoreTimeline.indexWhere((e) => e.segmentIndex >= fallbackSeg);
      return firstInSeg >= 0 ? firstInSeg : 0;
    }
    final vertIdx = _verticalViewportKey.currentState?.findClosestEventAtViewport();
    if (vertIdx != null) return vertIdx;
    final firstOnPage = _scoreTimeline.indexWhere((e) => e.pageIndex >= _currentPage);
    return firstOnPage >= 0 ? firstOnPage : 0;
  }

  Future<void> _toggleMusicFollow() async {
    if (_musicFollowService.isRecording) {
      await _toggleSightReadRecording();
      return;
    }
    if (_musicFollowService.isActive) {
      await _musicFollowService.stop();
      return;
    }
    if (!MusicFollowService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Live microphone music auto-scroll is available on Android.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (_scoreTimeline.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No labeled notes found in this score to follow.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (_audioSyncService.isPlaying) {
      await _audioSyncService.pause();
    }
    if (_scorePlaybackService.isPlaying) {
      await _scorePlaybackService.pause();
    }
    if (!mounted) return;
    // Capture start event index BEFORE switching to Horizontal Scroll so the
    // vertical viewport state is still mounted and we don't reset to beat 0.
    final loopBounds = _resolveActiveLoopBounds();
    var startIdx = _findStartEventIndexForCurrentViewport();
    if (loopBounds != null && (startIdx < loopBounds.$1 || startIdx > loopBounds.$2)) {
      startIdx = loopBounds.$1;
    }
    final stayInVerticalLandscape = _isLandscapeVerticalScroll(context);
    if (!widget.settings.horizontalStaveStrip && !stayInVerticalLandscape) {
      await widget.settings.setHorizontalStaveStrip(true);
      if (!mounted) return;
    }
    await _musicFollowService.start(
      timeline: _scoreTimeline,
      initialIndex: startIdx,
      loopStartIndex: loopBounds?.$1,
      loopEndIndex: loopBounds?.$2,
    );
    if (mounted && _musicFollowService.isActive && startIdx < _scoreTimeline.length) {
      if (widget.settings.horizontalStaveStrip) {
        _stripViewportKey.currentState?.scrollToEvent(_scoreTimeline[startIdx], animate: true);
      } else if (_isStaveHalfPageTurnActive(context)) {
        _verticalViewportKey.currentState?.applyHalfPageForEvent(
          _scoreTimeline[startIdx],
          animate: true,
          resetToSingle: true,
        );
      } else if (_isPageHalfTurnActive(context)) {
        _verticalViewportKey.currentState?.applyPageHalfForEvent(
          _scoreTimeline[startIdx],
          animate: true,
          resetToSingle: true,
        );
      } else {
        _verticalViewportKey.currentState?.scrollToEvent(
          _scoreTimeline[startIdx],
          _stripSegments,
          animate: true,
          forceCenter: true,
        );
      }
    }
  }

  Future<void> _toggleMidiFollow() async {
    if (_musicFollowService.isRecording) {
      await _toggleSightReadRecording();
      return;
    }
    if (_musicFollowService.isMidiActive) {
      await _musicFollowService.stop();
      return;
    }
    if (!MusicFollowService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('USB & Bluetooth MIDI keyboard follow is available on Android.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (_scoreTimeline.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No labeled notes found in this score to follow.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (_audioSyncService.isPlaying) {
      await _audioSyncService.pause();
    }
    if (_scorePlaybackService.isPlaying) {
      await _scorePlaybackService.pause();
    }
    if (!mounted) return;
    // Capture start event index BEFORE switching to Horizontal Scroll.
    final loopBounds = _resolveActiveLoopBounds();
    var startIdx = _findStartEventIndexForCurrentViewport();
    if (loopBounds != null && (startIdx < loopBounds.$1 || startIdx > loopBounds.$2)) {
      startIdx = loopBounds.$1;
    }
    final stayInVerticalLandscape = _isLandscapeVerticalScroll(context);
    if (!widget.settings.horizontalStaveStrip && !stayInVerticalLandscape) {
      await widget.settings.setHorizontalStaveStrip(true);
      if (!mounted) return;
    }
    await _musicFollowService.startMidi(
      timeline: _scoreTimeline,
      initialIndex: startIdx,
      loopStartIndex: loopBounds?.$1,
      loopEndIndex: loopBounds?.$2,
    );
    if (mounted && _musicFollowService.isMidiActive && startIdx < _scoreTimeline.length) {
      if (widget.settings.horizontalStaveStrip) {
        _stripViewportKey.currentState?.scrollToEvent(_scoreTimeline[startIdx], animate: true);
      } else if (_isStaveHalfPageTurnActive(context)) {
        _verticalViewportKey.currentState?.applyHalfPageForEvent(
          _scoreTimeline[startIdx],
          animate: true,
          resetToSingle: true,
        );
      } else if (_isPageHalfTurnActive(context)) {
        _verticalViewportKey.currentState?.applyPageHalfForEvent(
          _scoreTimeline[startIdx],
          animate: true,
          resetToSingle: true,
        );
      } else {
        _verticalViewportKey.currentState?.scrollToEvent(
          _scoreTimeline[startIdx],
          _stripSegments,
          animate: true,
          forceCenter: true,
        );
      }
      final devices = _musicFollowService.connectedMidiDevices;
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            devices.isEmpty
                ? 'MIDI Follow active — connect a USB or Bluetooth MIDI keyboard to play.'
                : 'MIDI Follow connected: ${devices.join(", ")}',
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _openSightReadVideoFromRecording(SightReadingRecording recording) async {
    final doc = _session?.document;
    if (!widget.settings.horizontalStaveStrip) {
      await widget.settings.setHorizontalStaveStrip(true);
    }
    final displayName = '${doc?.fileName ?? 'Score'} (Sight-Read)';
    final loaded = await _audioSyncService.loadRecordedSession(
      recording: recording,
      displayName: displayName,
      timeline: _scoreTimeline,
      activeSection: _activePracticeSection,
    );
    if (!mounted || !loaded) return;
    final initialPos = _audioSyncService.currentPlayheadPosition;
    if (initialPos != null) {
      _stripViewportKey.currentState?.scrollToPosition(initialPos, animate: false);
    }
    await _openVideoExportSheet(title: 'Save Sight-Reading Recording');
  }

  Future<void> _toggleSightReadRecording() async {
    final doc = _session?.document;
    if (_musicFollowService.isRecording) {
      final recording = await _musicFollowService.stopRecording();
      if (!mounted) return;
      if (recording == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Recording was too short to save.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      final loopBounds = _resolveActiveLoopBounds();
      final isLand = _isLandscape(context);
      final modeLabel = widget.settings.horizontalStaveStrip
          ? 'horizontal_scroll'
          : (isLand ? 'vertical_scroll_landscape' : 'vertical_scroll');
      bool handedOffToVideo = false;
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => MicFollowDiagnosticSheet(
          recording: recording,
          scoreFileName: doc?.fileName ?? 'Score',
          readerMode: modeLabel,
          orientation: isLand ? 'landscape' : 'portrait',
          limitRecoveryToScreen: widget.settings.limitRecoveryToScreen,
          loopStartIndex: loopBounds?.$1,
          loopEndIndex: loopBounds?.$2,
          timeline: _scoreTimeline,
          readerSettings: {
            'horizontalStaveStrip': widget.settings.horizontalStaveStrip,
            'staveFocusMode': widget.settings.staveFocusMode,
            'halfPageTurn': widget.settings.halfPageTurn,
            'autoCenterByBarlines': widget.settings.autoCenterByBarlines,
            'staveVerticalPadding': widget.settings.staveVerticalPadding,
            'showPlayheadCursor': widget.settings.showPlayheadCursor,
            'showPlayedNoteBoxes': widget.settings.showPlayedNoteBoxes,
          },
          pageCount: doc?.pages.length,
          staveCount: _stripSegments.length,
          canExportVideo: _stripSegments.isNotEmpty,
          onExportVideo: () {
            handedOffToVideo = true;
            unawaited(_openSightReadVideoFromRecording(recording));
          },
        ),
      );
      if (!handedOffToVideo && _audioSyncService.audioPath != recording.audioPath) {
        unawaited(
          File(recording.audioPath).delete().catchError((_) => File(recording.audioPath)),
        );
      }
      return;
    }

    if (!MusicFollowService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Mic Follow recording is available on Android.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (_scoreTimeline.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No labeled notes found in this score to record.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    if (_audioSyncService.hasAudio) {
      await _audioSyncService.unload();
    }
    if (!mounted) return;
    final loopBounds = _resolveActiveLoopBounds();
    var startIdx = _findStartEventIndexForCurrentViewport();
    if (loopBounds != null && (startIdx < loopBounds.$1 || startIdx > loopBounds.$2)) {
      startIdx = loopBounds.$1;
    }
    final stayInVerticalLandscape = _isLandscapeVerticalScroll(context);
    if (!widget.settings.horizontalStaveStrip && !stayInVerticalLandscape) {
      await widget.settings.setHorizontalStaveStrip(true);
      if (!mounted) return;
    }
    final tempDir = await getTemporaryDirectory();
    if (!mounted) return;
    final wavPath = p.join(
      tempDir.path,
      'cmusic_sightread_${DateTime.now().millisecondsSinceEpoch}.wav',
    );
    final started = await _musicFollowService.startRecording(
      timeline: _scoreTimeline,
      outputWavPath: wavPath,
      initialIndex: startIdx,
      loopStartIndex: loopBounds?.$1,
      loopEndIndex: loopBounds?.$2,
    );
    if (mounted && started) {
      _setState(() => _hideBottomOverlayBar = false);
      if (startIdx < _scoreTimeline.length) {
        if (widget.settings.horizontalStaveStrip) {
          _stripViewportKey.currentState?.scrollToEvent(_scoreTimeline[startIdx], animate: true);
        } else if (_isStaveHalfPageTurnActive(context)) {
          _verticalViewportKey.currentState?.applyHalfPageForEvent(
            _scoreTimeline[startIdx],
            animate: true,
            resetToSingle: true,
          );
        } else if (_isPageHalfTurnActive(context)) {
          _verticalViewportKey.currentState?.applyPageHalfForEvent(
            _scoreTimeline[startIdx],
            animate: true,
            resetToSingle: true,
          );
        } else {
          _verticalViewportKey.currentState?.scrollToEvent(
            _scoreTimeline[startIdx],
            _stripSegments,
            animate: true,
            forceCenter: true,
          );
        }
      }
    }
  }

  Future<void> _pickAndLoadAudio() async {
    if (!AudioSyncService.isSupportedPlatform) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Audio file sync & video export is available on Android.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    final pickedPath = await AudioSyncService.pickAudioFile();
    if (pickedPath == null || !mounted) return;

    if (_musicFollowService.isActive) {
      await _musicFollowService.stop();
      if (!mounted) return;
    }
    if (!widget.settings.horizontalStaveStrip) {
      await widget.settings.setHorizontalStaveStrip(true);
      if (!mounted) return;
    }

    _setState(() => _hideBottomOverlayBar = false);
    final ok = await _audioSyncService.loadAndAlignAudio(
      audioPath: pickedPath,
      timeline: _scoreTimeline,
      activeSection: _activePracticeSection,
    );
    if (ok && mounted) {
      final initialPos = _audioSyncService.currentPlayheadPosition;
      if (initialPos != null) {
        _stripViewportKey.currentState?.scrollToPosition(initialPos, animate: false);
      } else {
        _stripViewportKey.currentState?.scrollToFractionalEvent(0.0);
      }
    }
  }

  Future<void> _openVideoExportSheet({String? title}) async {
    final doc = _session?.document;
    if (doc == null || _stripSegments.isEmpty) return;
    if (!_audioSyncService.hasAudio) {
      await _pickAndLoadAudio();
      if (!mounted || !_audioSyncService.hasAudio) return;
    }
    if (_audioSyncService.isPlaying) {
      await _audioSyncService.pause();
    }
    if (_scorePlaybackService.isPlaying) {
      await _scorePlaybackService.pause();
    }
    if (!mounted) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => VideoExportSheet(
        scoreName: doc.fileName,
        title: title ?? 'Convert to Scrolling Score Video',
        audioService: _audioSyncService,
        activeSection: _activePracticeSection,
        initialShowPlayhead: widget.settings.showPlayheadCursor,
        initialShowBoxes: widget.settings.showPlayedNoteBoxes,
        onStartExport: ({
          required int width,
          required int height,
          required bool showPlayhead,
          required bool showPlayedNoteBoxes,
          required bool exportSectionOnly,
          required bool Function() isCancelled,
          required void Function(VideoExportProgress) onProgress,
        }) =>
            _exportScrollingScoreVideo(
          doc: doc,
          width: width,
          height: height,
          showPlayhead: showPlayhead,
          showPlayedNoteBoxes: showPlayedNoteBoxes,
          exportSectionOnly: exportSectionOnly,
          isCancelled: isCancelled,
          onProgress: onProgress,
        ),
      ),
    );
  }

  /// Bake only the needed score pages (using current color scheme) to temp PNGs and run native MP4 export.
  Future<VideoExportResult> _exportScrollingScoreVideo({
    required CmusicDocument doc,
    required int width,
    required int height,
    required bool showPlayhead,
    required bool showPlayedNoteBoxes,
    required bool exportSectionOnly,
    required bool Function() isCancelled,
    required void Function(VideoExportProgress) onProgress,
  }) async {
    final session = _session;
    if (session == null) {
      throw StateError('Score is not loaded.');
    }

    final tempRoot = await getTemporaryDirectory();
    final pagesDir = Directory(
      p.join(tempRoot.path, 'cmusic_vid_pages_${DateTime.now().millisecondsSinceEpoch}'),
    );
    await pagesDir.create(recursive: true);

    try {
      // Filter pages to the exported practice section (with ±1 neighboring stave buffer for
      // lookahead margins) so exporting a 1-stave loop doesn't bake all 40 pages of a sonata.
      final activeSec = exportSectionOnly ? _activePracticeSection : null;
      final neededPagesSet = <int>{};
      if (activeSec != null && _stripSegments.isNotEmpty) {
        final sLo = math.max(0, activeSec.start.segmentIndex - 1);
        final sHi = math.min(_stripSegments.length - 1, activeSec.end.segmentIndex + 1);
        for (var sIdx = sLo; sIdx <= sHi; sIdx++) {
          neededPagesSet.add(_stripSegments[sIdx].pageIndex);
        }
      } else {
        for (final seg in _stripSegments) {
          neededPagesSet.add(seg.pageIndex);
        }
      }
      final neededPages = neededPagesSet.toList()..sort();
      final pagePaths = <int, String>{};
      final colorsOn = widget.settings.colorsEnabled;
      final scheme = widget.settings.activeScheme;

      for (var i = 0; i < neededPages.length; i++) {
        if (isCancelled()) {
          throw StateError('Export cancelled.');
        }
        final pageIdx = neededPages[i];
        onProgress(
          VideoExportProgress(
            progress: 0.02 * ((i + 1) / math.max(1, neededPages.length)),
            stage: 'Preparing page ${i + 1} of ${neededPages.length}...',
          ),
        );
        final rawBytes = session.readPageImageBytes(pageIdx);
        if (rawBytes == null) continue;

        final outFile = File(p.join(pagesDir.path, 'page_$pageIdx.png'));
        if (!colorsOn) {
          await outFile.writeAsBytes(rawBytes);
          pagePaths[pageIdx] = outFile.path;
        } else {
          final cachedBaked = _bakedImages[pageIdx];
          ui.Image? tempBase;
          ui.Image? tempBaked;
          ui.Image? clonedCached;
          try {
            ui.Image targetImg;
            if (cachedBaked != null) {
              clonedCached = cachedBaked.clone();
              targetImg = clonedCached;
            } else {
              final codec = await ui.instantiateImageCodec(rawBytes);
              final frame = await codec.getNextFrame();
              codec.dispose();
              tempBase = frame.image;
              tempBaked = await SheetMusicPainter.bakeColoredPage(
                tempBase,
                doc.pages[pageIdx],
                scheme,
              );
              targetImg = tempBaked;
            }
            if (isCancelled()) {
              throw StateError('Export cancelled.');
            }
            final byteData = await targetImg.toByteData(format: ui.ImageByteFormat.png);
            if (byteData != null) {
              await outFile.writeAsBytes(byteData.buffer.asUint8List());
              pagePaths[pageIdx] = outFile.path;
            }
          } finally {
            clonedCached?.dispose();
            tempBaked?.dispose();
            tempBase?.dispose();
          }
        }
      }

      if (isCancelled()) {
        throw StateError('Export cancelled.');
      }

      return await _audioSyncService.exportScrollingVideo(
        scoreName: doc.fileName,
        segments: _stripSegments,
        timeline: _scoreTimeline,
        pageImagePaths: pagePaths,
        width: width,
        height: height,
        showPlayhead: showPlayhead,
        showPlayedNoteBoxes: showPlayedNoteBoxes,
        sectionOnly: activeSec,
        onProgress: onProgress,
      );
    } finally {
      try {
        if (await pagesDir.exists()) {
          await pagesDir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }
}
