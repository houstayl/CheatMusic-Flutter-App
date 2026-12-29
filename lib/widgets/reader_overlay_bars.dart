import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../services/audio_sync_service.dart';
import '../theme/app_colors.dart';

/// Compact pill toggle used in docked reader overlay bars (Boxes, Cursor, Notes, etc.).
class ReaderMiniOverlayToggle extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final Color activeColor;
  final VoidCallback onTap;
  final bool translucent;

  const ReaderMiniOverlayToggle({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.activeColor,
    required this.onTap,
    this.translucent = false,
  });

  @override
  Widget build(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final fgIdle = translucent ? Colors.white : chrome.foreground;
    final iconIdle = translucent ? Colors.white70 : chrome.foregroundMuted;
    final bgColor = translucent
        ? (active
            ? Color.alphaBlend(
                activeColor.withValues(alpha: 0.24),
                AppColors.overlayPillStrong,
              )
            : AppColors.overlayPill)
        : (active
            ? activeColor.withValues(alpha: 0.18)
            : chrome.subtleSurface);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: active
                  ? activeColor
                  : (translucent
                      ? Colors.white.withValues(alpha: 0.30)
                      : chrome.border),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: active ? activeColor : iconIdle),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  color: active ? activeColor : fgIdle,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Format milliseconds as `M:SS` for audio sync and recording timers.
