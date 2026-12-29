import 'package:material_ui/material_ui.dart';

import '../models/hand_isolation.dart';
import '../models/practice_section.dart';
import '../models/reader_mode.dart';
import '../rendering/stave_focus_framing.dart';
import '../rendering/stave_strip_framing.dart';
import '../theme/app_colors.dart';

/// Actions available in the View Mode top-right overflow (`⋮`) menu.
enum ReaderMoreOption {
  midi,
  playScore,
  metronome,
  piano,
  fingerings,
  record,
  audio,
  video,
  toggleBottomOverlay,
}

/// Top HUD bar for `CmusicReaderScreen` (score title, mode switcher, edit actions, display & overflow menu).
class ReaderTopBar extends StatelessWidget {
  final String fileName;
  final int pageCount;
  final ReaderMode mode;
  final bool isDirty;
  final bool canUndo;
  final bool canRedo;
  final bool isSaving;
  final bool canSwitchScore;
  final bool isFullScreen;
  final bool isMidiActive;
  final int connectedMidiDeviceCount;
  final bool isScorePlaying;
  final bool isMetronomeRunning;
  final int metronomeBpm;
  final bool showMiniPiano;
  final bool isFingeringMode;
  final bool isRecording;
  final bool hasAudio;
  final bool hideBottomOverlayBar;
  final VoidCallback onBack;
  final VoidCallback onOpenScoreSwitcher;
  final ValueChanged<ReaderMode> onModeSelected;
  final VoidCallback onUndo;
  final VoidCallback onRedo;
  final VoidCallback onSave;
  final VoidCallback onOpenDisplaySettings;
  final VoidCallback onToggleFullScreen;
  final ValueChanged<ReaderMoreOption> onSelectMoreOption;

  const ReaderTopBar({
    super.key,
    required this.fileName,
    required this.pageCount,
    required this.mode,
    required this.isDirty,
    required this.canUndo,
    required this.canRedo,
    required this.isSaving,
    required this.canSwitchScore,
    required this.isFullScreen,
    required this.isMidiActive,
    required this.connectedMidiDeviceCount,
    this.isScorePlaying = false,
    this.isMetronomeRunning = false,
    this.metronomeBpm = 100,
    this.showMiniPiano = false,
    this.isFingeringMode = false,
    required this.isRecording,
    required this.hasAudio,
    required this.hideBottomOverlayBar,
    required this.onBack,
    required this.onOpenScoreSwitcher,
    required this.onModeSelected,
    required this.onUndo,
    required this.onRedo,
    required this.onSave,
    required this.onOpenDisplaySettings,
    required this.onToggleFullScreen,
    required this.onSelectMoreOption,
  });

