import 'package:material_ui/material_ui.dart';

import '../models/practice_section.dart';
import '../services/audio_sync_service.dart';
import '../theme/app_colors.dart';

/// Modal bottom sheet to convert a `.cmusic` score + synced audio file into a
/// smooth 30 FPS scrolling-score `.mp4` video saved to `Movies/CheatMusic/`.
class VideoExportSheet extends StatefulWidget {
  final String scoreName;
  final String title;
  final AudioSyncService audioService;
  final PracticeSection? activeSection;
  final bool initialShowPlayhead;
  final bool initialShowBoxes;
  final Future<VideoExportResult> Function({
    required int width,
    required int height,
    required bool showPlayhead,
    required bool showPlayedNoteBoxes,
    required bool exportSectionOnly,
    required void Function(VideoExportProgress) onProgress,
    required bool Function() isCancelled,
  }) onStartExport;

  const VideoExportSheet({
    super.key,
    required this.scoreName,
    this.title = 'Convert to Scrolling Score Video',
    required this.audioService,
    required this.activeSection,
    this.initialShowPlayhead = true,
    this.initialShowBoxes = false,
    required this.onStartExport,
  });

  @override
  State<VideoExportSheet> createState() => _VideoExportSheetState();
}

class _VideoExportSheetState extends State<VideoExportSheet> {
  bool _is1080p = false;
  bool _showPlayhead = true;
  bool _showBoxes = false;
  bool _sectionOnly = false;

  bool _exporting = false;
  bool _cancelling = false;
  double _progress = 0.0;
  String _stage = '';
  String? _error;
  VideoExportResult? _result;

  @override
  void initState() {
    super.initState();
    _showPlayhead = widget.initialShowPlayhead;
    _showBoxes = widget.initialShowBoxes;
    _sectionOnly = widget.activeSection != null;
  }

  String _formatDuration(int ms) {
    final totalSec = (ms / 1000).round();
    final min = totalSec ~/ 60;
    final sec = totalSec % 60;
    return '$min:${sec.toString().padLeft(2, '0')}';
  }

  Future<void> _runExport() async {
    setState(() {
      _exporting = true;
      _cancelling = false;
      _progress = 0.01;
      _stage = 'Preparing score pages...';
      _error = null;
      _result = null;
    });

    try {
      final res = await widget.onStartExport(
        width: _is1080p ? 1920 : 1280,
        height: _is1080p ? 1080 : 720,
        showPlayhead: _showPlayhead,
        showPlayedNoteBoxes: _showBoxes,
        exportSectionOnly: _sectionOnly && widget.activeSection != null,
        isCancelled: () => _cancelling || !mounted,
        onProgress: (p) {
          if (!mounted) return;
          setState(() {
            _progress = p.progress;
            _stage = p.stage;
          });
        },
      );
      if (mounted) {
        setState(() {
          _exporting = false;
          _cancelling = false;
          _progress = 1.0;
          _stage = 'Video saved!';
          _result = res;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _exporting = false;
          _cancelling = false;
          _error = e.toString().replaceFirst('PlatformException(', '').replaceAll(')', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_exporting,
      child: SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.85,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.35),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Row(
                  children: [
                    Icon(Icons.movie_creation_outlined, color: theme.colorScheme.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        widget.title,
                        style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (!_exporting)
                      IconButton(
                        tooltip: 'Close',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '${widget.scoreName} • ${widget.audioService.audioName} '
                  '(${_formatDuration(widget.audioService.durationMs)})',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                if (_result != null) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: AppColors.accentGreen.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: AppColors.accentGreen.withValues(alpha: 0.53)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.check_circle_rounded, color: AppColors.accentGreen),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Scrolling Score Video Created!',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Saved to ${_result!.displayPath}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: () => widget.audioService.openVideo(_result!.uri),
                        icon: const Icon(Icons.play_arrow_rounded),
                        label: const Text('Open Video'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => widget.audioService.shareVideo(
                          _result!.uri,
                          '${widget.scoreName} (Scrolling Score)',
                        ),
                        icon: const Icon(Icons.share_rounded),
                        label: const Text('Share'),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Done'),
                      ),
                    ],
                  ),
                ] else if (_exporting) ...[
                  const SizedBox(height: 8),
                  LinearProgressIndicator(value: _progress > 0 ? _progress : null),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _stage,
                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                        ),
                      ),
                      Text(
                        '${(_progress * 100).round()}%',
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: theme.colorScheme.primary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Align(
                    alignment: Alignment.centerRight,
                    child: OutlinedButton.icon(
                      onPressed: _cancelling
                          ? null
                          : () async {
                              setState(() {
                                _cancelling = true;
                                _stage = 'Cancelling export...';
                              });
                              await widget.audioService.cancelVideoExport();
                            },
                      icon: const Icon(Icons.cancel_outlined, size: 18),
                      label: Text(_cancelling ? 'Cancelling...' : 'Cancel Export'),
                    ),
                  ),
                ] else ...[
                  Text(
                    'Video Resolution',
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('720p HD (Fast)'),
                        selected: !_is1080p,
                        onSelected: (_) => setState(() => _is1080p = false),
                      ),
                      ChoiceChip(
                        label: const Text('1080p Full HD'),
                        selected: _is1080p,
                        onSelected: (_) => setState(() => _is1080p = true),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (widget.activeSection != null)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text('Export Active Section Only (${widget.activeSection!.name})'),
                      subtitle: const Text('Turn off to export the full audio & score'),
                      value: _sectionOnly,
                      onChanged: (v) => setState(() => _sectionOnly = v),
                    ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Show Playhead Line'),
                    subtitle: const Text('Include subtle vertical position indicator'),
                    value: _showPlayhead,
                    onChanged: (v) => setState(() => _showPlayhead = v),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Show Played Note Outlines'),
                    subtitle: const Text('Draw unfilled outline boxes as notes are played'),
                    value: _showBoxes,
                    onChanged: (v) => setState(() => _showBoxes = v),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _error!,
                      style: const TextStyle(color: AppColors.accentRedSoft, fontSize: 12.5),
                    ),
                  ],
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _runExport,
                      icon: const Icon(Icons.videocam_rounded),
                      label: const Text('Export MP4 Video'),
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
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
