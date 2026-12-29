import 'dart:math' as math;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:material_ui/material_ui.dart';

import '../models/color_schemes.dart';
import '../models/hand_isolation.dart';
import '../rendering/stave_strip_framing.dart';
import '../theme/app_colors.dart';

/// Compact, scrollable, color-coded 88-key mini piano strip docked inside the reader.
///
/// Features:
/// - CheatMusic A–G color scheme on every white and black key.
/// - Black keys dynamically colored by whether the piece uses sharps (`C♯, D♯, F♯, G♯, A♯`)
///   or flats (`D♭, E♭, G♭, A♭, B♭`), with explicit note-letter precedence for active beats.
/// - Optional Synthesia-style falling color note strips synced smoothly at 60 FPS.
/// - Built-in MP3-free Score Playback controls (Play/Pause + BPM stepper) and tap-to-hear keys.
class MiniPianoStrip extends StatefulWidget {
  static const int minMidi = 21; // A0
  static const int maxMidi = 108; // C8

  final ColorSchemePreset colorScheme;
  final List<ScoreBeatEvent> timeline;
  final ScoreBeatEvent? activeEvent;
  final double? fractionalEventIndex;
  final List<double> eventStartBeats;
  final List<double> eventDurationBeats;
  final double? currentBeatPos;
  final Set<int> playedMidiNotes;
  final bool preferFlats;
  final bool showNoteStrips;
  final bool isFullScreen;
  final double lookAheadUnits;
  final bool isScorePlaying;
  final int playbackBpm;
  final String? playbackButtonLabel;
  final bool showBpmControls;
  final int audioPositionMs;
  final int audioDurationMs;
  final HandIsolationMode handMode;
  final ValueChanged<HandIsolationMode> onCycleHandMode;
  final ValueChanged<bool> onToggleNoteStrips;
  final VoidCallback? onToggleFullScreen;
  final VoidCallback? onToggleSharpFlat;
  final VoidCallback? onToggleScorePlayback;
  final ValueChanged<int>? onChangePlaybackBpm;
  final ValueChanged<int>? onAudioSeek;
  final ValueChanged<int>? onKeyTap;
  final VoidCallback onClose;

  const MiniPianoStrip({
    super.key,
    required this.colorScheme,
    this.timeline = const [],
    required this.activeEvent,
    this.fractionalEventIndex,
    this.eventStartBeats = const [],
    this.eventDurationBeats = const [],
    this.currentBeatPos,
    this.playedMidiNotes = const {},
    this.preferFlats = false,
    this.showNoteStrips = false,
    this.isFullScreen = false,
    this.lookAheadUnits = 7.0,
    this.isScorePlaying = false,
    this.playbackBpm = 100,
    this.playbackButtonLabel,
    this.showBpmControls = true,
    this.audioPositionMs = 0,
    this.audioDurationMs = 0,
    required this.handMode,
    required this.onCycleHandMode,
    required this.onToggleNoteStrips,
    this.onToggleFullScreen,
    this.onToggleSharpFlat,
    this.onToggleScorePlayback,
    this.onChangePlaybackBpm,
    this.onAudioSeek,
    this.onKeyTap,
    required this.onClose,
  });

  static const List<String> _sharpNames = [
    'C',
    'C♯',
    'D',
    'D♯',
    'E',
    'F',
    'F♯',
    'G',
    'G♯',
    'A',
    'A♯',
    'B',
  ];

  static const List<String> _flatNames = [
    'C',
    'D♭',
    'D',
    'E♭',
    'E',
    'F',
    'G♭',
    'G',
    'A♭',
    'A',
    'B♭',
    'B',
  ];

  /// Map a MIDI note to its display name respecting sharp vs flat spelling.
  static String midiToDisplayName(int midi, {bool preferFlats = false}) {
    final pc = ((midi % 12) + 12) % 12;
    final octave = (midi ~/ 12) - 1;
    final names = preferFlats ? _flatNames : _sharpNames;
    return '${names[pc]}$octave';
  }

  /// Map a MIDI note to its pitch class label (without octave) respecting sharp vs flat spelling.
  static String pitchClassLabel(int midi, {bool preferFlats = false}) {
    final pc = ((midi % 12) + 12) % 12;
    final names = preferFlats ? _flatNames : _sharpNames;
    return names[pc];
  }

