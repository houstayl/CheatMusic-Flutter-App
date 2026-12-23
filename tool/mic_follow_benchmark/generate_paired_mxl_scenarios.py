#!/usr/bin/python3
"""
High-Accuracy Paired MusicXML (.mxl) -> Audio + .cmusic Ground-Truth Benchmark Generator.

Takes paired:
  - MusicXML scores (`.mxl`, `.musicxml`, `.xml`) for concert-accurate MIDI performance
    (true tempo maps, dynamics, ties, grace notes, arpeggios, voices, staves, and pedal marks)
  - `.cmusic` timelines (`*.timeline.json` exported by `export_timelines_test.dart`) as the
    exact score the CheatMusic app tracks.

Aligns each MusicXML onset offline to its ground-truth `.cmusic` ScoreBeatEvent index via
pitch + measure-position dynamic programming, renders realistic acoustic piano audio with
FluidSynth + room/phone-mic DSP, and injects realistic sight-reading behaviors (fumbles,
pauses, bar retries, intentional skips, phone-mic noise/thumps, and true staff-1/staff-2
hands-separate practice).
"""

import argparse
import concurrent.futures
import hashlib
import json
import math
import os
import random
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import numpy as np

# Reuse MIDI writer & realistic acoustic DSP from generate_scenarios.py
sys.path.insert(0, str(Path(__file__).resolve().parent))
from generate_scenarios import (  # noqa: E402
    DEFAULT_SOUNDFONT,
    SAMPLE_RATE,
    apply_acoustic_effects,
    load_wav_mono_float,
    save_wav_mono_pcm16,
    write_midi_type0,
)

PAIRED_SCENARIOS = [
    "01_mxl_concert_clean",
    "02_mxl_sightread_fumbles",
    "03_mxl_phone_mic_room",
    "04_mxl_bar_retries",
    "05_mxl_intentional_jumps",
    "06_mxl_single_hand",
]

