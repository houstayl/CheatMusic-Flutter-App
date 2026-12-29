import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../rendering/stave_strip_framing.dart';
import '../services/mic_follow_diagnostics.dart';
import '../services/music_follow_service.dart';
import '../theme/app_colors.dart';

enum _DiagnosticMarkerFilter { all, manualDrags, autoJumps }

/// Post-recording review & diagnostic export sheet for Mic Follow sight-reading sessions.
///
/// Highlights manual cursor drags as the primary optimization metric, surfaces audio health
/// and hands-free streaks, offers 1-tap environment context tags, and exports a self-contained
/// `.zip` (`audio.wav` + `session.json` + `summary.txt`) directly to `Downloads/CheatMusic Diagnostics/`
/// and Android's native Share Sheet (e.g., Google Drive).
class MicFollowDiagnosticSheet extends StatefulWidget {
  final SightReadingRecording recording;
  final String scoreFileName;
  final String readerMode;
  final String orientation;
  final bool limitRecoveryToScreen;
  final int? loopStartIndex;
  final int? loopEndIndex;
  final List<ScoreBeatEvent> timeline;
  final Map<String, dynamic> readerSettings;
  final int? pageCount;
  final int? staveCount;
  final bool canExportVideo;
  final VoidCallback? onExportVideo;

  const MicFollowDiagnosticSheet({
    super.key,
    required this.recording,
    required this.scoreFileName,
    required this.readerMode,
    required this.orientation,
    required this.limitRecoveryToScreen,
    this.loopStartIndex,
    this.loopEndIndex,
    required this.timeline,
    this.readerSettings = const {},
    this.pageCount,
    this.staveCount,
    this.canExportVideo = true,
    this.onExportVideo,
  });

  @override
  State<MicFollowDiagnosticSheet> createState() => _MicFollowDiagnosticSheetState();
}

class _MicFollowDiagnosticSheetState extends State<MicFollowDiagnosticSheet> {
  late List<MicFollowErrorMarker> _markers;
  final Map<String, TextEditingController> _noteControllers = {};
  final TextEditingController _sessionNotesController = TextEditingController();
  final Set<String> _selectedContextTags = {};
  _DiagnosticMarkerFilter _markerFilter = _DiagnosticMarkerFilter.all;

  bool _exporting = false;
  SavedDiagnosticFile? _savedFile;
  bool _dirtySinceSave = true;
  String? _exportError;
  bool _copiedSummary = false;
  int _manualCounter = 0;
  late MicFollowSessionMetrics _cachedMetrics;

  void _recomputeMetrics() {
    _cachedMetrics = MicFollowSessionMetrics.compute(
      durationMs: widget.recording.durationMs,
      trace: widget.recording.diagnosticTrace,
      markers: _markers,
    );
  }

  void _markDirty() {
    _dirtySinceSave = true;
  }

  @override
  void initState() {
    super.initState();
    _markers = MicFollowDiagnosticExporter.mergeWithAutoDetectedJumps(
      userMarkers: widget.recording.flaggedMarkers,
      trace: widget.recording.diagnosticTrace,
      timeline: widget.timeline,
    );
    _sessionNotesController.addListener(_markDirty);
    for (final m in _markers) {
      final ctrl = TextEditingController(text: m.note);
      ctrl.addListener(_markDirty);
      _noteControllers[m.id] = ctrl;
    }
    _recomputeMetrics();
  }

