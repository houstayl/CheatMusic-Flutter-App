import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../services/audio_sync_service.dart';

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
    final bgColor = translucent
        ? (active
            ? Color.alphaBlend(
                activeColor.withValues(alpha: 0.24),
                const Color(0x8C141A22),
              )
            : const Color(0x80141A22))
        : (active
            ? activeColor.withValues(alpha: 0.20)
            : Colors.white.withValues(alpha: 0.08));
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
                  : Colors.white.withValues(alpha: translucent ? 0.30 : 0.22),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: active ? activeColor : Colors.white70),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  color: active ? activeColor : Colors.white,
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
class SightReadRecordBar extends StatelessWidget {
  final int recordingDurationMs;
  final int flaggedErrorCount;
  final bool showBoxes;
  final bool showCursor;
  final bool showCursorNotes;
  final bool safeAreaBottom;
  final VoidCallback onStopAndSave;
  final VoidCallback? onFlagError;
  final VoidCallback? onHide;
  final ValueChanged<bool> onToggleBoxes;
  final ValueChanged<bool> onToggleCursor;
  final ValueChanged<bool>? onToggleCursorNotes;

  const SightReadRecordBar({
    super.key,
    required this.recordingDurationMs,
    this.flaggedErrorCount = 0,
    required this.showBoxes,
    required this.showCursor,
    this.showCursorNotes = false,
    this.safeAreaBottom = false,
    required this.onStopAndSave,
    this.onFlagError,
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
                          color: const Color(0x8A141A22),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: const Color(0xFFFF5252).withValues(alpha: 0.65),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.fiber_manual_record_rounded,
                              color: Color(0xFFFF5252),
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
                  if (onFlagError != null) ...[
                    const SizedBox(width: 6),
                    FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0x99261E10),
                        foregroundColor: const Color(0xFFFFCA28),
                        side: BorderSide(
                          color: const Color(0xFFFFCA28).withValues(alpha: 0.55),
                        ),
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      ),
                      onPressed: onFlagError,
                      icon: const Icon(Icons.flag_rounded, size: 15),
                      label: Text(
                        flaggedErrorCount > 0 ? 'Flag Jump ($flaggedErrorCount)' : 'Flag Jump',
                        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                  const SizedBox(width: 6),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xCCE53935),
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
                        activeColor: const Color(0xFF00E676),
                        translucent: true,
                        onTap: () => onToggleBoxes(!showBoxes),
                      ),
                      const SizedBox(width: 6),
                      ReaderMiniOverlayToggle(
                        icon: Icons.align_horizontal_center_rounded,
                        label: 'Cursor',
                        active: showCursor,
                        activeColor: const Color(0xFF00E5FF),
                        translucent: true,
                        onTap: () => onToggleCursor(!showCursor),
                      ),
                      if (onToggleCursorNotes != null) ...[
                        const SizedBox(width: 6),
                        ReaderMiniOverlayToggle(
                          icon: Icons.music_note_rounded,
                          label: 'Notes',
                          active: showCursorNotes,
                          activeColor: const Color(0xFF00E5FF),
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
class AudioSyncOverlayBar extends StatelessWidget {
  final AudioSyncService service;
  final bool showBoxes;
  final bool showCursor;
  final bool safeAreaBottom;
  final ValueChanged<bool> onToggleBoxes;
  final ValueChanged<bool> onToggleCursor;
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
    this.safeAreaBottom = false,
    required this.onToggleBoxes,
    required this.onToggleCursor,
    required this.onTogglePlayPause,
    required this.onSeek,
    required this.onSelectSpeed,
    required this.onExportVideo,
    required this.onPickAudio,
    required this.onClose,
    this.onHide,
  });

  @override
  Widget build(BuildContext context) {
    final analyzing = service.isAnalyzing;
    final isErr = service.state == AudioSyncState.error;
    final isTransparent = service.isPlaying;
    final dur = math.max(1, service.durationMs);
    final pos = service.positionMs.clamp(0, dur);
    final isCustomSpeed = (service.playbackSpeed - 1.0).abs() > 0.001;

    final playControl = analyzing
        ? const Padding(
            padding: EdgeInsets.all(8),
            child: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF00E5FF)),
            ),
          )
        : IconButton(
            tooltip: service.isPlaying ? 'Pause Audio' : 'Play Synced Audio',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              service.isPlaying
                  ? Icons.pause_circle_filled_rounded
                  : Icons.play_circle_filled_rounded,
              color: isErr ? const Color(0xFFFF6B6B) : const Color(0xFF00E5FF),
              size: 28,
            ),
            onPressed: isErr ? null : onTogglePlayPause,
          );

    final trackMeta = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          service.audioName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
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
            color: isErr ? const Color(0xFFFF6B6B) : Colors.white70,
            fontSize: 11,
          ),
        ),
      ],
    );

    final actionButtons = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onHide != null)
          IconButton(
            tooltip: 'Hide Bottom Bar',
            visualDensity: VisualDensity.compact,
            icon: const Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 20,
              color: Colors.white70,
            ),
            onPressed: onHide,
          ),
        IconButton(
          tooltip: 'Select Different Audio File',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.folder_open_rounded, size: 18, color: Colors.white70),
          onPressed: analyzing ? null : onPickAudio,
        ),
        IconButton(
          tooltip: 'Close Audio Sync',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.close_rounded, size: 18, color: Colors.white70),
          onPressed: onClose,
        ),
      ],
    );

    return Container(
      decoration: isTransparent
          ? const BoxDecoration(color: Colors.transparent)
          : BoxDecoration(
              color: const Color(0xB8151A22),
              border: Border(
                top: BorderSide(color: const Color(0xFF00E5FF).withValues(alpha: 0.35)),
              ),
            ),
      child: SafeArea(
        top: false,
        bottom: safeAreaBottom,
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
                                color: const Color(0x88141A22),
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                  color: const Color(0xFF00E5FF).withValues(alpha: 0.35),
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
                        color: const Color(0x80141A22),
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
                      activeTrackColor: isTransparent ? const Color(0xFF00E5FF) : null,
                      inactiveTrackColor: isTransparent ? const Color(0x55141A22) : null,
                      thumbColor: isTransparent ? const Color(0xFF00E5FF) : null,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                    ),
                    child: Slider(
                      value: pos.toDouble(),
                      min: 0,
                      max: dur.toDouble(),
                      onChanged: (v) => onSeek(v.round()),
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
                          onSelected: onSelectSpeed,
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
                                          const Color(0x3300E5FF),
                                          const Color(0x8C141A22),
                                        )
                                      : const Color(0x80141A22))
                                  : (isCustomSpeed
                                      ? const Color(0x3300E5FF)
                                      : Colors.white.withValues(alpha: 0.08)),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: isCustomSpeed
                                    ? const Color(0xFF00E5FF)
                                    : Colors.white.withValues(alpha: isTransparent ? 0.30 : 0.22),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.speed_rounded,
                                  size: 14,
                                  color: isCustomSpeed ? const Color(0xFF00E5FF) : Colors.white70,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  AudioSyncService.formatSpeedLabel(service.playbackSpeed),
                                  style: TextStyle(
                                    color: isCustomSpeed ? const Color(0xFF00E5FF) : Colors.white,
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
                          icon: showBoxes
                              ? Icons.check_box_rounded
                              : Icons.check_box_outline_blank_rounded,
                          label: 'Boxes',
                          active: showBoxes,
                          activeColor: const Color(0xFF00E676),
                          translucent: isTransparent,
                          onTap: () => onToggleBoxes(!showBoxes),
                        ),
                        const SizedBox(width: 6),
                        ReaderMiniOverlayToggle(
                          icon: Icons.align_horizontal_center_rounded,
                          label: 'Cursor',
                          active: showCursor,
                          activeColor: const Color(0xFF00E5FF),
                          translucent: isTransparent,
                          onTap: () => onToggleCursor(!showCursor),
                        ),
                        const SizedBox(width: 6),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            backgroundColor: isTransparent ? const Color(0x88141A22) : null,
                            foregroundColor: isTransparent ? Colors.white : null,
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          ),
                          onPressed: onExportVideo,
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
    final accent = isPickingStart ? const Color(0xFF00E676) : const Color(0xFFFFB74D);
    return Material(
      color: const Color(0xEB181B20),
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
              style: const TextStyle(
                color: Colors.white,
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
                foregroundColor: Colors.white70,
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