_STEP_TO_SEMITONE = {"C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11}
_DYN_TO_VEL = {
    "ppp": 34, "pp": 44, "p": 56, "mp": 68, "mf": 78, "f": 90, "ff": 104, "fff": 116,
    "fp": 88, "sfz": 106, "sf": 104, "rfz": 100,
}


# ---------------------------------------------------------------------------
# High-Fidelity MusicXML Parser (Tempos, Ties, Dynamics, Grace, Pedal, Staves)
# ---------------------------------------------------------------------------

def _read_musicxml_root(path: Path) -> ET.Element:
    if path.suffix.lower() == ".mxl":
        with zipfile.ZipFile(path, "r") as zf:
            xml_names = [
                n for n in zf.namelist()
                if n.lower().endswith(".xml") and not n.startswith("META-INF/")
            ]
            if not xml_names:
                raise ValueError(f"No XML score found inside {path}")
            raw = zf.read(xml_names[0])
    else:
        raw = path.read_bytes()

    try:
        return ET.fromstring(raw)
    except ET.ParseError:
        # Sanitize common exporter glitches (e.g. empty tag `< default-x=.../>`, raw `&`)
        fixed = re.sub(rb"[\x00-\x08\x0b\x0c\x0e-\x1f]", b"", raw)
        fixed = re.sub(rb"<\s+[^<>]*/>", b"", fixed)
        fixed = re.sub(rb"&(?!amp;|lt;|gt;|quot;|apos;|#)", b"&amp;", fixed)
        return ET.fromstring(fixed)


def parse_musicxml_performance(path: Path) -> Dict[str, Any]:
    """
    Parse a MusicXML score into exact musical notes (with true absolute seconds,
    tied durations, velocity from dynamics, staff 1/2, measure index, and pedal events),
    plus grouped onset events for offline alignment to `.cmusic`.
    """
    root = _read_musicxml_root(path)
    parts = root.findall(".//part")
    if not parts:
        raise ValueError(f"No <part> elements in {path}")

    # Pass 1: build global tempo map per (measure_idx, beat_offset_quarters)
    # Default tempo = 90 quarter-notes/min if unspecified
    tempo_changes: Dict[Tuple[int, float], float] = {}
    measure_beat_lens: Dict[int, float] = {}

    for part in parts:
        divisions = 1.0
        beats_per_measure = 4.0
        for m_idx, measure in enumerate(part.findall("measure")):
            div_el = measure.find("./attributes/divisions")
            if div_el is not None and div_el.text:
                divisions = max(1.0, float(div_el.text))
            time_el = measure.find("./attributes/time")
            if time_el is not None:
                b_txt = time_el.findtext("beats")
                bt_txt = time_el.findtext("beat-type")
                if b_txt and bt_txt:
                    try:
                        beats_per_measure = float(b_txt) * (4.0 / float(bt_txt))
                    except ValueError:
                        pass

            cursor = 0.0
            max_cursor = 0.0
            for child in measure:
                tag = child.tag.split("}")[-1]
                if tag == "backup":
                    cursor = max(0.0, cursor - float(child.findtext("duration", "0")) / divisions)
                elif tag == "forward":
                    cursor += float(child.findtext("duration", "0")) / divisions
                    max_cursor = max(max_cursor, cursor)
                elif tag == "sound" and "tempo" in child.attrib:
                    try:
                        bpm = float(child.attrib["tempo"])
                        if 20.0 <= bpm <= 420.0:
                            tempo_changes[(m_idx, round(cursor, 4))] = bpm
                    except ValueError:
                        pass
                elif tag == "direction":
                    snd = child.find("sound")
                    if snd is not None and "tempo" in snd.attrib:
                        try:
                            bpm = float(snd.attrib["tempo"])
                            if 20.0 <= bpm <= 420.0:
                                tempo_changes[(m_idx, round(cursor, 4))] = bpm
                        except ValueError:
                            pass
                    metro = child.find(".//metronome")
                    if metro is not None:
                        pm = metro.findtext("per-minute")
                        bu = metro.findtext("beat-unit", "quarter")
                        dotted = metro.find("beat-unit-dot") is not None
                        if pm:
                            try:
                                val = float(re.findall(r"[0-9.]+", pm)[0])
                                mult = {
                                    "whole": 4.0, "half": 2.0, "quarter": 1.0,
                                    "eighth": 0.5, "16th": 0.25,
                                }.get(bu, 1.0)
                                if dotted:
                                    mult *= 1.5
                                bpm = val * mult
                                if 20.0 <= bpm <= 420.0:
                                    tempo_changes.setdefault((m_idx, round(cursor, 4)), bpm)
                            except (IndexError, ValueError):
                                pass
                elif tag == "note":
                    is_grace = child.find("grace") is not None
                    is_chord = child.find("chord") is not None
                    if not is_grace and not is_chord:
                        dur = float(child.findtext("duration", "0")) / divisions
                        cursor += dur
                        max_cursor = max(max_cursor, cursor)
            measure_beat_lens[m_idx] = max(measure_beat_lens.get(m_idx, 0.0), max_cursor, 0.25)

    num_measures = max(measure_beat_lens.keys()) + 1 if measure_beat_lens else 0

    # Build cumulative beat->seconds timeline using tempo_changes
    measure_start_beat: List[float] = []
    cum_beat = 0.0
    for m_idx in range(num_measures):
        measure_start_beat.append(cum_beat)
        cum_beat += measure_beat_lens.get(m_idx, 4.0)

    # Convert tempo_changes to sorted (abs_beat, bpm)
    abs_tempos: List[Tuple[float, float]] = []
    for (m_idx, beat_in_m), bpm in sorted(tempo_changes.items()):
        if m_idx < num_measures:
            abs_tempos.append((measure_start_beat[m_idx] + beat_in_m, bpm))
    if not abs_tempos or abs_tempos[0][0] > 0.0:
        first_bpm = abs_tempos[0][1] if abs_tempos else 90.0
        abs_tempos.insert(0, (0.0, first_bpm))

    # Precompute cumulative seconds at each tempo segment
    tempo_segs: List[Tuple[float, float, float]] = []  # (beat_start, sec_start, bpm)
    cur_sec = 0.0
    for idx, (b_start, bpm) in enumerate(abs_tempos):
        if idx > 0:
            prev_b, prev_sec, prev_bpm = tempo_segs[-1]
            cur_sec = prev_sec + (b_start - prev_b) * (60.0 / prev_bpm)
        tempo_segs.append((b_start, cur_sec, bpm))

    def beat_to_sec(abs_beat: float) -> float:
        # Find latest tempo segment <= abs_beat
        seg = tempo_segs[0]
        for s in tempo_segs:
            if s[0] <= abs_beat + 1e-6:
                seg = s
            else:
                break
        return seg[1] + max(0.0, abs_beat - seg[0]) * (60.0 / seg[2])

    # Pass 2: extract notes (merging ties), pedal events, and per-measure onset groups
    # Active ties keyed by (part_idx, staff, voice, midi) -> note_dict
    active_ties: Dict[Tuple[int, int, str, int], Dict[str, Any]] = {}
    all_notes: List[Dict[str, Any]] = []
    pedal_events: List[Tuple[float, int, int]] = []  # (sec, cc64, measure_idx)

    for p_idx, part in enumerate(parts):
        divisions = 1.0
        cur_vel = 78
        for m_idx, measure in enumerate(part.findall("measure")):
            div_el = measure.find("./attributes/divisions")
            if div_el is not None and div_el.text:
                divisions = max(1.0, float(div_el.text))
            m_base_beat = measure_start_beat[m_idx]
            cursor = 0.0
            last_onset = 0.0
            grace_queue: List[Dict[str, Any]] = []

            for child in measure:
                tag = child.tag.split("}")[-1]
                if tag == "backup":
                    cursor = max(0.0, cursor - float(child.findtext("duration", "0")) / divisions)
                elif tag == "forward":
                    cursor += float(child.findtext("duration", "0")) / divisions
                elif tag == "direction":
                    # Dynamics
                    dyn_el = child.find(".//dynamics")
                    if dyn_el is not None:
                        for d_child in dyn_el:
                            d_name = d_child.tag.split("}")[-1].lower()
                            if d_name in _DYN_TO_VEL:
                                cur_vel = _DYN_TO_VEL[d_name]
                                break
                    snd = child.find("sound")
                    if snd is not None and "dynamics" in snd.attrib:
                        try:
                            dyn_val = float(snd.attrib["dynamics"])
                            cur_vel = max(32, min(116, int(round(dyn_val * 0.9))))
                        except ValueError:
                            pass
                    # Sustain pedal
                    ped = child.find(".//pedal")
                    if ped is not None:
                        ptype = ped.attrib.get("type", "").lower()
                        t_sec = beat_to_sec(m_base_beat + cursor)
                        if ptype == "start":
                            pedal_events.append((t_sec, 127, m_idx))
                        elif ptype == "stop":
                            pedal_events.append((t_sec, 0, m_idx))
                        elif ptype in ("change", "continue"):
                            pedal_events.append((max(0.0, t_sec - 0.03), 0, m_idx))
                            pedal_events.append((t_sec + 0.01, 127, m_idx))
                elif tag == "note":
                    is_grace = child.find("grace") is not None
                    is_rest = child.find("rest") is not None
                    is_chord = child.find("chord") is not None
                    staff = int(child.findtext("staff", "1"))
                    voice = child.findtext("voice", "1")
                    dur_beats = 0.0 if is_grace else float(child.findtext("duration", "0")) / divisions
                    onset_beat = last_onset if is_chord else cursor
                    if not is_grace and not is_chord:
                        last_onset = cursor
                        cursor += dur_beats

                    if is_rest:
                        continue
                    pitch_el = child.find("pitch")
                    if pitch_el is None:
                        continue

                    step = pitch_el.findtext("step", "C").strip().upper()
                    octave = int(pitch_el.findtext("octave", "4"))
                    alter = int(round(float(pitch_el.findtext("alter", "0"))))
                    midi = max(21, min(108, (octave + 1) * 12 + _STEP_TO_SEMITONE.get(step, 0) + alter))

                    ties = {t.attrib.get("type", "") for t in child.findall("tie")}
                    notations = child.find("notations")
                    if notations is not None:
                        for t in notations.findall("tied"):
                            ties.add(t.attrib.get("type", ""))
                    is_arpeggiate = notations is not None and notations.find("arpeggiate") is not None
                    is_staccato = notations is not None and notations.find(".//staccato") is not None

                    tie_key = (p_idx, staff, voice, midi)

                    if is_grace:
                        grace_queue.append({
                            "midi": midi, "staff": staff, "vel": max(40, cur_vel - 8),
                            "measure": m_idx, "beatInMeasure": cursor,
                        })
                        continue

                    start_sec = beat_to_sec(m_base_beat + onset_beat)
                    end_sec = beat_to_sec(m_base_beat + onset_beat + dur_beats)
                    if is_staccato:
                        end_sec = start_sec + max(0.07, (end_sec - start_sec) * 0.45)

                    # Flush any pending grace notes right before this principal note
                    if grace_queue and not is_chord:
                        g_dur = min(0.06, max(0.035, (end_sec - start_sec) * 0.2))
                        g_count = len(grace_queue)
                        for g_i, g in enumerate(grace_queue):
                            g_start = max(0.0, start_sec - (g_count - g_i) * g_dur)
                            all_notes.append({
                                "startSec": g_start,
                                "endSec": g_start + g_dur * 0.95,
                                "midi": g["midi"],
                                "vel": g["vel"],
                                "staff": g["staff"],
                                "measure": m_idx,
                                "beatInMeasure": onset_beat,
                                "fracInMeasure": min(0.99, onset_beat / max(0.25, measure_beat_lens.get(m_idx, 4.0))),
                                "arpeggiate": False,
                                "grace": True,
                            })
                        grace_queue.clear()

                    # Merge tied continuation into existing sounding note
                    if "stop" in ties and tie_key in active_ties:
                        prev_note = active_ties[tie_key]
                        prev_note["endSec"] = max(prev_note["endSec"], end_sec)
                        if "start" not in ties:
                            del active_ties[tie_key]
                        continue

                    vel = cur_vel + (6 if staff == 1 else -4)
                    note_obj = {
                        "startSec": start_sec,
                        "endSec": max(start_sec + 0.06, end_sec),
                        "midi": midi,
                        "vel": max(30, min(118, vel)),
                        "staff": staff,
                        "measure": m_idx,
                        "beatInMeasure": onset_beat,
                        "fracInMeasure": min(0.99, onset_beat / max(0.25, measure_beat_lens.get(m_idx, 4.0))),
                        "arpeggiate": is_arpeggiate,
                        "grace": False,
                    }
                    all_notes.append(note_obj)
                    if "start" in ties:
                        active_ties[tie_key] = note_obj

    # Apply natural arpeggio spread to notes tagged with <arpeggiate/>
    arp_groups: Dict[Tuple[int, int], List[Dict[str, Any]]] = {}
    for n in all_notes:
        if n["arpeggiate"]:
            key = (n["measure"], int(round(n["startSec"] * 100)))
            arp_groups.setdefault(key, []).append(n)
    for grp in arp_groups.values():
        if len(grp) >= 2:
            grp.sort(key=lambda x: x["midi"])
            for k, n in enumerate(grp):
                n["startSec"] += k * 0.035

    all_notes.sort(key=lambda n: (n["startSec"], n["midi"]))

    # Group non-grace notes into simultaneous musical onset buckets (~25 ms tolerance)
    onset_events: List[Dict[str, Any]] = []
    for n in all_notes:
        if n["grace"]:
            continue
        if (
            onset_events
            and abs(n["startSec"] - onset_events[-1]["startSec"]) <= 0.025
            and n["measure"] == onset_events[-1]["measure"]
        ):
            onset_events[-1]["midis"].add(n["midi"])
            onset_events[-1]["notes"].append(n)
        else:
            onset_events.append({
                "index": len(onset_events),
                "startSec": n["startSec"],
                "measure": n["measure"],
                "fracInMeasure": n["fracInMeasure"],
                "midis": {n["midi"]},
                "notes": [n],
            })
    for ev in onset_events:
        ev["midiList"] = sorted(ev["midis"])

    return {
        "pieceId": path.stem,
        "measureCount": num_measures,
        "notes": all_notes,
        "pedalEvents": sorted(pedal_events, key=lambda x: x[0]),
        "onsetEvents": onset_events,
    }


# ---------------------------------------------------------------------------
# Offline Monotonic Viterbi Alignment: MusicXML Onsets -> .cmusic Beat Events
# ---------------------------------------------------------------------------

def align_mxl_to_cmusic(
    mxl_events: List[Dict[str, Any]],
    cmusic_events: List[Dict[str, Any]],
) -> Tuple[List[int], Dict[str, Any]]:
    """
    Compute exact offline monotonic alignment mapping each MusicXML onset event i
    to its ground-truth `.cmusic` ScoreBeatEvent index `aligned[i]`.

    Uses measure proximity + pitch overlap DP so OMR chord merging, pickup bars,
    or multi-movement `.cmusic` files (e.g. Mozart K.330) align accurately.
    """
    n_m = len(mxl_events)
    n_c = len(cmusic_events)
    if n_m == 0 or n_c == 0:
        return [], {"pitchHitRate": 0.0}

    cm_midis = [set(e.get("midiNotes", [])) for e in cmusic_events]
    cm_pcs = [set(e.get("pitchClasses", [])) for e in cmusic_events]
    cm_meas = [int(e.get("measureIndex", -1)) for e in cmusic_events]

    # Restrict search horizon in `.cmusic` if `.cmusic` has extra movements beyond MXL
    mxl_max_m = max(e["measure"] for e in mxl_events)
    c_limit = n_c
    for idx, cm_m in enumerate(cm_meas):
        if cm_m > mxl_max_m + 6:
            c_limit = max(20, idx)
            break

    # Precompute monotonic DP: dp[j] = best score aligning mxl[0..i] ending at cmusic[j]
    # Because MXL often has MORE onsets than .cmusic (due to chord grouping in OMR),
    # allow staying on j (0), advancing +1, +2, +3, or jumping small gaps.
    neg_inf = -1e12
    dp = np.full(c_limit, neg_inf, dtype=np.float64)
    back = np.zeros((n_m, c_limit), dtype=np.int32)

    # Allow starting anywhere in first 12 events of `.cmusic` (handles pickup bars)
    for j in range(min(12, c_limit)):
        dp[j] = -0.15 * j

    def sim(m_midis: set, m_pcs: set, m_meas: int, j: int) -> float:
        c_m = cm_midis[j]
        c_p = cm_pcs[j]
        # Measure proximity prior (allows ±2 measure offset for pickup/cadenza differences)
        m_diff = abs(m_meas - cm_meas[j]) if cm_meas[j] >= 0 else 0
        if m_diff > 5:
            return -6.0 - 0.5 * m_diff
        meas_pen = 0.0 if m_diff <= 1 else -0.35 * (m_diff - 1)
        exact = len(m_midis & c_m)
        if exact > 0:
            rec = exact / max(1, len(c_m))
            prec = exact / max(1, len(m_midis))
            return 2.2 * prec + 1.4 * rec + meas_pen
        pc_hit = len(m_pcs & c_p)
        if pc_hit > 0:
            return 0.7 * (pc_hit / max(1, len(m_pcs))) + meas_pen
        return -0.9 + meas_pen

    for i in range(n_m):
        mev = mxl_events[i]
        m_midis = mev["midis"]
        m_pcs = {m % 12 for m in m_midis}
        m_meas = mev["measure"]

        new_dp = np.full(c_limit, neg_inf, dtype=np.float64)
        # Only iterate over plausible `.cmusic` indices near current measure for speed
        for j in range(c_limit):
            if cm_meas[j] >= 0 and abs(cm_meas[j] - m_meas) > 6:
                continue
            em = sim(m_midis, m_pcs, m_meas, j)
            best_v = neg_inf
            best_p = j
            # Transitions: stay (0), +1, +2, +3, +4 (handles merged chords or omitted OMR beats)
            for step, pen in ((0, 0.25), (1, 0.0), (2, 0.35), (3, 0.85), (4, 1.50), (5, 2.30)):
                pj = j - step
                if pj >= 0 and dp[pj] > neg_inf / 2:
                    v = dp[pj] - pen + em
                    if v > best_v:
                        best_v = v
                        best_p = pj
            if best_v > neg_inf / 2:
                new_dp[j] = best_v
                back[i, j] = best_p
        dp = new_dp

    # Backtrack from best ending state
    end_j = int(np.argmax(dp))
    aligned = [0] * n_m
    cur_j = end_j
    for i in range(n_m - 1, -1, -1):
        aligned[i] = cur_j
        cur_j = int(back[i, cur_j])

    # Compute diagnostics on alignment quality
    exact_hits = 0
    pc_hits = 0
    for i, j in enumerate(aligned):
        if mxl_events[i]["midis"] & cm_midis[j]:
            exact_hits += 1
            pc_hits += 1
        elif {m % 12 for m in mxl_events[i]["midis"]} & cm_pcs[j]:
            pc_hits += 1

    stats = {
        "mxlEvents": n_m,
        "cmusicStart": aligned[0],
        "cmusicEnd": aligned[-1],
        "cmusicLimit": c_limit,
        "exactPitchHitPct": round(100.0 * exact_hits / max(1, n_m), 1),
        "pcHitPct": round(100.0 * pc_hits / max(1, n_m), 1),
    }
    return aligned, stats


# ---------------------------------------------------------------------------
# Paired MusicXML Sight-Reading Scenario Builder
# ---------------------------------------------------------------------------

def _pick_wrong_pitch(mids: List[int], rng: random.Random) -> int:
    base = rng.choice(mids)
    offset = rng.choice([-2, -1, -1, 1, 1, 2, 3, -3, 12, -12])
    return max(28, min(100, base + offset))


def build_paired_mxl_scenario(
    mxl_perf: Dict[str, Any],
    aligned_cmusic: List[int],
    scenario: str,
    seed: int,
    max_measures: int,
) -> Dict[str, Any]:
    """
    Build MIDI notes, pedal events, acoustic FX, and `.cmusic`-indexed ground truth
    from a parsed MusicXML performance for one sight-reading scenario.
    """
    rng = random.Random(seed)

    # Slice to first `max_measures` measures so each scenario is ~35..75 seconds of real music
    mxl_events = [
        (i, ev, aligned_cmusic[i])
        for i, ev in enumerate(mxl_perf["onsetEvents"])
        if ev["measure"] < max_measures
    ]
    if len(mxl_events) < 20:
        mxl_events = [
            (i, ev, aligned_cmusic[i])
            for i, ev in enumerate(mxl_perf["onsetEvents"])
        ]

    last_meas = mxl_events[-1][1]["measure"]
    all_raw_notes = [n for n in mxl_perf["notes"] if n["measure"] <= last_meas]
    raw_pedals = [p for p in mxl_perf["pedalEvents"] if p[2] <= last_meas]

    # Map original MusicXML time -> output performance time (supporting pauses, retries, skips)
    midi_notes: List[Tuple[float, float, int, int]] = []
    pedal_events: List[Tuple[float, int]] = []
    truth_points: List[Dict[str, Any]] = []
    fumble_windows: List[Dict[str, Any]] = []
    jump_targets: List[Dict[str, Any]] = []

    fx: Dict[str, Any] = {
        "reverb_wet": 0.16,
        "rt60": 0.28,
        "hpf_hz": 0.0,
        "snr_db": None,
        "thump_count": 0,
    }

    lead_in = 0.55
    sim_cmusic_end = mxl_events[-1][2] + 1

    # Helper: emit a contiguous measure range [m_lo .. m_hi] at tempo_mult into output clock `out_t`
    def emit_measure_slice(
        m_lo: int,
        m_hi: int,
        out_t: float,
        tempo_mult: float = 1.0,
        phase: str = "normal",
        staff_filter: Optional[int] = None,
        fumble_onset_indices: Optional[set] = None,
    ) -> float:
        slice_evs = [item for item in mxl_events if m_lo <= item[1]["measure"] <= m_hi]
        if not slice_evs:
            return out_t

        t_origin = slice_evs[0][1]["startSec"]
        # Collect grace notes in this measure range keyed by measure
        slice_grace = [
            n for n in all_raw_notes
            if n["grace"] and m_lo <= n["measure"] <= m_hi
            and (staff_filter is None or n["staff"] == staff_filter)
        ]
        slice_pedals = [p for p in raw_pedals if m_lo <= p[2] <= m_hi]

        # Track cumulative time shift inserted by fumbles inside this slice
        fumble_shift = 0.0
        fumble_points_orig: List[Tuple[float, float]] = []  # (orig_t, cumulative_shift_after)

        def map_time(orig_t: float) -> float:
            extra = 0.0
            for ft, sh in fumble_points_orig:
                if orig_t >= ft - 1e-6:
                    extra = sh
            return out_t + (orig_t - t_origin) / tempo_mult + extra

        for idx_in_mxl, ev, cm_idx in slice_evs:
            if fumble_onset_indices and idx_in_mxl in fumble_onset_indices:
                # Insert realistic sight-reading stumble right before this onset!
                cur_t = map_time(ev["startSec"])
                f_start_ms = int(round(cur_t * 1000))
                pause_s = rng.uniform(0.95, 1.85)
                t_f = cur_t + pause_s
                truth_points.append({
                    "timeMs": int(round(t_f * 1000)),
                    "eventIndex": cm_idx,
                    "phase": "fumble",
                })
                mids = ev["midiList"]
                attempts = rng.randint(2, 5)
                for att in range(attempts):
                    wp = _pick_wrong_pitch(mids, rng)
                    hold = rng.uniform(0.22, 0.48)
                    vel = rng.randint(58, 84)
                    midi_notes.append((t_f, t_f + hold, wp, vel))
                    if rng.random() < 0.4:
                        wp2 = _pick_wrong_pitch(mids, rng)
                        if wp2 != wp:
                            midi_notes.append((t_f + 0.02, t_f + hold, wp2, vel - 6))
                    if att == attempts - 1 and rng.random() < 0.35:
                        midi_notes.append((t_f + 0.02, t_f + hold, mids[0], vel))
                    truth_points.append({
                        "timeMs": int(round(t_f * 1000)),
                        "eventIndex": cm_idx,
                        "phase": "fumble",
                    })
                    t_f += hold + rng.uniform(0.18, 0.52)
                t_f += rng.uniform(0.25, 0.45)
                fumble_windows.append({
                    "startMs": f_start_ms,
                    "endMs": int(round(t_f * 1000)),
                    "anchorEvent": cm_idx,
                })
                fumble_shift += (t_f - cur_t)
                fumble_points_orig.append((ev["startSec"], fumble_shift))

            onset_out = map_time(ev["startSec"])
            # Filter notes by staff if single-hand practice
            ev_notes = [
                n for n in ev["notes"]
                if staff_filter is None or n["staff"] == staff_filter
            ]
            # Always record truth even if one hand has a rest so ground truth stays continuous
            truth_points.append({
                "timeMs": int(round(onset_out * 1000)),
                "eventIndex": cm_idx,
                "phase": phase,
            })
            for n in ev_notes:
                dur = max(0.07, (n["endSec"] - n["startSec"]) / tempo_mult)
                jitter = rng.uniform(-0.010, 0.010)
                st = max(0.02, onset_out + jitter)
                vel = max(30, min(118, n["vel"] + rng.randint(-4, 4)))
                midi_notes.append((st, st + dur, n["midi"], vel))

        for g in slice_grace:
            st = max(0.02, map_time(g["startSec"]))
            dur = max(0.035, (g["endSec"] - g["startSec"]) / tempo_mult)
            midi_notes.append((st, st + dur, g["midi"], g["vel"]))

        for p_sec, p_val, _pm in slice_pedals:
            pedal_events.append((max(0.0, map_time(p_sec)), p_val))

        # Return end time of this slice
        max_end = max(
            (map_time(n["endSec"]) for _, ev, _ in slice_evs for n in ev["notes"]),
            default=out_t + 0.5,
        )
        return max_end + 0.08

    if scenario == "01_mxl_concert_clean":
        end_t = emit_measure_slice(0, last_meas, lead_in, tempo_mult=1.0)

    elif scenario == "02_mxl_sightread_fumbles":
        fx.update({"reverb_wet": 0.20, "rt60": 0.34, "hpf_hz": 125.0, "snr_db": 32.0})
        n_ev = len(mxl_events)
        f_set = {
            mxl_events[max(8, int(n_ev * 0.24))][0],
            mxl_events[max(16, int(n_ev * 0.54))][0],
            mxl_events[max(24, int(n_ev * 0.78))][0],
        }
        end_t = emit_measure_slice(0, last_meas, lead_in, tempo_mult=0.88, fumble_onset_indices=f_set)

    elif scenario == "03_mxl_phone_mic_room":
        fx.update({
            "reverb_wet": 0.34,
            "rt60": 0.55,
            "hpf_hz": 175.0,
            "snr_db": 22.0,
            "thump_count": 18,
        })
        n_ev = len(mxl_events)
        f_set = {
            mxl_events[max(8, int(n_ev * 0.32))][0],
            mxl_events[max(18, int(n_ev * 0.68))][0],
        }
        end_t = emit_measure_slice(0, last_meas, lead_in, tempo_mult=0.92, fumble_onset_indices=f_set)

    elif scenario == "04_mxl_bar_retries":
        fx.update({"reverb_wet": 0.18, "rt60": 0.30, "hpf_hz": 110.0})
        # Retry a 2-measure passage around 38% and 72% through the piece
        r1_hi = max(5, int(last_meas * 0.38))
        r1_lo = max(2, r1_hi - 1)
        r2_hi = max(r1_hi + 4, int(last_meas * 0.72))
        r2_lo = max(r1_hi + 1, r2_hi - 1)

        def first_cm_in(m_idx: int) -> int:
            for _, ev, cm in mxl_events:
                if ev["measure"] >= m_idx:
                    return cm
            return 0

        def last_cm_in(m_idx: int) -> int:
            res = 0
            for _, ev, cm in mxl_events:
                if ev["measure"] <= m_idx:
                    res = cm
            return res

        t = emit_measure_slice(0, r1_hi, lead_in, tempo_mult=0.95)
        t += 0.65
        jump_targets.append({
            "timeMs": int(round(t * 1000)),
            "fromEvent": last_cm_in(r1_hi),
            "toEvent": first_cm_in(r1_lo),
            "direction": "bwd",
        })
        t = emit_measure_slice(r1_lo, r2_hi, t, tempo_mult=0.95, phase="repeat")
        t += 0.65
        jump_targets.append({
            "timeMs": int(round(t * 1000)),
            "fromEvent": last_cm_in(r2_hi),
            "toEvent": first_cm_in(r2_lo),
            "direction": "bwd",
        })
        end_t = emit_measure_slice(r2_lo, last_meas, t, tempo_mult=0.95, phase="repeat")

    elif scenario == "05_mxl_intentional_jumps":
        fx.update({"reverb_wet": 0.18, "rt60": 0.30, "hpf_hz": 100.0})
        # Pick on-screen forward skip (+8..+12 .cmusic events) and backward skip (-8..-11 .cmusic events)
        n_ev = len(mxl_events)
        m1 = mxl_events[max(6, int(n_ev * 0.22))][1]["measure"]
        cm1 = mxl_events[max(6, int(n_ev * 0.22))][2]
        # Find measure whose first event is ~10 events ahead of cm1
        m2 = min(last_meas - 4, m1 + 2)
        for _, ev, cm in mxl_events:
            if cm >= cm1 + 9 and ev["measure"] > m1:
                m2 = min(last_meas - 4, ev["measure"])
                break
        m3 = min(last_meas - 2, m2 + max(3, (last_meas - m2) // 2))
        cm3 = max(cm for _, ev, cm in mxl_events if ev["measure"] <= m3)
        m4 = max(m1 + 1, m3 - 2)
        for _, ev, cm in reversed(mxl_events):
            if cm <= cm3 - 9 and ev["measure"] < m3:
                m4 = max(1, ev["measure"])
                break

        def first_cm(m_idx: int) -> int:
            for _, ev, cm in mxl_events:
                if ev["measure"] >= m_idx:
                    return cm
            return 0

        t = emit_measure_slice(0, m1, lead_in, tempo_mult=0.95)
        t += 0.70
        jump_targets.append({
            "timeMs": int(round(t * 1000)),
            "fromEvent": cm1,
            "toEvent": first_cm(m2),
            "direction": "fwd",
        })
        t = emit_measure_slice(m2, m3, t, tempo_mult=0.95, phase="normal")
        t += 0.70
        jump_targets.append({
            "timeMs": int(round(t * 1000)),
            "fromEvent": cm3,
            "toEvent": first_cm(m4),
            "direction": "bwd",
        })
        end_t = emit_measure_slice(m4, last_meas, t, tempo_mult=0.95, phase="normal")

    elif scenario == "06_mxl_single_hand":
        fx.update({"reverb_wet": 0.18, "rt60": 0.30, "hpf_hz": 120.0})
        mid_m = max(2, last_meas // 2)
        t = emit_measure_slice(0, mid_m, lead_in, tempo_mult=0.95, staff_filter=1)
        end_t = emit_measure_slice(mid_m + 1, last_meas, t, tempo_mult=0.95, staff_filter=2)

    else:
        raise ValueError(f"Unknown paired scenario: {scenario}")

    return {
        "notes": midi_notes,
        "pedal_events": pedal_events,
        "fx": fx,
        "truth_points": truth_points,
        "fumble_windows": fumble_windows,
        "jump_targets": jump_targets,
        "simulated_events": sim_cmusic_end,
        "duration_ms": int(round((end_t + 0.8) * 1000)),
    }


def render_one_paired(args: Tuple[str, str, str, str, str, int, bool]) -> Dict[str, Any]:
    mxl_path_s, timeline_path_s, out_root_s, scenario, soundfont, max_measures, export_mp3 = args
    mxl_path = Path(mxl_path_s)
    timeline_path = Path(timeline_path_s)

    tl = json.loads(timeline_path.read_text())
    mxl_perf = parse_musicxml_performance(mxl_path)
    aligned, align_stats = align_mxl_to_cmusic(mxl_perf["onsetEvents"], tl["events"])

    piece_id = re.sub(r"[^A-Za-z0-9]+", "_", mxl_path.stem).strip("_")
    seed_bytes = hashlib.sha256(f"paired:{piece_id}:{scenario}".encode("utf-8")).digest()
    seed = int.from_bytes(seed_bytes[:4], "big")

    perf = build_paired_mxl_scenario(mxl_perf, aligned, scenario, seed, max_measures)

    scen_dir = Path(out_root_s) / f"{piece_id}__{scenario}"
    scen_dir.mkdir(parents=True, exist_ok=True)
    mid_path = scen_dir / "performance.mid"
    raw_wav_path = scen_dir / "_raw.wav"
    final_wav_path = scen_dir / "audio.wav"
    truth_path = scen_dir / "truth.json"

    write_midi_type0(mid_path, perf["notes"], perf["pedal_events"])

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

    processed = apply_acoustic_effects(audio, sr, seed=seed ^ 0x5A5A5A, **perf["fx"])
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
        "sourceMxl": mxl_path.name,
        "scenario": scenario,
        "timelinePath": str(timeline_path.resolve()),
        "audioPath": str(final_wav_path.resolve()),
        "sampleRate": sr,
        "durationMs": duration_ms,
        "totalScoreEvents": len(tl["events"]),
        "simulatedEvents": perf["simulated_events"],
        "alignmentStats": align_stats,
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
        "alignStats": align_stats,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Generate paired MusicXML -> .cmusic Mic Follow benchmark scenarios.")
    ap.add_argument("--mxl-dir", type=Path, required=True, help="Folder of .mxl/.musicxml/.xml files")
    ap.add_argument("--timelines-dir", type=Path, required=True, help="Folder of matching *.timeline.json files from .cmusic")
    ap.add_argument("--out-dir", type=Path, required=True, help="Output folder for generated paired scenarios")
    ap.add_argument("--soundfont", type=str, default=DEFAULT_SOUNDFONT, help="Path to .sf2 SoundFont")
    ap.add_argument("--max-measures", type=int, default=24, help="Max measures per scenario (use 999 for full piece)")
    ap.add_argument("--scenarios", nargs="*", default=PAIRED_SCENARIOS, help="Subset of paired scenarios")
    ap.add_argument("--workers", type=int, default=max(1, min(8, os.cpu_count() or 4)), help="Parallel workers")
    ap.add_argument("--mp3", action="store_true", help="Also export audio.mp3 alongside audio.wav")
    args = ap.parse_args()

    if not Path(args.soundfont).exists():
        print(f"ERROR: SoundFont not found at {args.soundfont}", file=sys.stderr)
        return 1

    args.out_dir.mkdir(parents=True, exist_ok=True)
    mxl_files = sorted(
        list(args.mxl_dir.glob("*.mxl"))
        + list(args.mxl_dir.glob("*.musicxml"))
        + list(args.mxl_dir.glob("*.xml"))
    )

    pairs: List[Tuple[Path, Path]] = []
    for mxl in mxl_files:
        tl = args.timelines_dir / f"{mxl.stem}.timeline.json"
        if not tl.exists():
            print(f"WARNING: No matching timeline for {mxl.name} (expected {tl.name}), skipping")
            continue
        pairs.append((mxl, tl))

    if not pairs:
        print("ERROR: No paired MXL + .timeline.json files found.", file=sys.stderr)
        return 1

    jobs = [
        (str(mxl), str(tl), str(args.out_dir), scen, args.soundfont, args.max_measures, args.mp3)
        for mxl, tl in pairs
        for scen in args.scenarios
    ]

    print(f"Rendering {len(jobs)} paired MusicXML -> .cmusic scenarios ({len(pairs)} pieces x {len(args.scenarios)} scenarios)...")
    results = []
    printed_align = set()
    with concurrent.futures.ProcessPoolExecutor(max_workers=args.workers) as pool:
        for i, info in enumerate(pool.map(render_one_paired, jobs), 1):
            results.append(info)
            pid = info["pieceId"]
            if pid not in printed_align:
                printed_align.add(pid)
                st = info["alignStats"]
                print(
                    f"  Aligned {pid:36s}: MXL {st['mxlEvents']:4d}ev -> CMUSIC [{st['cmusicStart']}..{st['cmusicEnd']}] "
                    f"(exactPitch={st['exactPitchHitPct']}%, pcHit={st['pcHitPct']}%)"
                )
            if i % 18 == 0 or i == len(jobs):
                print(f"  [{i}/{len(jobs)}] rendered {info['id']} ({info['durationSec']}s)")

    total_sec = sum(r["durationSec"] for r in results)
    manifest = {
        "scenarioCount": len(results),
        "totalAudioMinutes": round(total_sec / 60.0, 2),
        "scenarios": results,
    }
    (args.out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print(f"Done! Generated {len(results)} paired scenarios ({manifest['totalAudioMinutes']} min of MusicXML audio) in {args.out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
