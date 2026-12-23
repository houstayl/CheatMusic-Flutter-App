# Mic Follow Synthetic Sight-Reading Benchmark

Offline test generator and automated benchmark harness for CheatMusic's live Mic Follow pipeline ([`MidiNoteDetector`](../../lib/services/music_follow_service.dart) + [`SequenceScoreFollower`](../../lib/services/music_follow_service.dart)).

Generates realistic acoustic-piano recordings (via FluidSynth + GM SoundFont + room reverb + phone-mic EQ + ambient noise + mechanical thumps) with millisecond-accurate ground truth across 8 realistic sight-reading scenarios per piece:

1. `01_clean_steady` — steady sight-reading with human timing/velocity jitter & mild room reverb
2. `02_fumble_pause` — 3 stumbles (1–2s pauses + 2–5 wrong-note hunting attempts + retries) to test cursor hold stability
3. `03_bar_repeat_retry` — repeating tricky 6-beat passages to test short backward catch-up & repeated-bar immunity
4. `04_rolled_pedal_wash` — rolled/arpeggiated two-hand chords (55–145 ms spread) + heavy sustain pedal (CC64) wash
5. `05_dropped_fast_notes` — brisk tempo (1.35×) with ~18% omitted events & partial chords
6. `06_intentional_jumps` — deliberate on-screen forward skip (+10..12 beats) and backward skip (-10..11 beats)
7. `07_noisy_phone_mic` — heavy phone-mic bass roll-off (<175 Hz), strong room reverb, room noise, 20 broadband thumps + 2 fumbles
8. `08_single_hand` — right-hand-only first half, left-hand-only second half

## Prerequisites

```bash
sudo apt-get install fluidsynth fluid-soundfont-gm python3-numpy python3-scipy
```

## Quick Start

### 1. Export exact score timelines from `.cmusic` files

```bash
CMUSIC_DIR=/path/to/cmusic_folder \
OUT_DIR=/tmp/mic_bench/timelines \
  flutter test tool/mic_follow_benchmark/export_timelines_test.dart
```

### 2. Generate synthetic sight-reading WAVs (or MP3s with `--mp3`) + ground truth

Supports `.timeline.json` exported from `.cmusic` and/or MusicXML (`.xml`, `.musicxml`, `.mxl`):

```bash
/usr/bin/python3 tool/mic_follow_benchmark/generate_scenarios.py \
  --timelines-dir /tmp/mic_bench/timelines \
  --out-dir /tmp/mic_bench/scenarios \
  --max-events 80
```

To also include MusicXML scores:

```bash
/usr/bin/python3 tool/mic_follow_benchmark/generate_scenarios.py \
  --timelines-dir /tmp/mic_bench/timelines \
  --musicxml-dir /path/to/musicxml_folder \
  --out-dir /tmp/mic_bench/scenarios \
  --mp3
```

### 3. Paired MusicXML (`.mxl`) → `.cmusic` Concert-Accurate Benchmark (Recommended)

When you have matching `.mxl` / `.musicxml` and `.cmusic` files for the same scores, use [`generate_paired_mxl_scenarios.py`](generate_paired_mxl_scenarios.py) to synthesize audio with true MusicXML tempo maps, ties, dynamics, grace notes, arpeggios, written sustain pedal markings, and Staff 1 / Staff 2 hands-separate voices, aligned offline against the `.cmusic` score timelines:

```bash
/usr/bin/python3 tool/mic_follow_benchmark/generate_paired_mxl_scenarios.py \
  --mxl-dir /path/to/mxl_folder \
  --timelines-dir /tmp/mic_bench/timelines \
  --out-dir /tmp/mic_bench/paired_scenarios \
  --max-measures 28
```

### 4. Run the automated Mic Follow benchmark

```bash
SCENARIOS_DIR=/tmp/mic_bench/paired_scenarios \
  flutter test tool/mic_follow_benchmark/run_benchmark_test.dart
```

Optional filter for debugging one composer or scenario:

```bash
SCENARIOS_DIR=/tmp/mic_bench/paired_scenarios \
SCENARIO_FILTER=02_mxl_sightread_fumbles \
  flutter test tool/mic_follow_benchmark/run_benchmark_test.dart
```
