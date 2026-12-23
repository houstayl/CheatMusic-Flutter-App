import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../rendering/stave_strip_framing.dart';
import '../services/mic_follow_diagnostics.dart';
import '../services/music_follow_service.dart';

/// Post-recording review & diagnostic export sheet for Mic Follow sessions.
///
/// Surfaces user-flagged markers alongside auto-detected big cursor jumps, lets the musician
/// tag and describe what actually happened at each error, and exports a single `.zip`
/// (`audio.wav` + `session.json` + `summary.txt`) directly to `Downloads/CheatMusic Diagnostics/`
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

  bool _exporting = false;
  SavedDiagnosticFile? _savedFile;
  String? _exportError;
  int _manualCounter = 0;

  @override
  void initState() {
    super.initState();
    _markers = MicFollowDiagnosticExporter.mergeWithAutoDetectedJumps(
      userMarkers: widget.recording.flaggedMarkers,
      trace: widget.recording.diagnosticTrace,
      timeline: widget.timeline,
    );
    for (final m in _markers) {
      _noteControllers[m.id] = TextEditingController(text: m.note);
    }
  }

  @override
  void dispose() {
    _sessionNotesController.dispose();
    for (final c in _noteControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _addManualMarker() {
    _manualCounter++;
    final id = 'manual_${DateTime.now().millisecondsSinceEpoch}_$_manualCounter';
    final midTime = widget.recording.durationMs ~/ 2;
    final evIdx = widget.recording.initialEventIndex;
    final ev = (evIdx >= 0 && evIdx < widget.timeline.length) ? widget.timeline[evIdx] : null;
    final marker = MicFollowErrorMarker(
      id: id,
      timeMs: midTime,
      eventIndex: evIdx,
      pageIndex: ev?.pageIndex ?? 0,
      segmentIndex: ev?.segmentIndex ?? 0,
      autoDetected: false,
      issueType: MicFollowIssueTypes.jumpedAhead,
    );
    setState(() {
      _markers.add(marker);
      _noteControllers[id] = TextEditingController();
    });
  }

  void _removeMarker(int index) {
    final removed = _markers[index];
    setState(() {
      _markers.removeAt(index);
      _noteControllers.remove(removed.id)?.dispose();
    });
  }

  Future<void> _exportAndShare() async {
    if (_exporting) return;
    setState(() {
      _exporting = true;
      _exportError = null;
    });

    try {
      final finalMarkers = _markers
          .map(
            (m) => m.copyWith(
              note: _noteControllers[m.id]?.text.trim() ?? m.note,
            ),
          )
          .toList(growable: false);

      final session = MicFollowDiagnosticSession(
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
      );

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
      final tempZipPath = p.join(tempDir.path, fileName);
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
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final trace = widget.recording.diagnosticTrace;
    final detectedCount = trace.where((e) => e.type == 'detected').length;
    final bigJumpCount = trace.where((e) => e.isBigJump).length;
    final userFlagCount = _markers.where((m) => !m.autoDetected).length;
    final durLabel = MicFollowDiagnosticExporter.formatTimestamp(widget.recording.durationMs);

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.88,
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
                    const Icon(Icons.bug_report_rounded, color: Color(0xFFFFCA28), size: 22),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Mic Follow Session Report',
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    _StatPill(icon: Icons.timer_outlined, label: durLabel),
                    _StatPill(icon: Icons.music_note_rounded, label: '$detectedCount detected'),
                    _StatPill(
                      icon: Icons.bolt_rounded,
                      label: '$bigJumpCount big jump${bigJumpCount == 1 ? '' : 's'}',
                      accent: bigJumpCount > 0 ? const Color(0xFFFFB74D) : null,
                    ),
                    _StatPill(
                      icon: Icons.flag_rounded,
                      label: '$userFlagCount flagged',
                      accent: userFlagCount > 0 ? const Color(0xFF00E5FF) : null,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  'Exports a single .zip with your raw mic audio (audio.wav), note-by-note tracking trace (session.json), and error notes (summary.txt) so you can upload it straight to Google Drive.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _sessionNotesController,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Session context (optional)',
                    hintText: 'e.g. Upright piano, phone on music stand, sustain pedal used',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Errors & Auto-Detected Big Jumps (${_markers.length})',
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
                if (_markers.isEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'No big jumps or flagged errors were detected. Tap "Add Note" if you noticed any tracking issue.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  ...List.generate(_markers.length, (i) {
                    final m = _markers[i];
                    final ts = MicFollowDiagnosticExporter.formatTimestamp(m.timeMs);
                    final jumpLabel = (m.fromEventIndex != null && m.delta != null)
                        ? 'Beat ${m.fromEventIndex} → ${m.eventIndex} (${m.delta! >= 0 ? '+' : ''}${m.delta})'
                        : 'Beat ${m.eventIndex}';
                    final locLabel = (m.fromPageIndex != null && m.fromSegmentIndex != null)
                        ? 'P${m.fromPageIndex! + 1} S${m.fromSegmentIndex! + 1} → P${m.pageIndex + 1} S${m.segmentIndex + 1}'
                        : 'P${m.pageIndex + 1} S${m.segmentIndex + 1}';

                    return Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      color: theme.colorScheme.surfaceContainerHigh,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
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
                                    color: (m.autoDetected
                                            ? const Color(0xFFFFB74D)
                                            : const Color(0xFF00E5FF))
                                        .withValues(alpha: 0.2),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    m.autoDetected ? 'AUTO • $ts' : 'FLAG • $ts',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w700,
                                      color: m.autoDetected
                                          ? const Color(0xFFFFCA28)
                                          : const Color(0xFF00E5FF),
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
                                  onPressed: () => _removeMarker(i),
                                ),
                              ],
                            ),
                            if (m.heardLabel.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 6),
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
                                    setState(() {
                                      _markers[i] = m.copyWith(issueType: item.$1);
                                    });
                                  },
                                );
                              }).toList(),
                            ),
                            const SizedBox(height: 8),
                            TextField(
                              controller: _noteControllers[m.id],
                              decoration: const InputDecoration(
                                hintText: 'Where were you actually playing? (e.g. bar 4, page 1)',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                if (_exportError != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _exportError!,
                    style: const TextStyle(color: Color(0xFFFF6B6B), fontSize: 12),
                  ),
                ],
                if (_savedFile != null) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0x2200E676),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0x6600E676)),
                    ),
                    child: Text(
                      'Saved to ${_savedFile!.displayPath}',
                      style: const TextStyle(
                        color: Color(0xFF69F0AE),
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
                            : Icon(_savedFile == null ? Icons.upload_file_rounded : Icons.share_rounded),
                        label: Text(
                          _exporting
                              ? 'Building .zip...'
                              : (_savedFile == null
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