  @override
  Widget build(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final isCompact = width < 760;
    final showEditActions = mode != ReaderMode.view || isDirty;

    final modeSwitcher = SegmentedButton<ReaderMode>(
      showSelectedIcon: false,
      style: ButtonStyle(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: isCompact ? 8 : 12),
        ),
      ),
      segments: const [
        ButtonSegment(value: ReaderMode.view, label: Text('View', style: TextStyle(fontSize: 12))),
        ButtonSegment(value: ReaderMode.edit, label: Text('Edit', style: TextStyle(fontSize: 12))),
        ButtonSegment(value: ReaderMode.add, label: Text('Add', style: TextStyle(fontSize: 12))),
      ],
      selected: {mode},
      onSelectionChanged: (set) => onModeSelected(set.first),
    );

    final editActionButtons = <Widget>[
      IconButton(
        tooltip: 'Undo',
        visualDensity: VisualDensity.compact,
        icon: Icon(
          Icons.undo_rounded,
          color: canUndo ? chrome.foreground : chrome.foregroundDisabled,
        ),
        onPressed: canUndo ? onUndo : null,
      ),
      IconButton(
        tooltip: 'Redo',
        visualDensity: VisualDensity.compact,
        icon: Icon(
          Icons.redo_rounded,
          color: canRedo ? chrome.foreground : chrome.foregroundDisabled,
        ),
        onPressed: canRedo ? onRedo : null,
      ),
      Stack(
        clipBehavior: Clip.none,
        children: [
          IconButton(
            tooltip: 'Save .cmusic',
            visualDensity: VisualDensity.compact,
            icon: isSaving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(
                    Icons.save_rounded,
                    color: isDirty ? chrome.warningAccent : chrome.foregroundMuted,
                  ),
            onPressed: isSaving ? null : onSave,
          ),
          if (isDirty && !isSaving)
            Positioned(
              top: 8,
              right: 8,
              child: SizedBox(
                width: 7,
                height: 7,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: chrome.warningAccent,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ),
        ],
      ),
    ];

    final titleBlock = Expanded(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: canSwitchScore ? onOpenScoreSwitcher : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: chrome.foreground,
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                          height: 1.25,
                        ),
                      ),
                    ),
                    if (canSwitchScore) ...[
                      const SizedBox(width: 2),
                      Icon(
                        Icons.arrow_drop_down_rounded,
                        color: chrome.foregroundMuted,
                        size: 18,
                      ),
                    ],
                  ],
                ),
                Text(
                  '$pageCount page${pageCount == 1 ? '' : 's'}'
                  '${isDirty ? ' • Unsaved' : ''}',
                  style: TextStyle(
                    color: isDirty ? chrome.warningAccent : chrome.foregroundMuted,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final activeToolsCount = (isMidiActive ? 1 : 0) +
        (isScorePlaying ? 1 : 0) +
        (isMetronomeRunning ? 1 : 0) +
        (showMiniPiano ? 1 : 0) +
        (isFingeringMode ? 1 : 0) +
        (isRecording ? 1 : 0) +
        (hasAudio ? 1 : 0);

    void openPracticeToolsSheet() {
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (sheetCtx) => ReaderPracticeToolsSheet(
          isMidiActive: isMidiActive,
          connectedMidiDeviceCount: connectedMidiDeviceCount,
          isScorePlaying: isScorePlaying,
          isMetronomeRunning: isMetronomeRunning,
          metronomeBpm: metronomeBpm,
          showMiniPiano: showMiniPiano,
          isFingeringMode: isFingeringMode,
          isRecording: isRecording,
          hasAudio: hasAudio,
          hideBottomOverlayBar: hideBottomOverlayBar,
          onSelectOption: (option) {
            Navigator.of(sheetCtx).pop();
            onSelectMoreOption(option);
          },
        ),
      );
    }

    final rightControls = <Widget>[
      IconButton(
        tooltip: 'Display & Color Scheme',
        visualDensity: VisualDensity.compact,
        icon: Icon(Icons.tune_rounded, color: chrome.foreground),
        onPressed: onOpenDisplaySettings,
      ),
      IconButton(
        tooltip: isFullScreen ? 'Exit Full Screen' : 'Full Screen',
        visualDensity: VisualDensity.compact,
        icon: Icon(
          isFullScreen ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
          color: chrome.foreground,
        ),
        onPressed: onToggleFullScreen,
      ),
      if (mode == ReaderMode.view)
        IconButton(
          tooltip: 'More Options',
          visualDensity: VisualDensity.compact,
          onPressed: openPracticeToolsSheet,
          icon: Stack(
            clipBehavior: Clip.none,
            children: [
              Icon(Icons.more_vert_rounded, color: chrome.foreground),
              if (activeToolsCount > 0)
                Positioned(
                  top: -4,
                  right: -5,
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 15, minHeight: 15),
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: isRecording ? AppColors.accentRed : chrome.accent,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '$activeToolsCount',
                      style: TextStyle(
                        color: isRecording ? Colors.white : chrome.onAccent,
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                        height: 1.0,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
    ];

    final showCompactViewSingleRow = isCompact && mode == ReaderMode.view && !isDirty;

    return Container(
      decoration: BoxDecoration(
        color: chrome.barBackground,
        border: Border(
          bottom: BorderSide(color: chrome.border),
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: showCompactViewSingleRow
              ? Row(
                  children: [
                    IconButton(
                      tooltip: 'Back to Library',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.arrow_back_rounded, color: chrome.foreground),
                      onPressed: onBack,
                    ),
                    titleBlock,
                    IconButton(
                      tooltip: 'Edit Annotations',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.edit_outlined, color: chrome.foreground),
                      onPressed: () => onModeSelected(ReaderMode.edit),
                    ),
                    ...rightControls,
                  ],
                )
              : isCompact
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            IconButton(
                              tooltip: 'Back to Library',
                              visualDensity: VisualDensity.compact,
                              icon: Icon(Icons.arrow_back_rounded, color: chrome.foreground),
                              onPressed: onBack,
                            ),
                            titleBlock,
                            ...rightControls,
                          ],
                        ),
                        const SizedBox(height: 2),
                        LayoutBuilder(
                          builder: (context, constraints) {
                            return SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: ConstrainedBox(
                                constraints: BoxConstraints(minWidth: constraints.maxWidth),
                                child: Row(
                                  mainAxisAlignment: showEditActions
                                      ? MainAxisAlignment.spaceBetween
                                      : MainAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.only(left: 6),
                                      child: modeSwitcher,
                                    ),
                                    if (showEditActions) ...[
                                      const SizedBox(width: 8),
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: editActionButtons,
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ],
                    )
                  : Row(
                      children: [
                        IconButton(
                          tooltip: 'Back to Library',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(Icons.arrow_back_rounded, color: chrome.foreground),
                          onPressed: onBack,
                        ),
                        titleBlock,
                        const SizedBox(width: 4),
                        modeSwitcher,
                        if (showEditActions) ...editActionButtons,
                        ...rightControls,
                      ],
                    ),
        ),
      ),
    );
  }
}

/// Grouped modal bottom sheet replacing the flat overflow dropdown with categorized
/// Playback, Live Follow & Audio, and Annotate & Export controls plus active-tool pills.
class ReaderPracticeToolsSheet extends StatelessWidget {
  final bool isMidiActive;
  final int connectedMidiDeviceCount;
  final bool isScorePlaying;
  final bool isMetronomeRunning;
  final int metronomeBpm;
  final bool showMiniPiano;
  final bool isFingeringMode;
  final bool isRecording;
  final bool hasAudio;
  final bool hideBottomOverlayBar;
  final ValueChanged<ReaderMoreOption> onSelectOption;

  const ReaderPracticeToolsSheet({
    super.key,
    required this.isMidiActive,
    required this.connectedMidiDeviceCount,
    required this.isScorePlaying,
    required this.isMetronomeRunning,
    required this.metronomeBpm,
    required this.showMiniPiano,
    required this.isFingeringMode,
    required this.isRecording,
    required this.hasAudio,
    required this.hideBottomOverlayBar,
    required this.onSelectOption,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final chrome = ReaderChromeTheme.of(context);

    final activePills = <({String label, Color color, ReaderMoreOption option})>[
      if (isScorePlaying)
        (label: 'Playing Score', color: chrome.successAccent, option: ReaderMoreOption.playScore),
      if (isMetronomeRunning)
        (
          label: 'Metronome $metronomeBpm BPM',
          color: chrome.warningAccent,
          option: ReaderMoreOption.metronome,
        ),
      if (showMiniPiano)
        (label: 'Mini Piano', color: chrome.accent, option: ReaderMoreOption.piano),
      if (isMidiActive)
        (
          label: connectedMidiDeviceCount > 0 ? 'MIDI ($connectedMidiDeviceCount)' : 'MIDI',
          color: chrome.accent,
          option: ReaderMoreOption.midi,
        ),
      if (isRecording)
        (label: 'Recording', color: chrome.dangerAccent, option: ReaderMoreOption.record),
      if (hasAudio)
        (label: 'Synced Audio', color: chrome.accent, option: ReaderMoreOption.audio),
      if (isFingeringMode)
        (label: 'Fingerings', color: chrome.accent, option: ReaderMoreOption.fingerings),
    ];

    Widget sectionLabel(String text) => Padding(
          padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
          child: Text(
            text,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.primary,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.3,
            ),
          ),
        );

    Widget toolTile({
      required ReaderMoreOption option,
      required IconData icon,
      required String title,
      required String subtitle,
      bool active = false,
      Color? activeColor,
      Color? idleIconColor,
      String? statusBadge,
    }) {
      final accent = activeColor ?? chrome.accent;
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Material(
          color: active
              ? accent.withValues(alpha: theme.brightness == Brightness.light ? 0.10 : 0.16)
              : theme.colorScheme.surfaceContainerHigh,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(
              color: active
                  ? accent.withValues(alpha: 0.65)
                  : theme.colorScheme.outlineVariant.withValues(alpha: 0.25),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => onSelectOption(option),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: active
                          ? accent.withValues(alpha: 0.18)
                          : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      icon,
                      size: 20,
                      color: active ? accent : (idleIconColor ?? theme.colorScheme.onSurfaceVariant),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: active ? accent : theme.colorScheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          subtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (statusBadge != null) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        statusBadge,
                        style: TextStyle(
                          color: accent,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ] else if (active) ...[
                    const SizedBox(width: 8),
                    Icon(Icons.check_circle_rounded, size: 18, color: accent),
                  ] else ...[
                    const SizedBox(width: 6),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.84,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 10),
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
                      Expanded(
                        child: Text(
                          'Practice Tools',
                          style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (activePills.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.primaryContainer,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '${activePills.length} Active',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.onPrimaryContainer,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                    ],
                  ),
                  if (activePills.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: activePills.map((pill) {
                        return ActionChip(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          backgroundColor: pill.color.withValues(alpha: 0.14),
                          side: BorderSide(color: pill.color.withValues(alpha: 0.55)),
                          avatar: Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: pill.color,
                              shape: BoxShape.circle,
                            ),
                          ),
                          label: Text(
                            pill.label,
                            style: TextStyle(
                              color: pill.color,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          onPressed: () => onSelectOption(pill.option),
                        );
                      }).toList(),
                    ),
                  ],
                ],
              ),
            ),
            Divider(
              height: 1,
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.35),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    sectionLabel('Playback'),
                    toolTile(
                      option: ReaderMoreOption.playScore,
                      icon: isScorePlaying
                          ? Icons.pause_circle_outline_rounded
                          : Icons.play_circle_outline_rounded,
                      title: isScorePlaying ? 'Pause Score Playback' : 'Play Score (Piano)',
                      subtitle: 'Hear synthesized piano playback following the score',
                      active: isScorePlaying,
                      activeColor: chrome.successAccent,
                      statusBadge: isScorePlaying ? 'Playing' : null,
                    ),
                    toolTile(
                      option: ReaderMoreOption.metronome,
                      icon: Icons.timer_outlined,
                      title: isMetronomeRunning ? 'Metronome ($metronomeBpm BPM)' : 'Metronome',
                      subtitle: 'Tempo slider, tap tempo, time signature & beat pulse',
                      active: isMetronomeRunning,
                      activeColor: chrome.warningAccent,
                      statusBadge: isMetronomeRunning ? '$metronomeBpm BPM' : null,
                    ),
                    toolTile(
                      option: ReaderMoreOption.piano,
                      icon: Icons.piano_outlined,
                      title: showMiniPiano ? 'Hide Mini Piano' : 'Mini Piano Strip',
                      subtitle: 'Color-coded keyboard & falling Synthesia note strips',
                      active: showMiniPiano,
                      activeColor: chrome.accent,
                      statusBadge: showMiniPiano ? 'Shown' : null,
                    ),
                    sectionLabel('Live Follow & Audio'),
                    toolTile(
                      option: ReaderMoreOption.midi,
                      icon: Icons.piano_rounded,
                      title: isMidiActive && connectedMidiDeviceCount > 0
                          ? 'MIDI ($connectedMidiDeviceCount)'
                          : 'MIDI',
                      subtitle: 'Follow along with a USB or Bluetooth MIDI keyboard',
                      active: isMidiActive,
                      activeColor: chrome.accent,
                      statusBadge: isMidiActive ? 'Connected' : null,
                    ),
                    toolTile(
                      option: ReaderMoreOption.audio,
                      icon: Icons.audiotrack_rounded,
                      title: hasAudio ? 'Change Audio' : 'Import Audio',
                      subtitle: 'Align and play an MP3 or WAV recording with the score',
                      active: hasAudio,
                      activeColor: chrome.accent,
                      statusBadge: hasAudio ? 'Loaded' : null,
                    ),
                    toolTile(
                      option: ReaderMoreOption.record,
                      icon: isRecording
                          ? Icons.stop_circle_rounded
                          : Icons.fiber_manual_record_rounded,
                      title: isRecording ? 'Stop Rec' : 'Record',
                      subtitle: 'Record sight-reading audio with live Mic Follow diagnostics',
                      active: isRecording,
                      activeColor: chrome.dangerAccent,
                      idleIconColor: chrome.dangerAccent.withValues(alpha: 0.85),
                      statusBadge: isRecording ? 'REC' : null,
                    ),
                    if (isRecording || hasAudio)
                      toolTile(
                        option: ReaderMoreOption.toggleBottomOverlay,
                        icon: hideBottomOverlayBar
                            ? Icons.visibility_rounded
                            : Icons.visibility_off_rounded,
                        title: hideBottomOverlayBar ? 'Show Bottom Bar' : 'Hide Bottom Bar',
                        subtitle: 'Toggle the docked recording or audio playback bar',
                      ),
                    sectionLabel('Annotate & Export'),
                    toolTile(
                      option: ReaderMoreOption.fingerings,
                      icon: Icons.pan_tool_alt_outlined,
                      title: isFingeringMode ? 'Exit Fingering Mode' : 'Annotate Fingerings',
                      subtitle: 'Place 1–5 fingerings stored externally from .cmusic files',
                      active: isFingeringMode,
                      activeColor: chrome.accent,
                      statusBadge: isFingeringMode ? 'Editing' : null,
                    ),
                    toolTile(
                      option: ReaderMoreOption.video,
                      icon: Icons.videocam_outlined,
                      title: 'Export Video with Audio',
                      subtitle: 'Render a synced score-follow video clip to share',
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Bottom navigation, scrubber, and mode-chip HUD bar for `CmusicReaderScreen`.
class ReaderBottomBar extends StatelessWidget {
  final int totalPages;
  final int currentPage;
  final int? scrubbingPage;
  final bool inStripMode;
  final List<StaveStripSegment> stripSegments;
  final int currentStripIndex;
  final StaveFocusArea? focusArea;
  final List<StaveFocusArea> staveAreas;
  final int currentStaveIndex;
  final bool halfPageActive;
  final HalfPageTurnState? halfPageState;
  final bool pageHalfActive;
  final PageHalfTurnState? pageHalfState;
  final bool transparentOverlay;
  final bool horizontalStaveStrip;
  final double staveVerticalPadding;
  final bool showPlayedNoteBoxes;
  final bool showPlayheadCursor;
  final bool showCursorDetectedNotes;
  final bool staveFocusMode;
  final bool halfPageTurn;
  final bool isMicActive;
  final bool isRecording;
  final bool isMusicFollowActive;
  final bool allowVerticalHalfPage;
  final bool allowVerticalLandscapeMicFollow;
  final PracticeSection? activePracticeSection;
  final int sectionLoopCount;
  final HandIsolationMode handIsolationMode;
  final ValueChanged<int> onStepStripSegment;
  final ValueChanged<int> onJumpToStripSegment;
  final ValueChanged<int> onStepStave;
  final ValueChanged<int> onFocusStaveIndex;
  final ValueChanged<int> onStepPage;
  final ValueChanged<int> onStepPageHalf;
  final ValueChanged<int> onPageScrubStart;
  final ValueChanged<int> onPageScrubUpdate;
  final ValueChanged<int> onPageScrubEnd;
  final ValueChanged<bool> onSetHorizontalStaveStrip;
  final VoidCallback onToggleMicFollow;
  final VoidCallback onOpenStavePaddingSheet;
  final ValueChanged<bool> onSetShowPlayedNoteBoxes;
  final ValueChanged<bool> onSetShowPlayheadCursor;
  final ValueChanged<bool> onSetShowCursorDetectedNotes;
  final ValueChanged<bool> onSetStaveFocusMode;
  final ValueChanged<bool> onSetHalfPageTurn;
  final VoidCallback onOpenPracticeSectionSheet;
  final ValueChanged<HandIsolationMode>? onCycleHandIsolation;

  const ReaderBottomBar({
    super.key,
    required this.totalPages,
    required this.currentPage,
    required this.scrubbingPage,
    required this.inStripMode,
    required this.stripSegments,
    required this.currentStripIndex,
    required this.focusArea,
    required this.staveAreas,
    required this.currentStaveIndex,
    required this.halfPageActive,
    required this.halfPageState,
    required this.pageHalfActive,
    required this.pageHalfState,
    required this.transparentOverlay,
    required this.horizontalStaveStrip,
    required this.staveVerticalPadding,
    required this.showPlayedNoteBoxes,
    required this.showPlayheadCursor,
    required this.showCursorDetectedNotes,
    required this.staveFocusMode,
    required this.halfPageTurn,
    required this.isMicActive,
    required this.isRecording,
    required this.isMusicFollowActive,
    required this.allowVerticalHalfPage,
    required this.allowVerticalLandscapeMicFollow,
    required this.activePracticeSection,
    required this.sectionLoopCount,
    this.handIsolationMode = HandIsolationMode.both,
    required this.onStepStripSegment,
    required this.onJumpToStripSegment,
    required this.onStepStave,
    required this.onFocusStaveIndex,
    required this.onStepPage,
    required this.onStepPageHalf,
    required this.onPageScrubStart,
    required this.onPageScrubUpdate,
    required this.onPageScrubEnd,
    required this.onSetHorizontalStaveStrip,
    required this.onToggleMicFollow,
    required this.onOpenStavePaddingSheet,
    required this.onSetShowPlayedNoteBoxes,
    required this.onSetShowPlayheadCursor,
    required this.onSetShowCursorDetectedNotes,
    required this.onSetStaveFocusMode,
    required this.onSetHalfPageTurn,
    required this.onOpenPracticeSectionSheet,
    this.onCycleHandIsolation,
  });

  @override
  Widget build(BuildContext context) {
    final chrome = ReaderChromeTheme.of(context);
    final fgColor = transparentOverlay ? Colors.white : chrome.foreground;
    final mutedIconColor = transparentOverlay ? Colors.white60 : chrome.foregroundMuted;
    final activeFollowColor = transparentOverlay ? AppColors.accentCyan : chrome.followAccent;
    final activeSuccessColor = transparentOverlay ? AppColors.accentGreen : chrome.successAccent;

    final inStaveFocus = focusArea != null;
    final isCompact = MediaQuery.sizeOf(context).width < 880;
    final safeStripIdx = inStripMode && stripSegments.isNotEmpty
        ? currentStripIndex.clamp(0, stripSegments.length - 1)
        : 0;
    final halfState = halfPageState;
    final pHalfState = pageHalfState;
    final canStepHalfPrev = halfState != null
        ? (halfState.leftStaveIndex > 0 || halfState.rightStaveIndex > 0)
        : currentStaveIndex > 0;
    final canStepHalfNext = halfState != null
        ? (halfState.leftStaveIndex < stripSegments.length - 1 ||
            halfState.rightStaveIndex < stripSegments.length - 1)
        : currentStaveIndex < staveAreas.length - 1;
    final canStepPageHalfPrev = pHalfState != null
        ? (pHalfState.topPageIndex > 0 || pHalfState.bottomPageIndex > 0)
        : currentPage > 0;
    final canStepPageHalfNext = pHalfState != null
        ? (pHalfState.topPageIndex < totalPages - 1 ||
            pHalfState.bottomPageIndex < totalPages - 1)
        : currentPage < totalPages - 1;

    final statusLabel = inStripMode
        ? 'Stave ${safeStripIdx + 1}/${stripSegments.length} • P${stripSegments[safeStripIdx].pageIndex + 1}'
        : (halfState != null && halfState.isSplit)
            ? 'Half S${halfState.leftStaveIndex + 1} | S${halfState.rightStaveIndex + 1} • P${currentPage + 1}'
            : (pHalfState != null && pHalfState.isSplit)
                ? 'Half P${pHalfState.topPageIndex + 1} / P${pHalfState.bottomPageIndex + 1}'
                : inStaveFocus
                    ? 'Row ${focusArea!.rowIndex + 1}/${focusArea!.rowsOnPage} • P${focusArea!.pageIndex + 1}'
                    : 'Page ${currentPage + 1} of $totalPages';

    Widget buildStatusLabel({bool ellipsize = false}) {
      final text = Text(
        statusLabel,
        maxLines: ellipsize ? 1 : null,
        overflow: ellipsize ? TextOverflow.ellipsis : null,
        style: TextStyle(
          color: fgColor,
          fontWeight: FontWeight.w500,
          fontSize: 12,
        ),
      );
      if (!transparentOverlay) return text;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: AppColors.overlayPill,
          borderRadius: BorderRadius.circular(12),
        ),
        child: text,
      );
    }

    final navBtnStyle = transparentOverlay
        ? IconButton.styleFrom(backgroundColor: AppColors.overlayPillMedium)
        : null;

    final prevBtn = IconButton(
      tooltip: inStripMode
          ? 'Previous Stave'
          : (halfPageActive || pageHalfActive)
              ? 'Previous Half-Page'
              : inStaveFocus
                  ? 'Previous Grand Staff'
                  : 'Previous Page',
      style: navBtnStyle,
      visualDensity: VisualDensity.compact,
      icon: Icon(Icons.chevron_left_rounded, color: fgColor),
      onPressed: inStripMode
          ? ((safeStripIdx > 0 || activePracticeSection != null)
              ? () => onStepStripSegment(-1)
              : null)
          : pageHalfActive
              ? (canStepPageHalfPrev ? () => onStepPageHalf(-1) : null)
              : inStaveFocus
                  ? (canStepHalfPrev ? () => onStepStave(-1) : null)
                  : (currentPage > 0 ? () => onStepPage(-1) : null),
    );

    final nextBtn = IconButton(
      tooltip: inStripMode
          ? 'Next Stave'
          : (halfPageActive || pageHalfActive)
              ? 'Next Half-Page'
              : inStaveFocus
                  ? 'Next Grand Staff'
                  : 'Next Page',
      style: navBtnStyle,
      visualDensity: VisualDensity.compact,
      icon: Icon(Icons.chevron_right_rounded, color: fgColor),
      onPressed: inStripMode
          ? ((safeStripIdx < stripSegments.length - 1 || activePracticeSection != null)
              ? () => onStepStripSegment(1)
              : null)
          : pageHalfActive
              ? (canStepPageHalfNext ? () => onStepPageHalf(1) : null)
              : inStaveFocus
                  ? (canStepHalfNext ? () => onStepStave(1) : null)
                  : (currentPage < totalPages - 1 ? () => onStepPage(1) : null),
    );

    final sliderWidget = inStripMode
        ? (stripSegments.length > 1
            ? Slider(
                value: safeStripIdx
                    .toDouble()
                    .clamp(0, (stripSegments.length - 1).toDouble()),
                min: 0,
                max: (stripSegments.length - 1).toDouble(),
                divisions: stripSegments.length - 1,
                label:
                    'Stave ${safeStripIdx + 1} (P${stripSegments[safeStripIdx].pageIndex + 1})',
                onChanged: (val) => onJumpToStripSegment(val.round()),
              )
            : const SizedBox.shrink())
        : inStaveFocus
            ? (staveAreas.length > 1
                ? Slider(
                    value: currentStaveIndex
                        .toDouble()
                        .clamp(0, (staveAreas.length - 1).toDouble()),
                    min: 0,
                    max: (staveAreas.length - 1).toDouble(),
                    divisions: staveAreas.length - 1,
                    label: 'Row ${focusArea!.rowIndex + 1} (P${focusArea!.pageIndex + 1})',
                    onChanged: (val) => onFocusStaveIndex(val.round()),
                  )
                : const SizedBox.shrink())
            : (totalPages > 1
                ? Slider(
                    value: (scrubbingPage ?? currentPage)
                        .toDouble()
                        .clamp(0, (totalPages - 1).toDouble()),
                    min: 0,
                    max: (totalPages - 1).toDouble(),
                    divisions: totalPages - 1,
                    label: '${(scrubbingPage ?? currentPage) + 1}',
                    onChangeStart: (val) => onPageScrubStart(val.round()),
                    onChanged: (val) => onPageScrubUpdate(val.round()),
                    onChangeEnd: (val) => onPageScrubEnd(val.round()),
                  )
                : const SizedBox.shrink());

    final stripChip = FilterChip(
      label: const Text('Horizontal Scroll', style: TextStyle(fontSize: 11)),
      selected: horizontalStaveStrip,
      onSelected: onSetHorizontalStaveStrip,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.view_carousel_outlined,
        size: 15,
        color: horizontalStaveStrip ? activeFollowColor : mutedIconColor,
      ),
    );

    final micFollowChip = FilterChip(
      label: const Text('Mic Follow', style: TextStyle(fontSize: 11)),
      selected: isMicActive && !isRecording,
      onSelected: (_) => onToggleMicFollow(),
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.graphic_eq_rounded,
        size: 15,
        color: (isMicActive && !isRecording) ? activeFollowColor : mutedIconColor,
      ),
    );

    final paddingChip = ActionChip(
      label: Text(
        'Pad ${(staveVerticalPadding * 100).round()}%',
        style: const TextStyle(fontSize: 11),
      ),
      onPressed: onOpenStavePaddingSheet,
      visualDensity: VisualDensity.compact,
      avatar: Icon(Icons.height_rounded, size: 15, color: mutedIconColor),
    );

    final boxesChip = FilterChip(
      label: const Text('Boxes', style: TextStyle(fontSize: 11)),
      selected: showPlayedNoteBoxes,
      onSelected: onSetShowPlayedNoteBoxes,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.check_box_outline_blank_rounded,
        size: 15,
        color: showPlayedNoteBoxes ? activeSuccessColor : mutedIconColor,
      ),
    );

    final cursorChip = FilterChip(
      label: const Text('Cursor', style: TextStyle(fontSize: 11)),
      selected: showPlayheadCursor,
      onSelected: onSetShowPlayheadCursor,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.align_horizontal_center_rounded,
        size: 15,
        color: showPlayheadCursor ? activeFollowColor : mutedIconColor,
      ),
    );

    final cursorNotesChip = FilterChip(
      label: const Text('Cursor Notes', style: TextStyle(fontSize: 11)),
      selected: showCursorDetectedNotes,
      onSelected: onSetShowCursorDetectedNotes,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.music_note_rounded,
        size: 15,
        color: showCursorDetectedNotes ? activeFollowColor : mutedIconColor,
      ),
    );

    final staveSnapChip = FilterChip(
      label: const Text('Stave-Snap', style: TextStyle(fontSize: 11)),
      selected: staveFocusMode,
      onSelected: onSetStaveFocusMode,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.view_agenda_outlined,
        size: 15,
        color: staveFocusMode ? activeFollowColor : mutedIconColor,
      ),
    );

    final useLeftRightSplitIcon = allowVerticalLandscapeMicFollow;
    final halfPageChip = FilterChip(
      label: const Text('Half-Page', style: TextStyle(fontSize: 11)),
      selected: halfPageTurn,
      onSelected: onSetHalfPageTurn,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        useLeftRightSplitIcon
            ? Icons.vertical_split_rounded
            : Icons.horizontal_split_rounded,
        size: 15,
        color: halfPageTurn ? activeFollowColor : mutedIconColor,
      ),
    );

    final activeLoop = activePracticeSection;
    final loopChip = FilterChip(
      label: Text(
        activeLoop == null
            ? 'Loop'
            : 'Loop: ${activeLoop.name}${sectionLoopCount > 0 ? ' (${sectionLoopCount + 1})' : ''}',
        style: const TextStyle(fontSize: 11),
      ),
      selected: activeLoop != null,
      onSelected: (_) => onOpenPracticeSectionSheet(),
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        activeLoop != null ? Icons.repeat_on_rounded : Icons.repeat_rounded,
        size: 15,
        color: activeLoop != null ? activeSuccessColor : mutedIconColor,
      ),
    );

    final handChip = FilterChip(
      label: Text(
        handIsolationMode == HandIsolationMode.both
            ? 'Hands: Both'
            : '${handIsolationMode.shortLabel} Only',
        style: const TextStyle(fontSize: 11),
      ),
      selected: handIsolationMode != HandIsolationMode.both,
      onSelected: onCycleHandIsolation != null
          ? (_) => onCycleHandIsolation!(handIsolationMode.next)
          : null,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      avatar: Icon(
        Icons.front_hand_outlined,
        size: 15,
        color: handIsolationMode != HandIsolationMode.both
            ? activeFollowColor
            : mutedIconColor,
      ),
    );

    final modeChips = inStripMode
        ? <Widget>[
            stripChip,
            loopChip,
            micFollowChip,
            if (onCycleHandIsolation != null) handChip,
            if (isMusicFollowActive) ...[
              boxesChip,
              cursorChip,
              cursorNotesChip,
            ],
            paddingChip,
          ]
        : <Widget>[
            stripChip,
            if (allowVerticalLandscapeMicFollow || isMicActive) micFollowChip,
            if (onCycleHandIsolation != null) handChip,
            if (allowVerticalLandscapeMicFollow && isMusicFollowActive) ...[
              boxesChip,
              cursorChip,
              cursorNotesChip,
            ],
            if (allowVerticalHalfPage) halfPageChip,
            staveSnapChip,
          ];

    final chipsRow = _ScrollableChipsRow(
      hintColor: mutedIconColor,
      children: [
        for (var i = 0; i < modeChips.length; i++) ...[
          if (i > 0) const SizedBox(width: 6),
          modeChips[i],
        ],
      ],
    );

    Widget barBody = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: isCompact
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    prevBtn,
                    Expanded(child: sliderWidget),
                    nextBtn,
                  ],
                ),
                Row(
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 140),
                      child: Padding(
                        padding: const EdgeInsets.only(left: 8, right: 8),
                        child: buildStatusLabel(ellipsize: true),
                      ),
                    ),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: chipsRow,
                      ),
                    ),
                  ],
                ),
              ],
            )
          : Row(
              children: [
                prevBtn,
                buildStatusLabel(),
                Expanded(child: sliderWidget),
                nextBtn,
                const SizedBox(width: 4),
                Flexible(
                  flex: 0,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: MediaQuery.sizeOf(context).width * 0.58,
                    ),
                    child: chipsRow,
                  ),
                ),
              ],
            ),
    );

    if (transparentOverlay) {
      barBody = SliderTheme(
        data: SliderTheme.of(context).copyWith(
          activeTrackColor: AppColors.accentCyan,
          inactiveTrackColor: AppColors.overlayTrackInactive,
          thumbColor: AppColors.accentCyan,
        ),
        child: ChipTheme(
          data: ChipTheme.of(context).copyWith(
            backgroundColor: AppColors.overlayPill,
            selectedColor: AppColors.overlayChipSelected,
            labelStyle: const TextStyle(color: Colors.white, fontSize: 11),
            secondaryLabelStyle: const TextStyle(color: Colors.white, fontSize: 11),
          ),
          child: barBody,
        ),
      );
    }

    return Container(
      decoration: transparentOverlay
          ? const BoxDecoration(color: Colors.transparent)
          : BoxDecoration(
              color: chrome.barBackgroundSoft,
              border: Border(
                top: BorderSide(color: chrome.border),
              ),
            ),
      child: SafeArea(
        top: false,
        child: barBody,
      ),
    );
  }
}

