#!/usr/bin/python3
"""
Synthetic Sight-Reading Audio & Ground-Truth Generator for CheatMusic Mic Follow.

Generates realistic acoustic-piano WAV (and optional MP3) sight-reading sessions
with millisecond-accurate ground truth from:
  1. `.timeline.json` files exported from `.cmusic` scores via
     `tool/mic_follow_benchmark/export_timelines_test.dart`
  2. MusicXML files (`.xml`, `.musicxml`, `.mxl`)

Requires:
  - fluidsynth + SoundFont (e.g. /usr/share/sounds/sf2/FluidR3_GM.sf2)
  - Python 3 with numpy and scipy (system /usr/bin/python3 on Ubuntu)
  - Optional: ffmpeg (only if --mp3 is passed)
"""

import argparse
import concurrent.futures
import hashlib
import json
import math
import os
import random
import struct
import subprocess
import sys
import tempfile
import wave
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import numpy as np
from scipy import signal

SAMPLE_RATE = 22050
DEFAULT_SOUNDFONT = "/usr/share/sounds/sf2/FluidR3_GM.sf2"

SCENARIOS = [
    "01_clean_steady",
    "02_fumble_pause",
    "03_bar_repeat_retry",
    "04_rolled_pedal_wash",
    "05_dropped_fast_notes",
    "06_intentional_jumps",
    "07_noisy_phone_mic",
    "08_single_hand",
]


# ---------------------------------------------------------------------------
# Minimal Pure-Python Standard MIDI File (SMF Type 0) Writer
# ---------------------------------------------------------------------------

def _encode_vlq(value: int) -> bytes:
    value = max(0, int(value))
    out = [value & 0x7F]
    value >>= 7
    while value > 0:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.reverse()
    return bytes(out)


def write_midi_type0(
    path: Path,
    notes: List[Tuple[float, float, int, int]],
    pedal_events: Optional[List[Tuple[float, int]]] = None,
    program: int = 0,
) -> None:
    """
    Write a Type-0 Standard MIDI File.
      notes: list of (start_sec, end_sec, midi_pitch, velocity)
      pedal_events: list of (time_sec, cc64_value 0..127)
    """
    ticks_per_beat = 480
    # 120 BPM => 500,000 us/beat => 960 ticks/sec
    ticks_per_sec = 960.0

    # Events: (tick, priority, payload_bytes)
    # priority: 0 = meta/program, 1 = note_off, 2 = pedal, 3 = note_on
    raw_events: List[Tuple[int, int, bytes]] = [
        # Set Tempo 500,000 us/beat (120 BPM)
        (0, 0, b"\xFF\x51\x03\x07\xA1\x20"),
        # Program Change channel 0 -> Acoustic Grand Piano
        (0, 0, bytes([0xC0, program & 0x7F])),
    ]

    for start_s, end_s, pitch, vel in notes:
        p = max(21, min(108, int(pitch)))
        v = max(1, min(127, int(vel)))
        t0 = max(0, int(round(start_s * ticks_per_sec)))
        t1 = max(t0 + 24, int(round(end_s * ticks_per_sec)))
        raw_events.append((t0, 3, bytes([0x90, p, v])))
        raw_events.append((t1, 1, bytes([0x80, p, 0])))

    if pedal_events:
        for t_s, val in pedal_events:
            t = max(0, int(round(t_s * ticks_per_sec)))
            raw_events.append((t, 2, bytes([0xB0, 64, max(0, min(127, int(val)))])))

    raw_events.sort(key=lambda e: (e[0], e[1]))

    track_data = bytearray()
    last_tick = 0
    for tick, _prio, payload in raw_events:
        delta = max(0, tick - last_tick)
        track_data.extend(_encode_vlq(delta))
        track_data.extend(payload)
        last_tick = tick

    # End of Track meta event (with 0.6s tail for piano decay)
    track_data.extend(_encode_vlq(int(0.6 * ticks_per_sec)))
    track_data.extend(b"\xFF\x2F\x00")

    header = struct.pack(">4sIHHH", b"MThd", 6, 0, 1, ticks_per_beat)
    track = struct.pack(">4sI", b"MTrk", len(track_data)) + bytes(track_data)
    path.write_bytes(header + track)