  @override
  void dispose() {
    _sessionNotesController.dispose();
    for (final c in _noteControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  MicFollowDiagnosticSession _buildCurrentSession() {
    final finalMarkers = _markers
        .map(
          (m) => m.copyWith(
            note: _noteControllers[m.id]?.text.trim() ?? m.note,
          ),
        )
        .toList(growable: false);

    return MicFollowDiagnosticSession(
      audioPath: widget.recording.audioPath,
      durationMs: widget.recording.durationMs,
      scoreFileName: widget.scoreFileName,
      readerMode: widget.readerMode,
      orientation: widget.orientation,
      limitRecoveryToScreen: widget.limitRecoveryToScreen,
      initialEventIndex: widget.recording.initialEventIndex,
      loopStartIndex: widget.loopStartIndex,
      loopEndIndex: widget.loopEndIndex,
      timeline: widget.timeline,
      trace: widget.recording.diagnosticTrace,
      markers: finalMarkers,
      sessionNotes: _sessionNotesController.text.trim(),
      contextTags: _selectedContextTags.toList(growable: false),
      audioHealth: widget.recording.audioHealth,
      readerSettings: widget.readerSettings,
      pageCount: widget.pageCount,
      staveCount: widget.staveCount,
    );
  }

  void _addManualMarker() {
    _manualCounter++;
    final id = 'manual_${DateTime.now().millisecondsSinceEpoch}_$_manualCounter';
    final midTime = widget.recording.durationMs ~/ 2;
    final evIdx = _eventIndexAtTime(midTime);
    final ev = (evIdx >= 0 && evIdx < widget.timeline.length) ? widget.timeline[evIdx] : null;
    final marker = MicFollowErrorMarker(
      id: id,
      timeMs: midTime,
      eventIndex: evIdx,
      pageIndex: ev?.pageIndex ?? 0,
      segmentIndex: ev?.segmentIndex ?? 0,
      autoDetected: false,
      source: MicFollowMarkerSource.manualNote,
      issueType: MicFollowIssueTypes.offScreen,
    );
    setState(() {
      _markers.add(marker);
      final ctrl = TextEditingController();
      ctrl.addListener(_markDirty);
      _noteControllers[id] = ctrl;
      _dirtySinceSave = true;
      _recomputeMetrics();
      if (_markerFilter == _DiagnosticMarkerFilter.autoJumps) {
        _markerFilter = _DiagnosticMarkerFilter.all;
      }
    });
  }

  int _eventIndexAtTime(int timeMs) {
    final hits = widget.recording.rawHits;
    if (hits.isEmpty) return widget.recording.initialEventIndex;
    var bestIdx = hits.first.$2;
    for (final h in hits) {
      if (h.$1 <= timeMs) {
        bestIdx = h.$2;
      } else {
        break;
      }
    }
    return bestIdx;
  }

  void _removeMarker(MicFollowErrorMarker target) {
    setState(() {
      _markers.removeWhere((m) => m.id == target.id);
      _noteControllers.remove(target.id)?.dispose();
      _dirtySinceSave = true;
      _recomputeMetrics();
    });
  }

  Future<void> _copySummary() async {
    final summary = MicFollowDiagnosticExporter.buildHumanSummary(_buildCurrentSession());
    await Clipboard.setData(ClipboardData(text: summary));
    if (!mounted) return;
    setState(() => _copiedSummary = true);
    Future<void>.delayed(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedSummary = false);
    });
  }

