import 'package:material_ui/material_ui.dart';

import '../services/metronome_service.dart';
import '../services/settings_service.dart';
import '../theme/app_colors.dart';

/// Compact floating pill shown in the reader while the metronome is running.
class MetronomeFloatingPill extends StatelessWidget {
  final MetronomeService metronome;
  final VoidCallback onOpenControls;
  final VoidCallback onTogglePlay;

  const MetronomeFloatingPill({
    super.key,
    required this.metronome,
    required this.onOpenControls,
    required this.onTogglePlay,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: metronome,
      builder: (context, _) {
        final running = metronome.isRunning;
        final beat = metronome.currentBeat;
        final beats = metronome.beatsPerMeasure;
        return Material(
          color: Colors.transparent,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: AppColors.overlayPillStrong,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: running
                    ? AppColors.accentCyan.withValues(alpha: 0.75)
                    : Colors.white.withValues(alpha: 0.25),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: onTogglePlay,
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: Icon(
                      running ? Icons.stop_rounded : Icons.play_arrow_rounded,
                      size: 16,
                      color: running ? AppColors.accentAmber : AppColors.accentCyan,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: onOpenControls,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${metronome.bpm}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: 6),
                      for (var i = 0; i < beats.clamp(1, 6); i++) ...[
                        Container(
                          width: i == 0 && metronome.accentFirst ? 7.5 : 6.0,
                          height: i == 0 && metronome.accentFirst ? 7.5 : 6.0,
                          margin: const EdgeInsets.symmetric(horizontal: 1.5),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: running && beat == i
                                ? (i == 0 && metronome.accentFirst
                                    ? AppColors.accentAmber
                                    : AppColors.accentCyan)
                                : Colors.white.withValues(alpha: 0.28),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Modal bottom sheet with full metronome controls (BPM, Tap Tempo, Time Signature, Sound & Volume).
class MetronomeControlSheet extends StatelessWidget {
  final MetronomeService metronome;
  final AppSettings settings;

  const MetronomeControlSheet({
    super.key,
    required this.metronome,
    required this.settings,
  });

  static const List<int> _presetBeats = [2, 3, 4, 5, 6];

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: metronome,
      builder: (context, _) {
        final theme = Theme.of(context);
        final running = metronome.isRunning;
        final beat = metronome.currentBeat;
        final beats = metronome.beatsPerMeasure;

        Future<void> setBpm(int bpm) async {
          final clamped = bpm.clamp(MetronomeService.minBpm, MetronomeService.maxBpm);
          await metronome.setBpm(clamped);
          await settings.setMetronomeBpm(clamped);
        }

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * 0.85,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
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
                      const Icon(Icons.timer_outlined, size: 22),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Metronome',
                          style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      FilledButton.icon(
                        onPressed: () => metronome.toggle(),
                        icon: Icon(running ? Icons.stop_rounded : Icons.play_arrow_rounded),
                        label: Text(running ? 'Stop' : 'Start'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // Visual Beat Pulse Indicator
                  Center(
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        for (var i = 0; i < beats; i++)
                          AnimatedContainer(
                            duration: const Duration(milliseconds: 75),
                            width: (i == 0 && metronome.accentFirst) ? 20 : 16,
                            height: (i == 0 && metronome.accentFirst) ? 20 : 16,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: running && beat == i
                                  ? (i == 0 && metronome.accentFirst
                                      ? AppColors.accentAmber
                                      : AppColors.accentCyan)
                                  : theme.colorScheme.surfaceContainerHighest,
                              border: Border.all(
                                color: running && beat == i
                                    ? Colors.white
                                    : theme.colorScheme.outlineVariant,
                                width: 1.5,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),

                  // BPM readout + quick nudge + Tap Tempo
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${metronome.bpm} BPM',
                              style: theme.textTheme.headlineSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              _tempoMarking(metronome.bpm),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          final next = await metronome.recordTapTempo();
                          if (next != null) {
                            await settings.setMetronomeBpm(next);
                          }
                        },
                        icon: const Icon(Icons.touch_app_rounded, size: 17),
                        label: const Text('Tap Tempo'),
                      ),
                    ],
                  ),
                  Slider(
                    value: metronome.bpm.toDouble(),
                    min: MetronomeService.minBpm.toDouble(),
                    max: MetronomeService.maxBpm.toDouble(),
                    divisions: MetronomeService.maxBpm - MetronomeService.minBpm,
                    label: '${metronome.bpm} BPM',
                    onChanged: (v) {
                      final clamped =
                          v.round().clamp(MetronomeService.minBpm, MetronomeService.maxBpm);
                      metronome.setBpm(clamped);
                    },
                    onChangeEnd: (v) {
                      final clamped =
                          v.round().clamp(MetronomeService.minBpm, MetronomeService.maxBpm);
                      settings.setMetronomeBpm(clamped);
                    },
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final delta in const [-10, -5, -1, 1, 5, 10])
                        ActionChip(
                          label: Text(delta > 0 ? '+$delta' : '$delta'),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => setBpm(metronome.bpm + delta),
                        ),
                    ],
                  ),
                  const Divider(height: 24),

                  // Beats per measure
                  Text(
                    'Beats per Measure',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final b in _presetBeats)
                        ChoiceChip(
                          label: Text('$b / 4'),
                          selected: beats == b,
                          onSelected: (_) async {
                            await metronome.setBeatsPerMeasure(b);
                            await settings.setMetronomeBeatsPerMeasure(b);
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Accent Beat 1'),
                    subtitle: const Text('Higher pitch click on the downbeat'),
                    value: metronome.accentFirst,
                    onChanged: (v) async {
                      await metronome.setAccentFirst(v);
                      await settings.setMetronomeAccentFirst(v);
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Audio Click'),
                    subtitle: const Text('Toggle off for silent visual beat indicator only'),
                    value: metronome.soundEnabled,
                    onChanged: (v) async {
                      await metronome.setSoundEnabled(v);
                      await settings.setMetronomeSoundEnabled(v);
                    },
                  ),
                  if (metronome.soundEnabled) ...[
                    Row(
                      children: [
                        const Icon(Icons.volume_up_rounded, size: 18),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Slider(
                            value: metronome.volume,
                            min: 0.0,
                            max: 1.0,
                            divisions: 20,
                            label: '${(metronome.volume * 100).round()}%',
                            onChanged: (v) => metronome.setVolume(v),
                            onChangeEnd: (v) => settings.setMetronomeVolume(v),
                          ),
                        ),
                        SizedBox(
                          width: 40,
                          child: Text(
                            '${(metronome.volume * 100).round()}%',
                            textAlign: TextAlign.right,
                            style: theme.textTheme.labelMedium,
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  static String _tempoMarking(int bpm) {
    if (bpm < 50) return 'Largo';
    if (bpm < 66) return 'Adagio';
    if (bpm < 76) return 'Andante';
    if (bpm < 108) return 'Moderato';
    if (bpm < 132) return 'Allegro';
    if (bpm < 168) return 'Vivace';
    return 'Presto';
  }
}