  /// Map a MIDI note to its CheatMusic base letter (`a`..`g`), coloring black keys by the
  /// lower neighbor for sharps (`C♯ -> c`) or upper neighbor for flats (`D♭ -> d`).
  static String letterForMidi(int midi, {bool preferFlats = false}) {
    const sharpLetters = ['c', 'c', 'd', 'd', 'e', 'f', 'f', 'g', 'g', 'a', 'a', 'b'];
    const flatLetters = ['c', 'd', 'd', 'e', 'e', 'f', 'g', 'g', 'a', 'a', 'b', 'b'];
    final pc = ((midi % 12) + 12) % 12;
    return preferFlats ? flatLetters[pc] : sharpLetters[pc];
  }

  /// Whether [midi] is a black key (`C#, D#, F#, G#, A#`).
  static bool isBlackKey(int midi) {
    final pc = ((midi % 12) + 12) % 12;
    return pc == 1 || pc == 3 || pc == 6 || pc == 8 || pc == 10;
  }

  /// Resolve the CheatMusic letter color for [midi], honoring explicit sharp/flat note letter
  /// from [event] first, then falling back to [preferFlats] for black keys.
  static Color colorForMidi(
    int midi,
    ColorSchemePreset scheme, {
    ScoreBeatEvent? event,
    bool preferFlats = false,
  }) {
    final pc = ((midi % 12) + 12) % 12;
    if (event != null) {
      for (final note in event.notes) {
        final notePc = StaveStripFraming.pitchClassForNote(note.letter, note.accidental);
        if (notePc == pc && note.letter.isNotEmpty) {
          return scheme.colorForLetter(note.letter);
        }
      }
    }
    return scheme.colorForLetter(letterForMidi(midi, preferFlats: preferFlats));
  }

  @override
  State<MiniPianoStrip> createState() => _MiniPianoStripState();
}

class _MiniPianoStripState extends State<MiniPianoStrip> {
  static const double _whiteKeyWidth = 24.0;
  static const double _compactPianoHeight = 70.0;
  static const double _fullScreenPianoHeight = 96.0;
  static const double _compactWaterfallHeight = 104.0;

  double get _pianoHeight =>
      widget.isFullScreen ? _fullScreenPianoHeight : _compactPianoHeight;

  late final ScrollController _scrollController;
  late final List<int> _whiteMidis;
  late final Map<int, int> _midiToWhiteIndex;
  bool _hasInitialCentered = false;
  int? _lastAutoCenteredEventIndex;
  double? _scrubAudioMs;

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController();
    _whiteMidis = [];
    _midiToWhiteIndex = {};
    for (var m = MiniPianoStrip.minMidi; m <= MiniPianoStrip.maxMidi; m++) {
      if (!MiniPianoStrip.isBlackKey(m)) {
        _midiToWhiteIndex[m] = _whiteMidis.length;
        _whiteMidis.add(m);
      } else {
        _midiToWhiteIndex[m] = math.max(0, _whiteMidis.length - 1);
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoCenterIfNeeded(animate: false));
  }