String formatReaderAudioTime(int ms) {
  final totalSec = (ms / 1000).floor().clamp(0, 359999);
  final m = totalSec ~/ 60;
  final s = totalSec % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

/// Compact transparent overlay bar displayed while recording live sight-reading audio + Mic Follow diagnostics.
/// Automatically tracks manual cursor drags instead of requiring a manual flag button.
class SightReadRecordBar extends StatelessWidget {
  final int recordingDurationMs;
  final int manualDragCount;
  final bool showBoxes;
  final bool showCursor;
  final bool showCursorNotes;
  final bool safeAreaBottom;
  final VoidCallback onStopAndSave;
  final VoidCallback? onHide;
  final ValueChanged<bool> onToggleBoxes;
  final ValueChanged<bool> onToggleCursor;
  final ValueChanged<bool>? onToggleCursorNotes;

  const SightReadRecordBar({
    super.key,
    required this.recordingDurationMs,
    this.manualDragCount = 0,
    required this.showBoxes,
    required this.showCursor,
    this.showCursorNotes = false,
    this.safeAreaBottom = false,
    required this.onStopAndSave,
    this.onHide,
    required this.onToggleBoxes,
    required this.onToggleCursor,
    this.onToggleCursorNotes,
  });

  @override
  Widget build(BuildContext context) {
    final recTime = formatReaderAudioTime(recordingDurationMs);
    return Container(
      decoration: const BoxDecoration(color: Colors.transparent),
      child: SafeArea(
        top: false,
        bottom: safeAreaBottom,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: AppColors.overlayPillStrong,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: AppColors.accentRed.withValues(alpha: 0.65),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.fiber_manual_record_rounded,
                              color: AppColors.accentRed,
                              size: 15,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                'Recording Mic Follow • $recTime',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Tooltip(
                    message: 'Manual cursor drags are logged automatically as tracking errors',
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                      decoration: BoxDecoration(
                        color: manualDragCount > 0
                            ? AppColors.accentFlagFill
                            : AppColors.overlayPillStrong,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                          color: manualDragCount > 0
                              ? AppColors.accentYellow.withValues(alpha: 0.60)
                              : Colors.white.withValues(alpha: 0.25),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.pan_tool_alt_rounded,
                            size: 14,
                            color: manualDragCount > 0
                                ? AppColors.accentYellow
                                : Colors.white70,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '$manualDragCount ${manualDragCount == 1 ? 'drag' : 'drags'}',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: manualDragCount > 0
                                  ? AppColors.accentYellow
                                  : Colors.white70,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.accentRecordStop,
                      foregroundColor: Colors.white,
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    ),
                    onPressed: onStopAndSave,
                    icon: const Icon(Icons.stop_rounded, size: 16),
                    label: const Text('Stop', style: TextStyle(fontSize: 11.5)),
                  ),
                ],
              ),
              const SizedBox(height: 5),
              SizedBox(
                width: double.infinity,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      if (onHide != null) ...[
                        Tooltip(
                          message: 'Hide Bottom Bar',
                          child: ReaderMiniOverlayToggle(
                            icon: Icons.keyboard_arrow_down_rounded,
                            label: 'Hide',
                            active: false,
                            activeColor: Colors.white,
                            translucent: true,
                            onTap: onHide!,
                          ),
                        ),
                        const SizedBox(width: 6),
                      ],
                      ReaderMiniOverlayToggle(
                        icon: showBoxes
                            ? Icons.check_box_rounded
                            : Icons.check_box_outline_blank_rounded,
                        label: 'Boxes',
                        active: showBoxes,
                        activeColor: AppColors.accentGreen,
                        translucent: true,
                        onTap: () => onToggleBoxes(!showBoxes),
                      ),
                      const SizedBox(width: 6),
                      ReaderMiniOverlayToggle(
                        icon: Icons.align_horizontal_center_rounded,
                        label: 'Cursor',
                        active: showCursor,
                        activeColor: AppColors.accentCyan,
                        translucent: true,
                        onTap: () => onToggleCursor(!showCursor),
                      ),
                      if (onToggleCursorNotes != null) ...[
                        const SizedBox(width: 6),
                        ReaderMiniOverlayToggle(
                          icon: Icons.music_note_rounded,
                          label: 'Notes',
                          active: showCursorNotes,
                          activeColor: AppColors.accentCyan,
                          translucent: true,
                          onTap: () => onToggleCursorNotes!(!showCursorNotes),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Docked audio playback, seek, speed, boxes/cursor toggle, and video export bar.
/// Becomes transparent while audio is playing so it does not cover up the score.
class AudioSyncOverlayBar extends StatefulWidget {
  final AudioSyncService service;
  final bool showBoxes;
  final bool showCursor;
  final bool showStrips;
  final bool safeAreaBottom;
  final ValueChanged<bool> onToggleBoxes;
  final ValueChanged<bool> onToggleCursor;
  final ValueChanged<bool>? onToggleStrips;
  final VoidCallback onTogglePlayPause;
  final ValueChanged<int> onSeek;
  final ValueChanged<double> onSelectSpeed;
  final VoidCallback onExportVideo;
  final VoidCallback onPickAudio;
  final VoidCallback onClose;
  final VoidCallback? onHide;

  const AudioSyncOverlayBar({
    super.key,
    required this.service,
    required this.showBoxes,
    required this.showCursor,
    this.showStrips = false,
    this.safeAreaBottom = false,
    required this.onToggleBoxes,
    required this.onToggleCursor,
    this.onToggleStrips,
    required this.onTogglePlayPause,
    required this.onSeek,
    required this.onSelectSpeed,
    required this.onExportVideo,
    required this.onPickAudio,
    required this.onClose,
    this.onHide,
  });

  @override
  State<AudioSyncOverlayBar> createState() => _AudioSyncOverlayBarState();
}

class _AudioSyncOverlayBarState extends State<AudioSyncOverlayBar> {
  double? _scrubMs;

  @override
  Widget build(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final service = widget.service;
    final analyzing = service.isAnalyzing;
    final isErr = service.state == AudioSyncState.error;
    final isTransparent = service.isPlaying;
    final dur = math.max(1, service.durationMs);
    final pos = (_scrubMs?.round() ?? service.positionMs).clamp(0, dur);
    final isCustomSpeed = (service.playbackSpeed - 1.0).abs() > 0.001;
    final barAccent = isTransparent ? AppColors.accentCyan : chrome.accent;
    final barSuccess = isTransparent ? AppColors.accentGreen : chrome.successAccent;
    final barErr = isTransparent ? AppColors.accentRedSoft : chrome.dangerAccent;
    final barFg = isTransparent ? Colors.white : chrome.foreground;
    final barFgMuted = isTransparent ? Colors.white70 : chrome.foregroundMuted;

    final playControl = analyzing
        ? Padding(
            padding: const EdgeInsets.all(8),
            child: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2, color: barAccent),
            ),
          )
        : IconButton(
            tooltip: service.isPlaying ? 'Pause Audio' : 'Play Synced Audio',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              service.isPlaying
                  ? Icons.pause_circle_filled_rounded
                  : Icons.play_circle_filled_rounded,
              color: isErr ? barErr : barAccent,
              size: 28,
            ),
            onPressed: isErr ? null : widget.onTogglePlayPause,
          );

    final trackMeta = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          service.audioName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: barFg,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
        Text(
          analyzing || isErr
              ? service.statusMessage
              : '${formatReaderAudioTime(pos)} / ${formatReaderAudioTime(service.durationMs)}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: isErr ? barErr : barFgMuted,
            fontSize: 11,
          ),
        ),
      ],
    );

    final actionButtons = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.onHide != null)
          IconButton(
            tooltip: 'Hide Bottom Bar',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 20,
              color: barFgMuted,
            ),
            onPressed: widget.onHide,
          ),
        IconButton(
          tooltip: 'Select Different Audio File',
          visualDensity: VisualDensity.compact,
          icon: Icon(Icons.folder_open_rounded, size: 18, color: barFgMuted),
          onPressed: analyzing ? null : widget.onPickAudio,
        ),
        IconButton(
          tooltip: 'Close Audio Sync',
          visualDensity: VisualDensity.compact,
          icon: Icon(Icons.close_rounded, size: 18, color: barFgMuted),
          onPressed: widget.onClose,
        ),
      ],
    );

    return Container(
      decoration: isTransparent
          ? const BoxDecoration(color: Colors.transparent)
          : BoxDecoration(
              color: chrome.overlayBarBackground,
              border: Border(
                top: BorderSide(color: barAccent.withValues(alpha: 0.35)),
              ),
            ),
      child: SafeArea(
        top: false,
        bottom: widget.safeAreaBottom,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 5, 8, 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: isTransparent
                        ? Align(
                            alignment: Alignment.centerLeft,
                            child: Container(
                              padding: const EdgeInsets.only(right: 10),
                              decoration: BoxDecoration(
                                color: AppColors.overlayPillStrong,
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                  color: AppColors.accentCyan.withValues(alpha: 0.35),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  playControl,
                                  const SizedBox(width: 2),
                                  Flexible(child: trackMeta),
                                ],
                              ),
                            ),
                          )
                        : Row(
                            children: [
                              playControl,
                              const SizedBox(width: 4),
                              Expanded(child: trackMeta),
                            ],
                          ),
                  ),
                  if (isTransparent) ...[
                    const SizedBox(width: 6),
                    Container(
                      decoration: BoxDecoration(
                        color: AppColors.overlayPill,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.22)),
                      ),
                      child: actionButtons,
                    ),
                  ] else
                    actionButtons,
                ],
              ),
              if (!analyzing && !isErr && service.durationMs > 0)
                SizedBox(
                  height: 24,
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2.5,
                      activeTrackColor: isTransparent ? AppColors.accentCyan : null,
                      inactiveTrackColor: isTransparent ? AppColors.overlayTrackInactive : null,
                      thumbColor: isTransparent ? AppColors.accentCyan : null,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                    ),
                    child: Slider(
                      value: pos.toDouble(),
                      min: 0,
                      max: dur.toDouble(),
                      onChanged: (v) => setState(() => _scrubMs = v),
                      onChangeEnd: (v) {
                        setState(() => _scrubMs = null);
                        widget.onSeek(v.round());
                      },
                    ),
                  ),
                ),
              if (!analyzing && !isErr) ...[
                const SizedBox(height: 4),
                SizedBox(
                  width: double.infinity,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        PopupMenuButton<double>(
                          tooltip: 'Playback Speed',
                          initialValue: service.playbackSpeed,
                          onSelected: widget.onSelectSpeed,
                          itemBuilder: (ctx) => AudioSyncService.supportedPlaybackSpeeds
                              .map(
                                (s) => PopupMenuItem<double>(
                                  value: s,
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        AudioSyncService.formatSpeedLabel(s),
                                        style: TextStyle(
                                          fontWeight: (s - service.playbackSpeed).abs() < 1e-6
                                              ? FontWeight.w700
                                              : FontWeight.w400,
                                        ),
                                      ),
                                      if ((s - service.playbackSpeed).abs() < 1e-6)
                                        const Icon(Icons.check_rounded, size: 16),
                                    ],
                                  ),
                                ),
                              )
                              .toList(),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: isTransparent
                                  ? (isCustomSpeed
                                      ? Color.alphaBlend(
                                          AppColors.accentCyan.withValues(alpha: 0.20),
                                          AppColors.overlayPillStrong,
                                        )
                                      : AppColors.overlayPill)
                                  : (isCustomSpeed
                                      ? barAccent.withValues(alpha: 0.18)
                                      : chrome.subtleSurface),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: isCustomSpeed
                                    ? barAccent
                                    : (isTransparent
                                        ? Colors.white.withValues(alpha: 0.30)
                                        : chrome.border),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.speed_rounded,
                                  size: 14,
                                  color: isCustomSpeed ? barAccent : barFgMuted,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  AudioSyncService.formatSpeedLabel(service.playbackSpeed),
                                  style: TextStyle(
                                    color: isCustomSpeed ? barAccent : barFg,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        ReaderMiniOverlayToggle(
                          icon: widget.showBoxes
                              ? Icons.check_box_rounded
                              : Icons.check_box_outline_blank_rounded,
                          label: 'Boxes',
                          active: widget.showBoxes,
                          activeColor: barSuccess,
                          translucent: isTransparent,
                          onTap: () => widget.onToggleBoxes(!widget.showBoxes),
                        ),
                        const SizedBox(width: 6),
                        ReaderMiniOverlayToggle(
                          icon: Icons.align_horizontal_center_rounded,
                          label: 'Cursor',
                          active: widget.showCursor,
                          activeColor: barAccent,
                          translucent: isTransparent,
                          onTap: () => widget.onToggleCursor(!widget.showCursor),
                        ),
                        if (widget.onToggleStrips != null) ...[
                          const SizedBox(width: 6),
                          ReaderMiniOverlayToggle(
                            icon: Icons.waterfall_chart_rounded,
                            label: 'Strips',
                            active: widget.showStrips,
                            activeColor: barAccent,
                            translucent: isTransparent,
                            onTap: () => widget.onToggleStrips!(!widget.showStrips),
                          ),
                        ],
                        const SizedBox(width: 6),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            backgroundColor: isTransparent ? AppColors.overlayPillStrong : null,
                            foregroundColor: isTransparent ? Colors.white : null,
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          ),
                          onPressed: widget.onExportVideo,
                          icon: const Icon(Icons.videocam_rounded, size: 15),
                          label: const Text(
                            'Export Video with Audio',
                            style: TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Top prompt banner shown when picking custom Practice Section loop start/end points.
class SectionPickerBanner extends StatelessWidget {
  final bool isPickingStart;
  final VoidCallback onUseHere;
  final VoidCallback onCancel;

  const SectionPickerBanner({
    super.key,
    required this.isPickingStart,
    required this.onUseHere,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final accent = isPickingStart ? chrome.successAccent : chrome.warningAccent;
    return Material(
      color: chrome.barBackground,
      borderRadius: BorderRadius.circular(14),
      elevation: 6,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: accent.withValues(alpha: 0.7)),
        ),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.center,
          children: [
            Icon(
              isPickingStart ? Icons.first_page_rounded : Icons.last_page_rounded,
              size: 18,
              color: accent,
            ),
            Text(
              isPickingStart
                  ? 'Step 1/2: Tap score for Loop START'
                  : 'Step 2/2: Tap score for Loop END',
              style: TextStyle(
                color: chrome.foreground,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: accent,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              onPressed: onUseHere,
              child: const Text('Use Here', style: TextStyle(fontSize: 12)),
            ),
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: chrome.foregroundMuted,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              ),
              onPressed: onCancel,
              child: const Text('Cancel', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      ),
    );
  }
}
