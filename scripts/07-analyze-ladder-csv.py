#!/usr/bin/env python3
"""Analyze a speakerguardd v2 engine-watch CSV and optional mic WAV for gate.json rows."""
from __future__ import annotations

import argparse
import csv
import json
import math
import statistics
import subprocess
import sys
from pathlib import Path


def detect_channels(fieldnames: list[str]) -> int:
    idx = 0
    while f"tol{idx}" in fieldnames:
        idx += 1
    return idx


def analyze_csv(csv_path: Path, pre_window: tuple[float, float] = (130.0, 268.0),
                post_window: tuple[float, float] = (280.0, 415.0)) -> dict:
    with csv_path.open(newline="") as f:
        reader = csv.DictReader(f)
        cols = list(reader.fieldnames or [])
        rows = list(reader)

    if not rows:
        raise ValueError(f"CSV has no telemetry rows: {csv_path}")

    nch = detect_channels(cols)
    if nch == 0:
        raise ValueError(f"No tol<n> columns found in {csv_path}")

    t0 = int(rows[0]["mono_ns"])
    health_or = 0
    active_delays: set[int] = set()
    for r in rows:
        health_or |= int(r["health"], 0)
        sd = int(r["sense_delay"])
        if sd >= 0:
            active_delays.add(sd)

    pre_rows = [r for r in rows if pre_window[0] * 1e9 <= (int(r["mono_ns"]) - t0) <= pre_window[1] * 1e9]
    post_rows = [r for r in rows if post_window[0] * 1e9 <= (int(r["mono_ns"]) - t0) <= post_window[1] * 1e9]

    def fval(r: dict, key: str) -> float:
        return float(r[key])

    tol_max = [round(max(fval(r, f"tol{i}") for r in rows), 2) for i in range(nch)]
    tmg_max = [round(max(fval(r, f"tmg{i}") for r in rows), 2) for i in range(nch)]
    pmod_max = [round(max(fval(r, f"pmod{i}") for r in rows), 3) for i in range(nch)]

    tcl_fresh_max = []
    for i in range(nch):
        vals = [fval(r, f"tcl{i}") for r in rows if fval(r, f"clf{i}") > 0.5]
        tcl_fresh_max.append(round(max(vals), 2) if vals else None)

    gain_min_db = []
    for i in range(nch):
        gmin = min(fval(r, f"g{i}") for r in rows)
        gain_min_db.append(round(20.0 * math.log10(gmin), 2) if gmin > 0 else None)

    r_pre = []
    r_post = []
    for i in range(nch):
        v_pre = [fval(r, f"r{i}") for r in pre_rows if fval(r, f"clf{i}") > 0.5]
        v_post = [fval(r, f"r{i}") for r in post_rows if fval(r, f"clf{i}") > 0.5]
        r_pre.append(round(statistics.median(v_pre), 3) if v_pre else None)
        r_post.append(round(statistics.median(v_post), 3) if v_post else None)

    return {
        "records": len(rows),
        "channels": nch,
        "health_or": f"0x{health_or:x}",
        "sense_delay_min": min(active_delays) if active_delays else None,
        "sense_delay_max": max(active_delays) if active_delays else None,
        "tol_max_c": tol_max,
        "tmg_max_c": tmg_max,
        "pmod_max_w": pmod_max,
        "tcl_fresh_max_c": tcl_fresh_max,
        "gain_min_db": gain_min_db,
        "r_median_pre_kill_ohm": r_pre,
        "r_median_post_kill_ohm": r_post,
    }


def analyze_mic_windows(mic_wav: Path) -> dict[str, dict[str, str]]:
    windows = [
        ("step_0.30", 10, 45),
        ("step_0.60", 70, 45),
        ("step_1.00_pre_kill", 130, 130),
        ("step_1.00_post_kill", 285, 125),
    ]
    out: dict[str, dict[str, str]] = {}
    for label, start, dur in windows:
        p = subprocess.run(
            ["sox", str(mic_wav), "-n", "trim", str(start), str(dur), "stats"],
            capture_output=True, text=True,
        )
        rms = peak = None
        for line in p.stderr.splitlines():
            if "RMS lev dB" in line:
                rms = line.split()[-1]
            elif "Pk lev dB" in line:
                peak = line.split()[-1]
        out[label] = {"rms_dbfs": rms, "peak_dbfs": peak}
    return out


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("csv", type=Path, help="Path to engine-watch CSV")
    ap.add_argument("--mic", type=Path, help="Optional built-in mic WAV for slider RMS")
    ap.add_argument("--json", action="store_true", help="Emit JSON output")
    args = ap.parse_args(argv)

    summary = analyze_csv(args.csv)
    if args.mic and args.mic.is_file():
        summary["mic_windows"] = analyze_mic_windows(args.mic)

    if args.json:
        print(json.dumps(summary, indent=2))
    else:
        print(f"Records: {summary['records']} ({summary['channels']}ch), "
              f"health_or={summary['health_or']}, "
              f"sense_delay={summary['sense_delay_min']}..{summary['sense_delay_max']}")
        print(f"  tol max (C):        {summary['tol_max_c']}")
        print(f"  tcl fresh max (C):  {summary['tcl_fresh_max_c']}")
        print(f"  tmg max (C):        {summary['tmg_max_c']}")
        print(f"  pmod max (W):       {summary['pmod_max_w']}")
        print(f"  gain min (dB):      {summary['gain_min_db']}")
        print(f"  R pre-kill (ohm):   {summary['r_median_pre_kill_ohm']}")
        print(f"  R post-kill (ohm):  {summary['r_median_post_kill_ohm']}")
        if "mic_windows" in summary:
            print(f"  mic windows:        {summary['mic_windows']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