# ---------------------------------------------------------------------------
# Optional MusicXML Parser -> Timeline JSON Schema
# ---------------------------------------------------------------------------

_STEP_TO_SEMITONE = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}


def parse_musicxml_to_timeline(xml_path: Path) -> Dict[str, Any]:
    """Parse an uncompressed .xml/.musicxml or compressed .mxl file into timeline dict."""
    if xml_path.suffix.lower() == ".mxl":
        with zipfile.ZipFile(xml_path, "r") as zf:
            xml_names = [
                n for n in zf.namelist()
                if n.lower().endswith(".xml") and not n.startswith("META-INF/")
            ]
            if not xml_names:
                raise ValueError(f"No XML score inside {xml_path}")
            root = ET.fromstring(zf.read(xml_names[0]))
    else:
        root = ET.parse(xml_path).getroot()

    # Collect (onset_beats_quantized, measure_idx) -> set of midi pitches
    # Supports multi-staff piano parts (backup/forward)
    onset_notes: Dict[Tuple[int, int], set] = {}
    onset_beat_in_meas: Dict[Tuple[int, int], float] = {}
    measure_lengths: Dict[int, float] = {}

    for part in root.findall(".//part"):
        divisions = 1.0
        for m_idx, measure in enumerate(part.findall("measure")):
            div_el = measure.find("./attributes/divisions")
            if div_el is not None and div_el.text:
                divisions = max(1.0, float(div_el.text))
            cursor = 0.0
            last_onset = 0.0
            max_cursor = 0.0
            for child in measure:
                tag = child.tag.split("}")[-1]
                if tag == "backup":
                    dur = float(child.findtext("duration", "0"))
                    cursor = max(0.0, cursor - dur / divisions)
                elif tag == "forward":
                    dur = float(child.findtext("duration", "0"))
                    cursor += dur / divisions
                    max_cursor = max(max_cursor, cursor)
                elif tag == "note":
                    is_grace = child.find("grace") is not None
                    is_rest = child.find("rest") is not None
                    is_chord = child.find("chord") is not None
                    dur = 0.0 if is_grace else float(child.findtext("duration", "0")) / divisions
                    onset = last_onset if is_chord else cursor
                    if not is_chord:
                        last_onset = cursor
                        cursor += dur
                        max_cursor = max(max_cursor, cursor)
                    if is_rest:
                        continue
                    # Skip tied continuations (only trigger note-on on tie start / untied)
                    ties = [t.attrib.get("type") for t in child.findall("tie")]
                    if "stop" in ties and "start" not in ties:
                        continue
                    pitch_el = child.find("pitch")
                    if pitch_el is None:
                        continue
                    step = pitch_el.findtext("step", "C").strip().upper()
                    octave = int(pitch_el.findtext("octave", "4"))
                    alter = int(round(float(pitch_el.findtext("alter", "0"))))
                    midi = (octave + 1) * 12 + _STEP_TO_SEMITONE.get(step, 0) + alter
                    midi = max(21, min(108, midi))
                    q_onset = int(round(onset * 24))  # 1/24 beat quantization
                    key = (m_idx, q_onset)
                    onset_notes.setdefault(key, set()).add(midi)
                    onset_beat_in_meas[key] = onset
            measure_lengths[m_idx] = max(measure_lengths.get(m_idx, 0.0), max_cursor, 1.0)

    keys = sorted(onset_notes.keys())
    events: List[Dict[str, Any]] = []
    for idx, key in enumerate(keys):
        m_idx, _ = key
        mids = sorted(onset_notes[key])
        pcs = sorted({m % 12 for m in mids})
        mlen = measure_lengths.get(m_idx, 4.0)
        frac = min(0.99, max(0.0, onset_beat_in_meas[key] / mlen))
        events.append({
            "index": idx,
            "segmentIndex": m_idx // 4,
            "pageIndex": m_idx // 24,
            "segmentFracX": ((m_idx % 4) + frac) / 4.0,
            "nativeX": float(idx * 25.0),
            "measureIndex": m_idx,
            "fracInMeasure": frac,
            "midiNotes": mids,
            "pitchClasses": pcs,
        })

    return {
        "pieceId": xml_path.stem,
        "sourceFile": xml_path.name,
        "pageCount": max(1, (len(measure_lengths) + 23) // 24),
        "segmentCount": max(1, (len(measure_lengths) + 3) // 4),
        "measureCount": len(measure_lengths),
        "eventCount": len(events),
        "events": events,
    }


# ---------------------------------------------------------------------------
# Realistic Duration Estimation from .cmusic Measure Engraving Geometry
# ---------------------------------------------------------------------------

def estimate_event_durations(events: List[Dict[str, Any]], base_measure_sec: float = 2.6) -> List[float]:
    """
    Estimate musical duration (in seconds) for each ScoreBeatEvent using its
    relative horizontal spacing within its engraved measure.
    """
    n = len(events)
    if n == 0:
        return []

    # Group event counts per measure to adapt measure pacing naturally
    meas_counts: Dict[int, int] = {}
    for ev in events:
        m = ev.get("measureIndex", -1)
        meas_counts[m] = meas_counts.get(m, 0) + 1

    valid_counts = [c for m, c in meas_counts.items() if m >= 0 and c > 0]
    median_per_meas = float(np.median(valid_counts)) if valid_counts else 6.0
    # Aim for comfortable sight-reading pace (~0.32s - 0.52s per average event)
    target_avg_ev = 0.44 if median_per_meas <= 6 else (0.36 if median_per_meas <= 10 else 0.30)
    meas_sec = max(1.8, min(4.2, median_per_meas * target_avg_ev))

    durs: List[float] = []
    for i, ev in enumerate(events):
        m_cur = ev.get("measureIndex", -1)
        f_cur = float(ev.get("fracInMeasure", 0.0))
        if m_cur >= 0:
            if i + 1 < n and events[i + 1].get("measureIndex", -1) == m_cur:
                df = max(0.04, float(events[i + 1].get("fracInMeasure", f_cur + 0.15)) - f_cur)
            else:
                df = max(0.08, 1.0 - f_cur)
            dur = df * meas_sec
        else:
            dur = target_avg_ev
        durs.append(max(0.20, min(1.15, dur)))
    return durs


# ---------------------------------------------------------------------------
# Acoustic Phone-Mic & Room Acoustics Degradation (numpy + scipy)
# ---------------------------------------------------------------------------

def _make_room_ir(rt60: float, sr: int, rng: np.random.Generator) -> np.ndarray:
    """Create a realistic synthetic living-room impulse response."""
    length = max(128, int(sr * min(1.0, rt60 * 1.1)))
    t = np.arange(length, dtype=np.float64) / sr
    decay = np.exp(-6.9078 * t / max(0.08, rt60))
    noise = rng.standard_normal(length)
    ir = noise * decay
    # Mild low-pass on reverb tail (walls absorb high frequencies faster)
    b, a = signal.butter(2, 3200.0 / (sr * 0.5), btype="low")
    ir = signal.lfilter(b, a, ir)
    # Direct path impulse + early reflections
    ir *= 0.16
    ir[0] = 1.0
    for delay_ms, gain in [(11, 0.22), (19, 0.15), (31, 0.10), (47, 0.07)]:
        idx = int(delay_ms * sr / 1000.0)
        if idx < length:
            ir[idx] += gain
    ir /= np.sqrt(np.sum(ir * ir)) + 1e-9
    return ir


def apply_acoustic_effects(
    audio: np.ndarray,
    sr: int,
    seed: int,
    reverb_wet: float = 0.18,
    rt60: float = 0.30,
    hpf_hz: float = 0.0,
    snr_db: Optional[float] = None,
    thump_count: int = 0,
) -> np.ndarray:
    """Apply room reverb, phone-mic EQ, ambient noise, and mechanical thumps."""
    rng = np.random.default_rng(seed)
    x = audio.astype(np.float64, copy=True)

    # 1. Room impulse response convolution
    if reverb_wet > 0.01:
        ir = _make_room_ir(rt60, sr, rng)
        wet = signal.fftconvolve(x, ir, mode="full")[: len(x)]
        x = (1.0 - reverb_wet) * x + reverb_wet * wet

    # 2. Phone-mic high-pass bass roll-off + gentle presence boost
    if hpf_hz > 20.0:
        b_hp, a_hp = signal.butter(2, hpf_hz / (sr * 0.5), btype="high")
        x = signal.lfilter(b_hp, a_hp, x)
        # Gentle upper-mid phone-mic resonance around 1.8 - 3.5 kHz
        b_bp, a_bp = signal.butter(1, [1600.0 / (sr * 0.5), 3800.0 / (sr * 0.5)], btype="band")
        x = x + 0.18 * signal.lfilter(b_bp, a_bp, x)

    # 3. Ambient room noise (pink-ish low-passed noise)
    sig_rms = float(np.sqrt(np.mean(x * x)) + 1e-9)
    if snr_db is not None:
        noise = rng.standard_normal(len(x))
        b_n, a_n = signal.butter(1, 1400.0 / (sr * 0.5), btype="low")
        noise = signal.lfilter(b_n, a_n, noise)
        noise_rms = float(np.sqrt(np.mean(noise * noise)) + 1e-9)
        target_noise_rms = sig_rms / (10.0 ** (snr_db / 20.0))
        x += noise * (target_noise_rms / noise_rms)

    # 4. Random broadband mechanical thumps (pedal thud, bench creak, page turn)
    if thump_count > 0 and len(x) > sr:
        for _ in range(thump_count):
            pos = int(rng.integers(int(0.3 * sr), len(x) - int(0.2 * sr)))
            dur_samp = int(rng.integers(int(0.025 * sr), int(0.085 * sr)))
            burst = rng.standard_normal(dur_samp)
            # Band-limit thump between 80 and 900 Hz (broadband non-tonal!)
            b_t, a_t = signal.butter(2, [80.0 / (sr * 0.5), 950.0 / (sr * 0.5)], btype="band")
            burst = signal.lfilter(b_t, a_t, burst)
            env = np.hanning(dur_samp)
            burst *= env
            b_rms = float(np.sqrt(np.mean(burst * burst)) + 1e-9)
            amp = sig_rms * float(rng.uniform(0.55, 1.35))
            x[pos : pos + dur_samp] += burst * (amp / b_rms)

    # Soft normalize without clipping
    peak = float(np.max(np.abs(x)) + 1e-9)
    if peak > 0.92:
        x *= 0.92 / peak
    elif peak < 0.35:
        x *= min(2.5, 0.75 / peak)
    return x


def load_wav_mono_float(path: Path) -> Tuple[np.ndarray, int]:
    with wave.open(str(path), "rb") as wf:
        sr = wf.getframerate()
        nch = wf.getnchannels()
        sw = wf.getsampwidth()
        raw = wf.readframes(wf.getnframes())
    if sw != 2:
        raise ValueError(f"Expected 16-bit WAV, got sample width {sw}")
    data = np.frombuffer(raw, dtype=np.int16).astype(np.float64) / 32768.0
    if nch > 1:
        data = data.reshape(-1, nch).mean(axis=1)
    return data, sr


def save_wav_mono_pcm16(path: Path, audio: np.ndarray, sr: int) -> None:
    clipped = np.clip(audio, -0.999, 0.999)
    pcm = (clipped * 32767.0).astype(np.int16)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm.tobytes())


# ---------------------------------------------------------------------------
# Sight-Reading Scenario Builder
# ---------------------------------------------------------------------------

def _pick_wrong_pitch(mids: List[int], rng: random.Random) -> int:
    base = rng.choice(mids)
    # Realistic piano sight-reading slips: adjacent white/black key (±1, ±2),
    # missed accidental, or third/fifth slip (±3, ±4) or wrong octave (±12)
    offset = rng.choice([-2, -1, -1, 1, 1, 2, 3, -3, 12, -12])
    return max(28, min(100, base + offset))


def build_scenario_performance(
    events: List[Dict[str, Any]],
    scenario: str,
    seed: int,
    max_events: int,
) -> Dict[str, Any]:
    """
    Build MIDI note list, pedal events, acoustic profile, and ground-truth
    checkpoint timeline for one (piece, scenario) pair.
    """
    rng = random.Random(seed)
    n_sim = min(len(events), max_events)
    if n_sim < 20:
        n_sim = len(events)
    sim_events = events[:n_sim]
    base_durs = estimate_event_durations(sim_events)

    notes: List[Tuple[float, float, int, int]] = []
    pedal_events: List[Tuple[float, int]] = []
    truth_points: List[Dict[str, Any]] = []
    fumble_windows: List[Dict[str, Any]] = []
    jump_targets: List[Dict[str, Any]] = []

    t = 0.55  # 550 ms lead-in silence before first note

    def emit_event(
        ev_idx: int,
        dur: float,
        phase: str = "normal",
        roll_ms: float = 0.0,
        drop_chord_prob: float = 0.0,
        single_hand_mode: Optional[str] = None,
        vel_scale: float = 1.0,
    ) -> float:
        nonlocal t
        ev = sim_events[ev_idx]
        mids = list(ev.get("midiNotes", []))
        if not mids:
            t += dur
            return t

        if single_hand_mode == "rh":
            upper = [m for m in mids if m >= 60]
            mids = upper if upper else [mids[-1]]
        elif single_hand_mode == "lh":
            lower = [m for m in mids if m < 60]
            mids = lower if lower else [mids[0]]

        if drop_chord_prob > 0 and len(mids) >= 2 and rng.random() < drop_chord_prob:
            # Drop one inner/outer note while keeping at least 1 note
            mids = [m for m in mids]
            mids.pop(rng.randrange(len(mids)))

        jitter = rng.uniform(-0.016, 0.016)
        onset_t = max(0.05, t + jitter)
        truth_points.append({
            "timeMs": int(round(onset_t * 1000)),
            "eventIndex": ev_idx,
            "phase": phase,
        })

        # Sort low->high for natural chord rolling
        mids_sorted = sorted(mids)
        step_roll = (roll_ms / 1000.0) / max(1, len(mids_sorted) - 1) if (roll_ms > 0 and len(mids_sorted) > 1) else 0.0
        for k, m in enumerate(mids_sorted):
            note_t = onset_t + k * step_roll + rng.uniform(-0.004, 0.004)
            # Piano notes overlap slightly (legato ~1.05x duration)
            hold = max(0.14, dur * rng.uniform(0.88, 1.18))
            vel = int(round(rng.uniform(66, 98) * vel_scale))
            notes.append((max(0.02, note_t), max(0.10, note_t + hold), m, vel))

        t += dur
        return t

    def emit_fumble_at(ev_idx: int) -> None:
        """Simulate a realistic sight-reading stumble at ev_idx without moving forward."""
        nonlocal t
        ev = sim_events[ev_idx]
        mids = list(ev.get("midiNotes", [60]))
        fumble_start_ms = int(round(t * 1000))

        # Initial hesitation pause while reading the tricky bar
        t += rng.uniform(0.95, 1.95)
        truth_points.append({
            "timeMs": int(round(t * 1000)),
            "eventIndex": ev_idx,
            "phase": "fumble",
        })

        # 2 to 5 hunting attempts: wrong notes, partial chord + wrong note, retries
        attempts = rng.randint(2, 5)
        for att in range(attempts):
            wrong_p = _pick_wrong_pitch(mids, rng)
            hold = rng.uniform(0.22, 0.52)
            vel = rng.randint(58, 86)
            notes.append((t, t + hold, wrong_p, vel))
            # Sometimes hit a second wrong note simultaneously (fat-fingered chord)
            if rng.random() < 0.45:
                wrong_p2 = _pick_wrong_pitch(mids, rng)
                if wrong_p2 != wrong_p:
                    notes.append((t + rng.uniform(0.0, 0.04), t + hold, wrong_p2, vel - 6))
            # Occasionally try 1 correct note alongside a wrong note
            if att == attempts - 1 and rng.random() < 0.4:
                notes.append((t + 0.02, t + hold, mids[0], vel))

            truth_points.append({
                "timeMs": int(round(t * 1000)),
                "eventIndex": ev_idx,
                "phase": "fumble",
            })
            t += hold + rng.uniform(0.18, 0.58)

        # Short breath before finally playing the right chord cleanly
        t += rng.uniform(0.25, 0.55)
        fumble_end_ms = int(round(t * 1000))
        fumble_windows.append({
            "startMs": fumble_start_ms,
            "endMs": fumble_end_ms,
            "anchorEvent": ev_idx,
        })

    # Acoustic defaults (overridden per scenario)
    fx: Dict[str, Any] = {
        "reverb_wet": 0.16,
        "rt60": 0.28,
        "hpf_hz": 0.0,
        "snr_db": None,
        "thump_count": 0,
    }

    if scenario == "01_clean_steady":
        for i in range(n_sim):
            emit_event(i, base_durs[i])

    elif scenario == "02_fumble_pause":
        fx.update({"reverb_wet": 0.20, "rt60": 0.34, "hpf_hz": 120.0, "snr_db": 32.0})
        fumble_indices = {
            max(6, int(n_sim * 0.24)),
            max(14, int(n_sim * 0.54)),
            max(22, int(n_sim * 0.78)),
        }
        for i in range(n_sim):
            if i in fumble_indices:
                emit_fumble_at(i)
            emit_event(i, base_durs[i] * rng.uniform(0.95, 1.12))

    elif scenario == "03_bar_repeat_retry":
        fx.update({"reverb_wet": 0.18, "rt60": 0.30, "hpf_hz": 100.0})
        # Two bar retries of 5..7 events each
        rep1_end = max(12, int(n_sim * 0.36))
        rep1_start = max(4, rep1_end - 6)
        rep2_end = max(24, int(n_sim * 0.72))
        rep2_start = max(rep1_end + 3, rep2_end - 6)

        did_rep1 = False
        did_rep2 = False
        i = 0
        while i < n_sim:
            phase = "normal"
            emit_event(i, base_durs[i], phase=phase)
            if i == rep1_end and not did_rep1:
                did_rep1 = True
                t += 0.65  # brief hesitation before restarting bar
                jump_targets.append({
                    "timeMs": int(round(t * 1000)),
                    "fromEvent": rep1_end,
                    "toEvent": rep1_start,
                    "direction": "bwd",
                })
                for r in range(rep1_start, rep1_end + 1):
                    emit_event(r, base_durs[r], phase="repeat")
            elif i == rep2_end and not did_rep2:
                did_rep2 = True
                t += 0.65
                jump_targets.append({
                    "timeMs": int(round(t * 1000)),
                    "fromEvent": rep2_end,
                    "toEvent": rep2_start,
                    "direction": "bwd",
                })
                for r in range(rep2_start, rep2_end + 1):
                    emit_event(r, base_durs[r], phase="repeat")
            i += 1

    elif scenario == "04_rolled_pedal_wash":
        fx.update({"reverb_wet": 0.28, "rt60": 0.48, "hpf_hz": 110.0})
        pedal_down = False
        for i in range(n_sim):
            # Re-pedal every 3-4 events, holding sustain wash across chord changes
            if i % 3 == 0:
                if pedal_down:
                    pedal_events.append((max(0.0, t - 0.04), 0))
                pedal_events.append((t + 0.02, 127))
                pedal_down = True
            roll_ms = rng.uniform(55.0, 145.0)
            emit_event(i, base_durs[i] * 1.08, roll_ms=roll_ms)
        if pedal_down:
            pedal_events.append((t + 0.2, 0))

    elif scenario == "05_dropped_fast_notes":
        fx.update({"reverb_wet": 0.16, "rt60": 0.28, "hpf_hz": 110.0})
        tempo_scale = 0.74  # ~1.35x faster!
        for i in range(n_sim):
            # Never drop the first 4 or last 4 events; ~18% omitted in middle
            can_drop = 4 <= i < n_sim - 4
            if can_drop and rng.random() < 0.18:
                # Skipped beat in fast sight-reading (time still elapses)
                truth_points.append({
                    "timeMs": int(round(t * 1000)),
                    "eventIndex": i,
                    "phase": "normal",
                })
                t += base_durs[i] * tempo_scale
                continue
            emit_event(i, base_durs[i] * tempo_scale, drop_chord_prob=0.25)

    elif scenario == "06_intentional_jumps":
        fx.update({"reverb_wet": 0.16, "rt60": 0.28, "hpf_hz": 100.0})
        # Play 0..p1, jump forward +10..+13 to p2, play p2..p3, jump backward -10..-12 to p4, play to end
        p1 = max(10, min(n_sim - 35, int(n_sim * 0.22)))
        fwd_delta = min(12, max(8, (n_sim - p1) // 4))
        p2 = min(n_sim - 20, p1 + fwd_delta)
        p3 = min(n_sim - 8, p2 + 16)
        bwd_delta = min(11, max(8, p3 - p1))
        p4 = max(4, p3 - bwd_delta)

        for i in range(0, p1 + 1):
            emit_event(i, base_durs[i])

        # Intentional forward skip (on-screen!)
        t += 0.75
        jump_targets.append({
            "timeMs": int(round(t * 1000)),
            "fromEvent": p1,
            "toEvent": p2,
            "direction": "fwd",
        })
        for i in range(p2, p3 + 1):
            emit_event(i, base_durs[i], phase="jump_fwd" if i < p2 + 4 else "normal")

        # Intentional backward skip (on-screen!)
        t += 0.75
        jump_targets.append({
            "timeMs": int(round(t * 1000)),
            "fromEvent": p3,
            "toEvent": p4,
            "direction": "bwd",
        })
        for i in range(p4, n_sim):
            emit_event(i, base_durs[i], phase="jump_bwd" if i < p4 + 4 else "normal")

    elif scenario == "07_noisy_phone_mic":
        fx.update({
            "reverb_wet": 0.34,
            "rt60": 0.56,
            "hpf_hz": 175.0,
            "snr_db": 22.0,
            "thump_count": 20,
        })
        fumble_indices = {
            max(8, int(n_sim * 0.32)),
            max(18, int(n_sim * 0.68)),
        }
        for i in range(n_sim):
            if i in fumble_indices:
                emit_fumble_at(i)
            emit_event(i, base_durs[i] * rng.uniform(0.92, 1.15))

    elif scenario == "08_single_hand":
        fx.update({"reverb_wet": 0.18, "rt60": 0.30, "hpf_hz": 120.0})
        mid_pt = n_sim // 2
        for i in range(n_sim):
            hand = "rh" if i < mid_pt else "lh"
            emit_event(i, base_durs[i], single_hand_mode=hand)

    else:
        raise ValueError(f"Unknown scenario: {scenario}")

    return {
        "notes": notes,
        "pedal_events": pedal_events,
        "fx": fx,
        "truth_points": truth_points,
        "fumble_windows": fumble_windows,
        "jump_targets": jump_targets,
        "simulated_events": n_sim,
        "duration_ms": int(round((t + 0.8) * 1000)),
    }


def render_one_scenario(args: Tuple[str, str, str, str, int, bool]) -> Dict[str, Any]:
    timeline_path_s, out_root_s, scenario, soundfont, max_events, export_mp3 = args
    timeline_path = Path(timeline_path_s)
    tl = json.loads(timeline_path.read_text())
    piece_id = tl["pieceId"]
    events = tl["events"]

    seed_bytes = hashlib.sha256(f"{piece_id}:{scenario}".encode("utf-8")).digest()
    seed = int.from_bytes(seed_bytes[:4], "big")

    perf = build_scenario_performance(events, scenario, seed, max_events)

    scen_dir = Path(out_root_s) / f"{piece_id}__{scenario}"
    scen_dir.mkdir(parents=True, exist_ok=True)
    mid_path = scen_dir / "performance.mid"
    raw_wav_path = scen_dir / "_raw.wav"
    final_wav_path = scen_dir / "audio.wav"
    truth_path = scen_dir / "truth.json"

    write_midi_type0(mid_path, perf["notes"], perf["pedal_events"])

    # Render realistic piano via FluidSynth
    cmd = [
        "fluidsynth",
        "-ni",
        "-g", "0.85",
        "-r", str(SAMPLE_RATE),
        "-F", str(raw_wav_path),
        soundfont,
        str(mid_path),
    ]
    res = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if res.returncode != 0 or not raw_wav_path.exists():
        raise RuntimeError(f"FluidSynth failed for {piece_id}/{scenario}: {res.stderr}")

    audio, sr = load_wav_mono_float(raw_wav_path)
    raw_wav_path.unlink(missing_ok=True)

    processed = apply_acoustic_effects(audio, sr, seed=seed ^ 0xA5A5A5, **perf["fx"])
    save_wav_mono_pcm16(final_wav_path, processed, sr)

    if export_mp3:
        mp3_path = scen_dir / "audio.mp3"
        subprocess.run(
            ["ffmpeg", "-y", "-loglevel", "error", "-i", str(final_wav_path), "-b:a", "128k", str(mp3_path)],
            check=True,
        )

    duration_ms = int(round(len(processed) * 1000.0 / sr))
    truth_payload = {
        "pieceId": piece_id,
        "scenario": scenario,
        "timelinePath": str(timeline_path.resolve()),
        "audioPath": str(final_wav_path.resolve()),
        "sampleRate": sr,
        "durationMs": duration_ms,
        "totalScoreEvents": len(events),
        "simulatedEvents": perf["simulated_events"],
        "fumbleWindows": perf["fumble_windows"],
        "jumpTargets": perf["jump_targets"],
        "truthPoints": perf["truth_points"],
    }
    truth_path.write_text(json.dumps(truth_payload))
    return {
        "id": f"{piece_id}__{scenario}",
        "pieceId": piece_id,
        "scenario": scenario,
        "durationSec": round(duration_ms / 1000.0, 1),
        "events": perf["simulated_events"],
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Generate synthetic sight-reading benchmark scenarios.")
    ap.add_argument("--timelines-dir", type=Path, help="Folder of *.timeline.json files exported from .cmusic")
    ap.add_argument("--musicxml-dir", type=Path, help="Optional folder of .xml/.musicxml/.mxl files")
    ap.add_argument("--out-dir", type=Path, required=True, help="Output folder for generated scenario folders")
    ap.add_argument("--soundfont", type=str, default=DEFAULT_SOUNDFONT, help="Path to .sf2 SoundFont")
    ap.add_argument("--max-events", type=int, default=80, help="Max score events to simulate per scenario")
    ap.add_argument("--scenarios", nargs="*", default=SCENARIOS, help="Subset of scenario names to generate")
    ap.add_argument("--workers", type=int, default=max(1, min(8, os.cpu_count() or 4)), help="Parallel workers")
    ap.add_argument("--mp3", action="store_true", help="Also encode audio.mp3 alongside audio.wav")
    args = ap.parse_args()

    if not Path(args.soundfont).exists():
        print(f"ERROR: SoundFont not found at {args.soundfont}", file=sys.stderr)
        return 1

    args.out_dir.mkdir(parents=True, exist_ok=True)
    timeline_files: List[Path] = []

    if args.timelines_dir and args.timelines_dir.exists():
        timeline_files.extend(sorted(args.timelines_dir.glob("*.timeline.json")))

    if args.musicxml_dir and args.musicxml_dir.exists():
        xml_out = args.out_dir / "_musicxml_timelines"
        xml_out.mkdir(parents=True, exist_ok=True)
        for ext in ("*.xml", "*.musicxml", "*.mxl"):
            for xfile in sorted(args.musicxml_dir.glob(ext)):
                tl = parse_musicxml_to_timeline(xfile)
                out_tl = xml_out / f"{tl['pieceId']}.timeline.json"
                out_tl.write_text(json.dumps(tl))
                timeline_files.append(out_tl)
                print(f"Parsed MusicXML {xfile.name} -> {tl['eventCount']} events")

    if not timeline_files:
        print("ERROR: No .timeline.json or MusicXML files found.", file=sys.stderr)
        return 1

    jobs: List[Tuple[str, str, str, str, int, bool]] = []
    for tl_file in timeline_files:
        for scen in args.scenarios:
            jobs.append((str(tl_file), str(args.out_dir), scen, args.soundfont, args.max_events, args.mp3))

    print(
        f"Rendering {len(jobs)} synthetic sight-reading scenarios "
        f"({len(timeline_files)} pieces x {len(args.scenarios)} scenarios) "
        f"with {args.workers} workers..."
    )

    results = []
    with concurrent.futures.ProcessPoolExecutor(max_workers=args.workers) as pool:
        for i, info in enumerate(pool.map(render_one_scenario, jobs), 1):
            results.append(info)
            if i % 16 == 0 or i == len(jobs):
                print(f"  [{i}/{len(jobs)}] rendered {info['id']} ({info['durationSec']}s)")

    total_sec = sum(r["durationSec"] for r in results)
    manifest = {
        "scenarioCount": len(results),
        "totalAudioMinutes": round(total_sec / 60.0, 2),
        "scenarios": results,
    }
    (args.out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print(f"Done! Generated {len(results)} scenarios ({manifest['totalAudioMinutes']} min of piano audio) in {args.out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