/// Horizontally scrollable chip row with dynamic edge fade mask and subtle chevron hint
/// whenever additional chips extend past the visible bounds.
class _ScrollableChipsRow extends StatefulWidget {
  final List<Widget> children;
  final Color hintColor;

  const _ScrollableChipsRow({
    required this.children,
    required this.hintColor,
  });

  @override
  State<_ScrollableChipsRow> createState() => _ScrollableChipsRowState();
}

class _ScrollableChipsRowState extends State<_ScrollableChipsRow> {
  final ScrollController _controller = ScrollController();
  bool _canScrollLeft = false;
  bool _canScrollRight = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncMetrics());
  }

  @override
  void didUpdateWidget(covariant _ScrollableChipsRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncMetrics());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _syncMetrics() {
    if (!mounted || !_controller.hasClients) return;
    final pos = _controller.position;
    final nextLeft = pos.pixels > 2.0;
    final nextRight = pos.maxScrollExtent > 2.0 && pos.pixels < pos.maxScrollExtent - 2.0;
    if (nextLeft != _canScrollLeft || nextRight != _canScrollRight) {
      setState(() {
        _canScrollLeft = nextLeft;
        _canScrollRight = nextRight;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget scrollable = NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        _syncMetrics();
        return false;
      },
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (notification) {
          _syncMetrics();
          return false;
        },
        child: SingleChildScrollView(
          controller: _controller,
          scrollDirection: Axis.horizontal,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: widget.children,
          ),
        ),
      ),
    );

    if (_canScrollLeft || _canScrollRight) {
      scrollable = ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (bounds) {
          return LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [
              _canScrollLeft ? Colors.transparent : Colors.white,
              Colors.white,
              Colors.white,
              _canScrollRight ? Colors.transparent : Colors.white,
            ],
            stops: const [0.0, 0.06, 0.92, 1.0],
          ).createShader(bounds);
        },
        child: scrollable,
      );
    }

    return Stack(
      alignment: Alignment.centerRight,
      children: [
        scrollable,
        if (_canScrollRight)
          IgnorePointer(
            child: Padding(
              padding: const EdgeInsets.only(right: 1),
              child: Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: widget.hintColor.withValues(alpha: 0.75),
              ),
            ),
          ),
      ],
    );
  }
}