  Future<void> _exportAndShare() async {
    if (_exporting) return;

    // If we already saved an up-to-date archive with no subsequent edits,
    // share the existing file directly instead of creating a duplicate ZIP.
    if (_savedFile != null && !_dirtySinceSave) {
      await MicFollowDiagnosticExporter.shareDiagnosticZip(
        _savedFile!.uri,
        'Mic Follow Report — ${widget.scoreFileName}',
      );
      return;
    }

    setState(() {
      _exporting = true;
      _exportError = null;
    });

    String? tempZipPath;
    try {
      final session = _buildCurrentSession();

      final safeScore = widget.scoreFileName
          .replaceAll(RegExp(r'[^a-zA-Z0-9._-]+'), '_')
          .replaceAll(RegExp(r'_+'), '_')
          .trim();
      final now = DateTime.now();
      final stamp =
          '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_'
          '${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}'
          '${now.second.toString().padLeft(2, '0')}';
      final fileName = 'mic_diag_${safeScore.isEmpty ? 'score' : safeScore}_$stamp.zip';

      final tempDir = await getTemporaryDirectory();
      tempZipPath = p.join(tempDir.path, fileName);
      await MicFollowDiagnosticExporter.buildDiagnosticZip(
        session,
        outputZipPath: tempZipPath,
      );

      final saved = await MicFollowDiagnosticExporter.saveToDownloads(tempZipPath, fileName);
      if (!mounted) return;
      if (saved == null) {
        setState(() {
          _exporting = false;
          _exportError = 'Could not save diagnostic report to Downloads.';
        });
        return;
      }

      setState(() {
        _exporting = false;
        _savedFile = saved;
        _dirtySinceSave = false;
      });
      await MicFollowDiagnosticExporter.shareDiagnosticZip(
        saved.uri,
        'Mic Follow Report — ${widget.scoreFileName}',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _exporting = false;
        _exportError = e.toString();
      });
    } finally {
      if (tempZipPath != null) {
        try {
          final tmp = File(tempZipPath);
          if (await tmp.exists()) {
            await tmp.delete();
          }
        } catch (_) {}
      }
    }
  }

  String _formatWavSizeEstimate(int durationMs) {
    final bytes = 44 + ((durationMs / 1000.0) * MidiNoteDetector.sampleRate * 2).round();
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final metrics = _cachedMetrics;
    final audioHealth = widget.recording.audioHealth;
    final durLabel = MicFollowDiagnosticExporter.formatTimestamp(widget.recording.durationMs);
    final handsFreeLabel =
        MicFollowDiagnosticExporter.formatDurationCompact(metrics.longestHandsFreeMs);
    final manualMarkers = _markers.where((m) => !m.autoDetected).toList();
    final autoMarkers = _markers.where((m) => m.autoDetected).toList();
    final visibleMarkers = switch (_markerFilter) {
      _DiagnosticMarkerFilter.all => _markers,
      _DiagnosticMarkerFilter.manualDrags => manualMarkers,
      _DiagnosticMarkerFilter.autoJumps => autoMarkers,
    };

    final Color scorecardAccent = metrics.manualCursorDragCount == 0
        ? AppColors.accentGreen
        : (metrics.dragsPerMinute <= 0.75 ? AppColors.accentAmber : AppColors.accentRedSoft);

    return PopScope(
      canPop: !_exporting,
      child: SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.90,
        ),
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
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
                    const Icon(Icons.analytics_outlined, color: AppColors.accentCyan, size: 22),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Mic Follow Session Report',
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: _copiedSummary ? 'Summary Copied' : 'Copy Text Summary',
                      icon: Icon(
                        _copiedSummary ? Icons.check_rounded : Icons.copy_rounded,
                        size: 19,
                        color: _copiedSummary ? AppColors.accentGreen : null,
                      ),
                      onPressed: _copySummary,
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close_rounded),
                      onPressed: _exporting ? null : () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 8),

                // Primary Optimization Scorecard
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scorecardAccent.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: scorecardAccent.withValues(alpha: 0.42)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            metrics.manualCursorDragCount == 0
                                ? Icons.verified_rounded
                                : Icons.pan_tool_alt_rounded,
                            color: scorecardAccent,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${metrics.manualCursorDragCount} Manual Cursor '
                              'Drag${metrics.manualCursorDragCount == 1 ? '' : 's'}',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: scorecardAccent,
                              ),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: scorecardAccent.withValues(alpha: 0.20),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              metrics.ratingLabel,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: scorecardAccent,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        metrics.manualCursorDragCount == 0
                            ? 'Completely hands-free for $durLabel — score stayed readable without dragging.'
                            : '${metrics.dragsPerMinute.toStringAsFixed(1)} drags/min • '
                                'Longest hands-free stretch: $handsFreeLabel'
                                '${metrics.offScreenDragCount > 0 ? ' • ${metrics.offScreenDragCount} off-screen' : ''}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          _StatPill(icon: Icons.timer_outlined, label: durLabel),
                          _StatPill(
                            icon: Icons.music_note_rounded,
                            label: '${metrics.detectedEventCount} detected',
                          ),
                          if (metrics.manualScrollCount > 0)
                            _StatPill(
                              icon: Icons.swipe_rounded,
                              label:
                                  '${metrics.manualScrollCount} scroll${metrics.manualScrollCount == 1 ? '' : 's'}',
                              accent: AppColors.accentCyan,
                            ),
                          _StatPill(
                            icon: Icons.bolt_rounded,
                            label:
                                '${metrics.bigJumpCount} jump${metrics.bigJumpCount == 1 ? '' : 's'}',
                            accent: metrics.bigJumpCount > 0 ? AppColors.accentAmber : null,
                          ),
                          _StatPill(
                            icon: Icons.graphic_eq_rounded,
                            label: 'WAV ${_formatWavSizeEstimate(widget.recording.durationMs)}',
                          ),
                          if (audioHealth != null && audioHealth.totalFrames > 0)
                            _StatPill(
                              icon: audioHealth.hasWarning
                                  ? Icons.warning_amber_rounded
                                  : Icons.mic_rounded,
                              label: audioHealth.estimatedTuningCents.abs() >= 3.0
                                  ? '${audioHealth.statusLabel} (${audioHealth.estimatedTuningCents >= 0 ? '+' : ''}${audioHealth.estimatedTuningCents.toStringAsFixed(0)}¢)'
                                  : audioHealth.statusLabel,
                              accent: audioHealth.hasWarning
                                  ? AppColors.accentRedSoft
                                  : AppColors.accentGreenSoft,
                            ),
                        ],
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 12),
                Text(
                  'Quick context tags (optional)',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: MicFollowContextTags.presets.map((tag) {
                    final selected = _selectedContextTags.contains(tag);
                    return FilterChip(
                      label: Text(tag, style: const TextStyle(fontSize: 11)),
                      selected: selected,
                      visualDensity: VisualDensity.compact,
                      onSelected: (val) {
                        setState(() {
                          if (val) {
                            _selectedContextTags.add(tag);
                          } else {
                            _selectedContextTags.remove(tag);
                          }
                          _dirtySinceSave = true;
                        });
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _sessionNotesController,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Session notes (optional)',
                    hintText: 'e.g. Phone on music stand, played faster on page 2',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),

                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Manual Drags & Jumps (${_markers.length})',
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: _addManualMarker,
                      icon: const Icon(Icons.add_rounded, size: 16),
                      label: const Text('Add Note', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),

                if (manualMarkers.isNotEmpty && autoMarkers.isNotEmpty) ...[
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      ChoiceChip(
                        label: Text('All (${_markers.length})', style: const TextStyle(fontSize: 11)),
                        selected: _markerFilter == _DiagnosticMarkerFilter.all,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) =>
                            setState(() => _markerFilter = _DiagnosticMarkerFilter.all),
                      ),
                      ChoiceChip(
                        label: Text(
                          'Manual Drags (${manualMarkers.length})',
                          style: const TextStyle(fontSize: 11),
                        ),
                        selected: _markerFilter == _DiagnosticMarkerFilter.manualDrags,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) =>
                            setState(() => _markerFilter = _DiagnosticMarkerFilter.manualDrags),
                      ),
                      ChoiceChip(
                        label: Text(
                          'Auto Jumps (${autoMarkers.length})',
                          style: const TextStyle(fontSize: 11),
                        ),
                        selected: _markerFilter == _DiagnosticMarkerFilter.autoJumps,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) =>
                            setState(() => _markerFilter = _DiagnosticMarkerFilter.autoJumps),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ],

                if (visibleMarkers.isEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'No manual cursor drags or big jumps were recorded. Tap "Add Note" if you noticed anything worth reviewing.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  ...visibleMarkers.map((m) {
                    final idx = _markers.indexWhere((e) => e.id == m.id);
                    final ts = MicFollowDiagnosticExporter.formatTimestamp(m.timeMs);
                    final jumpLabel = (m.fromEventIndex != null && m.delta != null)
                        ? 'Beat ${m.fromEventIndex} → ${m.eventIndex} (${m.delta! >= 0 ? '+' : ''}${m.delta})'
                        : 'Beat ${m.eventIndex}';
                    final locLabel = (m.fromPageIndex != null && m.fromSegmentIndex != null)
                        ? 'P${m.fromPageIndex! + 1} S${m.fromSegmentIndex! + 1} → P${m.pageIndex + 1} S${m.segmentIndex + 1}'
                        : 'P${m.pageIndex + 1} S${m.segmentIndex + 1}';

                    final badgeColor = m.isManualDrag
                        ? AppColors.accentCyan
                        : (m.autoDetected ? AppColors.accentAmber : AppColors.accentGreenSoft);
                    final badgeText = m.isManualDrag
                        ? 'DRAG • $ts'
                        : (m.autoDetected ? 'AUTO • $ts' : 'NOTE • $ts');

                    return Card(
                      key: ValueKey(m.id),
                      margin: const EdgeInsets.only(bottom: 10),
                      color: theme.colorScheme.surfaceContainerHigh,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                        side: m.isManualDrag
                            ? BorderSide(color: AppColors.accentCyan.withValues(alpha: 0.45))
                            : BorderSide.none,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: badgeColor.withValues(alpha: 0.2),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    badgeText,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w700,
                                      color: badgeColor,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    '$jumpLabel • $locLabel',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelMedium?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: 'Remove marker',
                                  icon: const Icon(Icons.delete_outline_rounded, size: 18),
                                  onPressed: () => _removeMarker(m),
                                ),
                              ],
                            ),
                            if (m.wasTargetOffScreen == true || m.rescuedBigJump) ...[
                              const SizedBox(height: 4),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  if (m.wasTargetOffScreen == true)
                                    const _MiniFlagBadge(
                                      label: 'Target was off-screen',
                                      color: AppColors.accentRedSoft,
                                    ),
                                  if (m.rescuedBigJump)
                                    const _MiniFlagBadge(
                                      label: 'Followed big jump',
                                      color: AppColors.accentAmber,
                                    ),
                                ],
                              ),
                            ],
                            if (m.source == MicFollowMarkerSource.manualNote &&
                                widget.recording.durationMs > 0) ...[
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  Text(
                                    'Time:',
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                  Expanded(
                                    child: Slider(
                                      value: m.timeMs
                                          .toDouble()
                                          .clamp(0.0, widget.recording.durationMs.toDouble()),
                                      min: 0.0,
                                      max: widget.recording.durationMs.toDouble(),
                                      onChanged: (val) {
                                        if (idx < 0) return;
                                        final tMs = val.round();
                                        final evIdx = _eventIndexAtTime(tMs);
                                        final ev = (evIdx >= 0 && evIdx < widget.timeline.length)
                                            ? widget.timeline[evIdx]
                                            : null;
                                        setState(() {
                                          _markers[idx] = m.copyWith(
                                            timeMs: tMs,
                                            eventIndex: evIdx,
                                            pageIndex: ev?.pageIndex ?? m.pageIndex,
                                            segmentIndex: ev?.segmentIndex ?? m.segmentIndex,
                                          );
                                          _dirtySinceSave = true;
                                          _recomputeMetrics();
                                        });
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            ],
                            if (m.recentHeardNotes.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 4, bottom: 6),
                                child: Text(
                                  'Heard before drag: ${m.recentHeardNotes.join(' → ')}',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              )
                            else if (m.heardLabel.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 2, bottom: 6),
                                child: Text(
                                  'Heard: ${m.heardLabel}',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: MicFollowIssueTypes.all.map((item) {
                                final selected = m.issueType == item.$1;
                                return ChoiceChip(
                                  label: Text(item.$2, style: const TextStyle(fontSize: 11)),
                                  selected: selected,
                                  visualDensity: VisualDensity.compact,
                                  onSelected: (_) {
                                    if (idx < 0) return;
                                    setState(() {
                                      _markers[idx] = m.copyWith(issueType: item.$1);
                                      _dirtySinceSave = true;
                                    });
                                  },
                                );
                              }).toList(),
                            ),
                            const SizedBox(height: 8),
                            TextField(
                              controller: _noteControllers[m.id],
                              decoration: const InputDecoration(
                                hintText: 'Optional note (e.g. missed repeat, sustain wash)',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),

                const SizedBox(height: 6),
                Text(
                  'Exports a single .zip with raw mic audio (audio.wav), full trace & manual drag anchors (session.json), and scorecard (summary.txt).',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),

                if (_exportError != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _exportError!,
                    style: const TextStyle(color: AppColors.accentRedSoft, fontSize: 12),
                  ),
                ],
                if (_savedFile != null) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: AppColors.accentGreen.withValues(alpha: 0.13),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: AppColors.accentGreen.withValues(alpha: 0.40)),
                    ),
                    child: Text(
                      'Saved to ${_savedFile!.displayPath}',
                      style: const TextStyle(
                        color: AppColors.accentGreenSoft,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _exporting ? null : _exportAndShare,
                        icon: _exporting
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : Icon(_savedFile == null
                                ? Icons.upload_file_rounded
                                : Icons.share_rounded),
                        label: Text(
                          _exporting
                              ? 'Building .zip...'
                              : (_savedFile == null || _dirtySinceSave
                                  ? 'Save & Share Report (.zip)'
                                  : 'Share to Drive Again'),
                        ),
                      ),
                    ),
                  ],
                ),
                if (widget.canExportVideo && widget.onExportVideo != null) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _exporting
                          ? null
                          : () {
                              Navigator.of(context).pop();
                              widget.onExportVideo!.call();
                            },
                      icon: const Icon(Icons.videocam_outlined, size: 18),
                      label: const Text('Save as Scrolling Score Video Instead'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }
}

class _MiniFlagBadge extends StatelessWidget {
  final String label;
  final Color color;

  const _MiniFlagBadge({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _StatPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? accent;

  const _StatPill({required this.icon, required this.label, this.accent});

  @override
  Widget build(BuildContext context) {
    final color = accent ?? Theme.of(context).colorScheme.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: color),
          ),
        ],
      ),
    );
  }
}