  @override
  void didUpdateWidget(covariant MiniPianoStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeEvent?.index != widget.activeEvent?.index) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _autoCenterIfNeeded(animate: true));
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _autoCenterIfNeeded({required bool animate}) {
    if (!mounted || !_scrollController.hasClients) return;
    final viewportW = _scrollController.position.viewportDimension;
    if (viewportW <= 0) return;

    final ev = widget.activeEvent;
    final activeMidis = ev?.midiNotes ?? const <int>{};
    if (activeMidis.isEmpty) {
      if (_hasInitialCentered) return;
      _hasInitialCentered = true;
      _scrollToCenterMidi(60, animate: false);
      return;
    }

    if (_hasInitialCentered && ev?.index == _lastAutoCenteredEventIndex) return;
    _hasInitialCentered = true;
    _lastAutoCenteredEventIndex = ev?.index;

    final minM = activeMidis.reduce(math.min);
    final maxM = activeMidis.reduce(math.max);
    final minX = (_midiToWhiteIndex[minM] ?? 0) * _whiteKeyWidth;
    final maxX = ((_midiToWhiteIndex[maxM] ?? 0) + 1) * _whiteKeyWidth;

    final curOffset = _scrollController.offset;
    final visStart = curOffset + 12.0;
    final visEnd = curOffset + viewportW - 12.0;
    if (minX >= visStart && maxX <= visEnd) {
      return;
    }

    final midMidi = ((minM + maxM) / 2.0).round();
    _scrollToCenterMidi(midMidi, animate: animate);
  }

  void _scrollToCenterMidi(int midi, {required bool animate}) {
    if (!_scrollController.hasClients) return;
    final whiteIdx =
        _midiToWhiteIndex[midi.clamp(MiniPianoStrip.minMidi, MiniPianoStrip.maxMidi)] ?? 23;
    final keyCenterX = (whiteIdx + 0.5) * _whiteKeyWidth;
    final viewportW = _scrollController.position.viewportDimension;
    final maxScroll = _scrollController.position.maxScrollExtent;
    final target = (keyCenterX - viewportW * 0.5).clamp(0.0, maxScroll);
    if (!animate) {
      _scrollController.jumpTo(target);
    } else {
      _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    }
  }

  int? _hitTestKey(Offset localPos, double pianoHeight) {
    final x = localPos.dx;
    final y = localPos.dy;
    if (x < 0 || y < 0 || y > pianoHeight) return null;

    final blackW = _whiteKeyWidth * 0.62;
    final blackH = pianoHeight * 0.58;

    // Check black keys first (they sit above white keys).
    if (y <= blackH) {
      for (var i = 0; i < _whiteMidis.length; i++) {
        final whiteMidi = _whiteMidis[i];
        final blackMidi = whiteMidi + 1;
        if (blackMidi > MiniPianoStrip.maxMidi || !MiniPianoStrip.isBlackKey(blackMidi)) continue;
        final bx = (i + 1) * _whiteKeyWidth - blackW * 0.5;
        if (x >= bx && x <= bx + blackW) {
          return blackMidi;
        }
      }
    }

    final whiteIdx = (x / _whiteKeyWidth).floor();
    if (whiteIdx >= 0 && whiteIdx < _whiteMidis.length) {
      return _whiteMidis[whiteIdx];
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final ev = widget.activeEvent;
    final expectedMidis = ev?.midiNotes ?? const <int>{};
    final sortedExpected = expectedMidis.toList()..sort();
    final totalWidth = _whiteMidis.length * _whiteKeyWidth;
    final canPlayScore = widget.timeline.isNotEmpty && widget.onToggleScorePlayback != null;

    return Container(
      decoration: BoxDecoration(
        color: AppColors.readerHudBar,
        border: Border(
          top: BorderSide(color: Colors.white.withValues(alpha: 0.14)),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Compact header: scrollable controls (Play/Pause, BPM, notes, Strips, ♯/♭, Hand) + pinned Close
          Material(
            color: Colors.transparent,
            child: SizedBox(
            height: 32,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (canPlayScore) ...[
                            _HeaderIconPill(
                              tooltip: widget.isScorePlaying
                                  ? 'Pause Playback'
                                  : 'Play',
                              active: widget.isScorePlaying,
                              activeColor: AppColors.accentGreen,
                              icon: widget.isScorePlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              label: widget.playbackButtonLabel ??
                                  (widget.isScorePlaying ? '${widget.playbackBpm}' : 'Play'),
                              onTap: widget.onToggleScorePlayback!,
                            ),
                            if (widget.showBpmControls &&
                                widget.onChangePlaybackBpm != null) ...[
                              const SizedBox(width: 2),
                              InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: () => widget.onChangePlaybackBpm!(widget.playbackBpm - 10),
                                child: const Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 3, vertical: 4),
                                  child: Icon(Icons.remove_rounded, size: 14, color: Colors.white70),
                                ),
                              ),
                              if (!widget.isScorePlaying && widget.playbackButtonLabel == null)
                                Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 2),
                                  child: Text(
                                    '${widget.playbackBpm}',
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: () => widget.onChangePlaybackBpm!(widget.playbackBpm + 10),
                                child: const Padding(
                                  padding: EdgeInsets.symmetric(horizontal: 3, vertical: 4),
                                  child: Icon(Icons.add_rounded, size: 14, color: Colors.white70),
                                ),
                              ),
                            ],
                            const SizedBox(width: 5),
                          ] else ...[
                            const Icon(Icons.piano_rounded, size: 14, color: Colors.white70),
                            const SizedBox(width: 5),
                          ],
                          if (sortedExpected.isEmpty)
                            Text(
                              'Piano',
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.65),
                                fontSize: 11,
                                fontWeight: FontWeight.w500,
                              ),
                            )
                          else
                            for (final m in sortedExpected.take(6)) ...[
                              _NoteBadge(
                                label: MiniPianoStrip.midiToDisplayName(
                                  m,
                                  preferFlats: widget.preferFlats,
                                ),
                                color: MiniPianoStrip.colorForMidi(
                                  m,
                                  widget.colorScheme,
                                  event: ev,
                                  preferFlats: widget.preferFlats,
                                ),
                                isRightHand: ev?.rightHandMidiNotes.contains(m) ?? false,
                                isLeftHand: ev?.leftHandMidiNotes.contains(m) ?? false,
                              ),
                              const SizedBox(width: 4),
                            ],
                          const SizedBox(width: 4),
                          _HeaderIconPill(
                            tooltip: 'Synthesia Note Strips',
                            active: widget.showNoteStrips,
                            activeColor: AppColors.accentCyan,
                            icon: Icons.waterfall_chart_rounded,
                            label: 'Strips',
                            onTap: () => widget.onToggleNoteStrips(!widget.showNoteStrips),
                          ),
                          const SizedBox(width: 4),
                          InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: widget.onToggleSharpFlat,
                            child: Tooltip(
                              message: widget.preferFlats
                                  ? 'Black keys colored as Flats (♭) — tap to switch'
                                  : 'Black keys colored as Sharps (♯) — tap to switch',
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.10),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: Colors.white.withValues(alpha: 0.22)),
                                ),
                                child: Text(
                                  widget.preferFlats ? '♭' : '♯',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: () => widget.onCycleHandMode(widget.handMode.next),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: widget.handMode == HandIsolationMode.both
                                    ? Colors.white.withValues(alpha: 0.10)
                                    : AppColors.accentCyan.withValues(alpha: 0.22),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: widget.handMode == HandIsolationMode.both
                                      ? Colors.white.withValues(alpha: 0.22)
                                      : AppColors.accentCyan,
                                ),
                              ),
                              child: Text(
                                widget.handMode.shortLabel,
                                style: TextStyle(
                                  color: widget.handMode == HandIsolationMode.both
                                      ? Colors.white70
                                      : AppColors.accentCyan,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (widget.showNoteStrips && widget.onToggleFullScreen != null) ...[
                    const SizedBox(width: 4),
                    _HeaderIconPill(
                      tooltip: widget.isFullScreen
                          ? 'Exit Full-Screen Strips'
                          : 'Full-Screen Strips',
                      active: widget.isFullScreen,
                      activeColor: AppColors.accentCyan,
                      icon: widget.isFullScreen
                          ? Icons.close_fullscreen_rounded
                          : Icons.open_in_full_rounded,
                      label: widget.isFullScreen ? 'Exit' : 'Full',
                      onTap: widget.onToggleFullScreen!,
                    ),
                  ],
                  const SizedBox(width: 2),
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: widget.onClose,
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close_rounded, size: 15, color: Colors.white70),
                    ),
                  ),
                ],
              ),
            ),
          ),
          ),

          // Optional audio scrubber in Full-Screen MP3 Strips mode
          if (widget.isFullScreen && widget.audioDurationMs > 0 && widget.onAudioSeek != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: SizedBox(
                height: 24,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.5,
                    activeTrackColor: AppColors.accentCyan,
                    inactiveTrackColor: Colors.white24,
                    thumbColor: AppColors.accentCyan,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5.5),
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
                  ),
                  child: Slider(
                    value: (_scrubAudioMs ?? widget.audioPositionMs.toDouble())
                        .clamp(0.0, widget.audioDurationMs.toDouble()),
                    min: 0,
                    max: widget.audioDurationMs.toDouble(),
                    onChanged: (v) => setState(() => _scrubAudioMs = v),
                    onChangeEnd: (v) {
                      setState(() => _scrubAudioMs = null);
                      widget.onAudioSeek!(v.round());
                    },
                  ),
                ),
              ),
            ),

          // Synchronized scrollable Synthesia color-strip waterfall + 88-key color-coded keyboard
          if (widget.isFullScreen)
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final maxH = constraints.maxHeight;
                  final pianoH = widget.showNoteStrips
                      ? math.min(_pianoHeight, maxH * 0.55)
                      : math.min(_pianoHeight, maxH);
                  final waterfallH = math.max(0.0, maxH - pianoH);
                  return SingleChildScrollView(
                    controller: _scrollController,
                    scrollDirection: Axis.horizontal,
                    physics: const ClampingScrollPhysics(),
                    child: Column(
                      mainAxisSize: MainAxisSize.max,
                      children: [
                        if (widget.showNoteStrips && waterfallH > 0)
                          SizedBox(
                            height: waterfallH,
                            width: totalWidth,
                            child: CustomPaint(
                              size: Size(totalWidth, waterfallH),
                              painter: _SynthesiaWaterfallPainter(
                                whiteMidis: _whiteMidis,
                                midiToWhiteIndex: _midiToWhiteIndex,
                                whiteKeyWidth: _whiteKeyWidth,
                                colorScheme: widget.colorScheme,
                                timeline: widget.timeline,
                                activeEventIndex: widget.activeEvent?.index ?? 0,
                                fractionalEventIndex: widget.fractionalEventIndex,
                                eventStartBeats: widget.eventStartBeats,
                                eventDurationBeats: widget.eventDurationBeats,
                                currentBeatPos: widget.currentBeatPos,
                                lookAheadUnits: widget.lookAheadUnits,
                                preferFlats: widget.preferFlats,
                              ),
                            ),
                          ),
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapDown: widget.onKeyTap != null
                              ? (details) {
                                  final midi = _hitTestKey(details.localPosition, pianoH);
                                  if (midi != null) widget.onKeyTap!(midi);
                                }
                              : null,
                          child: SizedBox(
                            height: pianoH,
                            width: totalWidth,
                            child: CustomPaint(
                              size: Size(totalWidth, pianoH),
                              painter: _MiniPianoPainter(
                                whiteMidis: _whiteMidis,
                                whiteKeyWidth: _whiteKeyWidth,
                                colorScheme: widget.colorScheme,
                                activeEvent: ev,
                                playedMidiNotes: widget.playedMidiNotes,
                                preferFlats: widget.preferFlats,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            )
          else
            SingleChildScrollView(
              controller: _scrollController,
              scrollDirection: Axis.horizontal,
              physics: const ClampingScrollPhysics(),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.showNoteStrips)
                    SizedBox(
                      height: _compactWaterfallHeight,
                      width: totalWidth,
                      child: CustomPaint(
                        size: Size(totalWidth, _compactWaterfallHeight),
                        painter: _SynthesiaWaterfallPainter(
                          whiteMidis: _whiteMidis,
                          midiToWhiteIndex: _midiToWhiteIndex,
                          whiteKeyWidth: _whiteKeyWidth,
                          colorScheme: widget.colorScheme,
                          timeline: widget.timeline,
                          activeEventIndex: widget.activeEvent?.index ?? 0,
                          fractionalEventIndex: widget.fractionalEventIndex,
                          eventStartBeats: widget.eventStartBeats,
                          eventDurationBeats: widget.eventDurationBeats,
                          currentBeatPos: widget.currentBeatPos,
                          lookAheadUnits: widget.lookAheadUnits,
                          preferFlats: widget.preferFlats,
                        ),
                      ),
                    ),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: widget.onKeyTap != null
                        ? (details) {
                            final midi = _hitTestKey(details.localPosition, _pianoHeight);
                            if (midi != null) widget.onKeyTap!(midi);
                          }
                        : null,
                    child: SizedBox(
                      height: _pianoHeight,
                      width: totalWidth,
                      child: CustomPaint(
                        size: Size(totalWidth, _pianoHeight),
                        painter: _MiniPianoPainter(
                          whiteMidis: _whiteMidis,
                          whiteKeyWidth: _whiteKeyWidth,
                          colorScheme: widget.colorScheme,
                          activeEvent: ev,
                          playedMidiNotes: widget.playedMidiNotes,
                          preferFlats: widget.preferFlats,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _HeaderIconPill extends StatelessWidget {
  final String tooltip;
  final bool active;
  final Color activeColor;
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _HeaderIconPill({
    required this.tooltip,
    required this.active,
    required this.activeColor,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: active
                ? activeColor.withValues(alpha: 0.22)
                : Colors.white.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: active ? activeColor : Colors.white.withValues(alpha: 0.22),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: active ? activeColor : Colors.white70),
              const SizedBox(width: 3),
              Text(
                label,
                style: TextStyle(
                  color: active ? activeColor : Colors.white,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NoteBadge extends StatelessWidget {
  final String label;
  final Color color;
  final bool isRightHand;
  final bool isLeftHand;

  const _NoteBadge({
    required this.label,
    required this.color,
    required this.isRightHand,
    required this.isLeftHand,
  });

  @override
  Widget build(BuildContext context) {
    final textColor = color.computeLuminance() > 0.58 ? Colors.black : Colors.white;
    final handSuffix = (isRightHand && !isLeftHand)
        ? ' R'
        : (isLeftHand && !isRightHand)
            ? ' L'
            : '';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '$label$handSuffix',
        style: TextStyle(
          color: textColor,
          fontSize: 10,
          fontWeight: FontWeight.w700,
          height: 1.15,
        ),
      ),
    );
  }
}

/// Synthesia-style falling color note strips aligned pixel-for-pixel above the 88 piano keys.
class _SynthesiaWaterfallPainter extends CustomPainter {
  static final Map<(String, int), TextPainter> _labelCache = {};
  static final Paint _bgPaint = Paint()..color = const Color(0xFF0E1118);
  static final Paint _octaveLinePaint = Paint()
    ..color = Colors.white.withValues(alpha: 0.14)
    ..strokeWidth = 1.0;
  static final Paint _keyLinePaint = Paint()
    ..color = Colors.white.withValues(alpha: 0.045)
    ..strokeWidth = 0.8;
  static final Paint _beatLinePaint = Paint()
    ..color = Colors.white.withValues(alpha: 0.07)
    ..strokeWidth = 0.8;
  static final Paint _hitLinePaint = Paint()
    ..color = AppColors.accentCyan.withValues(alpha: 0.55)
    ..strokeWidth = 1.6;
  static final Paint _strokeHittingPaint = Paint()
    ..color = Colors.white.withValues(alpha: 0.80)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.3;
  static final Paint _strokeIdlePaint = Paint()
    ..color = Colors.white.withValues(alpha: 0.30)
    ..style = PaintingStyle.stroke
    ..strokeWidth = 0.8;

  static TextPainter _cachedLabel(String label, Color textColor) {
    final key = (label, textColor.toARGB32());
    final cached = _labelCache[key];
    if (cached != null) return cached;
    if (_labelCache.length >= 64) {
      final firstKey = _labelCache.keys.first;
      _labelCache.remove(firstKey)?.dispose();
    }
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          color: textColor,
          fontSize: 8.5,
          fontWeight: FontWeight.w800,
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    _labelCache[key] = tp;
    return tp;
  }

  final List<int> whiteMidis;
  final Map<int, int> midiToWhiteIndex;
  final double whiteKeyWidth;
  final ColorSchemePreset colorScheme;
  final List<ScoreBeatEvent> timeline;
  final int activeEventIndex;
  final double? fractionalEventIndex;
  final List<double> eventStartBeats;
  final List<double> eventDurationBeats;
  final double? currentBeatPos;
  final double lookAheadUnits;
  final bool preferFlats;

  _SynthesiaWaterfallPainter({
    required this.whiteMidis,
    required this.midiToWhiteIndex,
    required this.whiteKeyWidth,
    required this.colorScheme,
    required this.timeline,
    required this.activeEventIndex,
    required this.fractionalEventIndex,
    required this.eventStartBeats,
    required this.eventDurationBeats,
    required this.currentBeatPos,
    required this.lookAheadUnits,
    required this.preferFlats,
  });

  (double x, double w) _keyLaneRect(int midi) {
    final whiteIdx = midiToWhiteIndex[midi] ?? 0;
    if (MiniPianoStrip.isBlackKey(midi)) {
      final blackW = whiteKeyWidth * 0.62;
      final bx = (whiteIdx + 1) * whiteKeyWidth - blackW * 0.5;
      return (bx + 1.0, math.max(6.0, blackW - 2.0));
    }
    return (whiteIdx * whiteKeyWidth + 2.0, math.max(8.0, whiteKeyWidth - 4.0));
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    // Dark concert highway background
    canvas.drawRect(Offset.zero & size, _bgPaint);

    // Subtle vertical lane lines & octave markers at C
    for (var i = 0; i < whiteMidis.length; i++) {
      final x = i * whiteKeyWidth;
      final pc = ((whiteMidis[i] % 12) + 12) % 12;
      canvas.drawLine(
        Offset(x, 0),
        Offset(x, size.height),
        pc == 0 ? _octaveLinePaint : _keyLinePaint,
      );
    }

    // Horizontal beat/time gridlines
    final lookAhead = math.max(1.0, lookAheadUnits);
    for (var b = 1; b < lookAhead.floor(); b++) {
      final y = size.height * (1.0 - b / lookAhead);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), _beatLinePaint);
    }

    if (timeline.isEmpty) return;

    final hasBeatSchedule = eventStartBeats.length == timeline.length &&
        eventDurationBeats.length == timeline.length &&
        currentBeatPos != null;

    final baseIdx = (fractionalEventIndex?.floor() ?? activeEventIndex)
        .clamp(0, timeline.length - 1);
    final refFrac = fractionalEventIndex ?? activeEventIndex.toDouble();
    final refBeat = hasBeatSchedule ? currentBeatPos! : refFrac;

    final startScan = math.max(0, baseIdx - 3);
    final endScan = math.min(timeline.length - 1, baseIdx + 64);
    final fillPaint = Paint();

    for (var i = startScan; i <= endScan; i++) {
      final ev = timeline[i];
      if (ev.midiNotes.isEmpty) continue;

      final evStart = hasBeatSchedule ? eventStartBeats[i] : i.toDouble();
      final evDur = hasBeatSchedule ? eventDurationBeats[i] : 0.85;
      final dtStart = evStart - refBeat;
      final dtEnd = dtStart + evDur;

      if (dtEnd < -0.15) continue;
      if (dtStart > lookAhead) break;

      final bottomY = (size.height * (1.0 - dtStart / lookAhead))
          .clamp(0.0, size.height);
      final rawTopY = size.height * (1.0 - dtEnd / lookAhead);
      final topY = math.min(bottomY - 6.0, rawTopY).clamp(0.0, size.height);
      final barH = bottomY - topY;
      if (barH < 2.0) continue;

      final isHitting = dtStart <= 0.12 && dtEnd >= -0.05;

      for (final midi in ev.midiNotes) {
        if (midi < MiniPianoStrip.minMidi || midi > MiniPianoStrip.maxMidi) continue;
        final (laneX, laneW) = _keyLaneRect(midi);
        final color = MiniPianoStrip.colorForMidi(
          midi,
          colorScheme,
          event: ev,
          preferFlats: preferFlats,
        );
        final rect = Rect.fromLTWH(laneX, topY, laneW, barH);
        final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(4.0));

        // Subtle glow when note strip reaches the piano keys
        if (isHitting) {
          fillPaint.color = color.withValues(alpha: 0.45);
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect.inflate(1.5), const Radius.circular(5.0)),
            fillPaint,
          );
        }

        fillPaint.color = color.withValues(alpha: isHitting ? 0.98 : 0.86);
        canvas.drawRRect(rrect, fillPaint);
        canvas.drawRRect(
          rrect,
          isHitting ? _strokeHittingPaint : _strokeIdlePaint,
        );

        // Label inside wider/taller strips
        if (barH >= 13.0 && laneW >= 14.0) {
          final textColor = color.computeLuminance() > 0.56
              ? const Color(0xFF101318)
              : Colors.white;
          final tp = _cachedLabel(
            MiniPianoStrip.pitchClassLabel(midi, preferFlats: preferFlats),
            textColor,
          );
          if (tp.width <= laneW - 2.0) {
            tp.paint(
              canvas,
              Offset(
                laneX + (laneW - tp.width) * 0.5,
                bottomY - math.min(barH * 0.5 + tp.height * 0.5, tp.height + 3.0),
              ),
            );
          }
        }
      }
    }

    // Crisp hit-line along the piano key boundary
    canvas.drawLine(
      Offset(0, size.height - 1.0),
      Offset(size.width, size.height - 1.0),
      _hitLinePaint,
    );
  }

  @override
  bool shouldRepaint(covariant _SynthesiaWaterfallPainter oldDelegate) {
    return oldDelegate.colorScheme != colorScheme ||
        oldDelegate.timeline != timeline ||
        oldDelegate.activeEventIndex != activeEventIndex ||
        oldDelegate.fractionalEventIndex != fractionalEventIndex ||
        oldDelegate.currentBeatPos != currentBeatPos ||
        oldDelegate.lookAheadUnits != lookAheadUnits ||
        oldDelegate.preferFlats != preferFlats;
  }
}

class _MiniPianoPainter extends CustomPainter {
  static final Map<(String, bool, bool), TextPainter> _keyLabelCache = {};

  static TextPainter _cachedKeyLabel(String label, bool isExpected, bool useDarkText) {
    final key = (label, isExpected, useDarkText);
    final cached = _keyLabelCache[key];
    if (cached != null) return cached;
    if (_keyLabelCache.length >= 64) {
      final firstKey = _keyLabelCache.keys.first;
      _keyLabelCache.remove(firstKey)?.dispose();
    }
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          color: useDarkText ? const Color(0xFF141820) : Colors.white,
          fontSize: isExpected ? 9.5 : 8.5,
          fontWeight: isExpected ? FontWeight.w800 : FontWeight.w600,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    _keyLabelCache[key] = tp;
    return tp;
  }

  final List<int> whiteMidis;
  final double whiteKeyWidth;
  final ColorSchemePreset colorScheme;
  final ScoreBeatEvent? activeEvent;
  final Set<int> playedMidiNotes;
  final bool preferFlats;

  _MiniPianoPainter({
    required this.whiteMidis,
    required this.whiteKeyWidth,
    required this.colorScheme,
    required this.activeEvent,
    required this.playedMidiNotes,
    required this.preferFlats,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final expected = activeEvent?.midiNotes ?? const <int>{};
    final rh = activeEvent?.rightHandMidiNotes ?? const <int>{};
    final lh = activeEvent?.leftHandMidiNotes ?? const <int>{};

    final whiteFill = Paint()..color = const Color(0xFFF6F7F9);
    final whiteBorder = Paint()
      ..color = const Color(0xFF2B313C)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.85;
    final playedRing = Paint()
      ..color = AppColors.accentCyan
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4;

    // 1. Draw white keys
    for (var i = 0; i < whiteMidis.length; i++) {
      final midi = whiteMidis[i];
      final x = i * whiteKeyWidth;
      final rect = Rect.fromLTWH(x, 0, whiteKeyWidth, size.height);
      final keyColor = MiniPianoStrip.colorForMidi(
        midi,
        colorScheme,
        event: activeEvent,
        preferFlats: preferFlats,
      );
      final isExpected = expected.contains(midi);
      final isPlayed = playedMidiNotes.contains(midi);

      if (isExpected) {
        canvas.drawRect(rect, Paint()..color = keyColor.withValues(alpha: 0.90));
      } else if (isPlayed) {
        canvas.drawRect(rect, Paint()..color = AppColors.accentCyan.withValues(alpha: 0.35));
      } else {
        canvas.drawRect(rect, whiteFill);
        canvas.drawRect(
          Rect.fromLTWH(x + 1.5, size.height - 7.5, whiteKeyWidth - 3.0, 5.5),
          Paint()..color = keyColor.withValues(alpha: 0.84),
        );
      }
      canvas.drawRect(rect, whiteBorder);

      if (isPlayed) {
        canvas.drawRect(rect.deflate(1.5), playedRing);
      }

      final pc = ((midi % 12) + 12) % 12;
      if (isExpected || pc == 0) {
        final label = pc == 0 && !isExpected
            ? 'C${(midi ~/ 12) - 1}'
            : MiniPianoStrip.pitchClassLabel(midi, preferFlats: preferFlats);
        final useDarkText = isExpected ? keyColor.computeLuminance() > 0.52 : true;
        final tp = _cachedKeyLabel(label, isExpected, useDarkText);
        tp.paint(
          canvas,
          Offset(
            x + (whiteKeyWidth - tp.width) * 0.5,
            size.height - (isExpected ? 18.0 : 20.0),
          ),
        );
      }

      if (isExpected && (rh.contains(midi) != lh.contains(midi))) {
        final isRh = rh.contains(midi);
        canvas.drawCircle(
          Offset(x + whiteKeyWidth * 0.5, size.height - 5.0),
          2.6,
          Paint()..color = isRh ? Colors.white : const Color(0xFF11151E),
        );
      }
    }

    // 2. Draw black keys on top — colored according to piece's sharps vs flats
    final blackW = whiteKeyWidth * 0.62;
    final blackH = size.height * 0.58;
    final blackBorder = Paint()
      ..color = const Color(0xFF0A0D12)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.9;

    for (var i = 0; i < whiteMidis.length; i++) {
      final whiteMidi = whiteMidis[i];
      final blackMidi = whiteMidi + 1;
      if (blackMidi > MiniPianoStrip.maxMidi || !MiniPianoStrip.isBlackKey(blackMidi)) continue;

      final x = (i + 1) * whiteKeyWidth - blackW * 0.5;
      final rrect = RRect.fromLTRBAndCorners(
        x,
        0,
        x + blackW,
        blackH,
        bottomLeft: const Radius.circular(3.0),
        bottomRight: const Radius.circular(3.0),
      );
      final keyColor = MiniPianoStrip.colorForMidi(
        blackMidi,
        colorScheme,
        event: activeEvent,
        preferFlats: preferFlats,
      );
      final isExpected = expected.contains(blackMidi);
      final isPlayed = playedMidiNotes.contains(blackMidi);

      if (isExpected) {
        canvas.drawRRect(rrect, Paint()..color = keyColor);
      } else if (isPlayed) {
        canvas.drawRRect(rrect, Paint()..color = AppColors.accentCyan);
      } else {
        // Darkened base + unmistakable sharp/flat CheatMusic color tint strip so black keys
        // visibly reflect whether the current piece uses sharps or flats!
        final tintedDark = Color.lerp(const Color(0xFF151922), keyColor, 0.28)!;
        canvas.drawRRect(rrect, Paint()..color = tintedDark);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(x + 2.0, blackH - 11.0, blackW - 4.0, 8.5),
            const Radius.circular(1.8),
          ),
          Paint()..color = keyColor.withValues(alpha: 0.92),
        );
      }
      canvas.drawRRect(rrect, isPlayed ? playedRing : blackBorder);
    }
  }

  @override
  bool shouldRepaint(covariant _MiniPianoPainter oldDelegate) {
    return oldDelegate.colorScheme != colorScheme ||
        oldDelegate.activeEvent != activeEvent ||
        !setEquals(oldDelegate.playedMidiNotes, playedMidiNotes) ||
        oldDelegate.preferFlats != preferFlats ||
        oldDelegate.whiteKeyWidth != whiteKeyWidth;
  }
}
