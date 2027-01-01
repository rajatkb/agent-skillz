#!/usr/bin/env python3
"""Measure voice-turn latency from the Hermes agent log.

Pairs each `Silence detected (...)` line with the next `Transcribed ...` line
for the same utterance and prints: silence-window value (from the log line),
detect->transcript processing time, and transcript size. Also prints the
tail of the moonshine daemon log (per-request inference seconds) when present.

Usage:  python3 voice_latency.py [--log ~/.hermes/logs/agent.log] [-n 15]
"""
import argparse
import os
import re
import sys

LINE = re.compile(r"^(\d{4}-\d{2}-\d{2}) (\d{2}):(\d{2}):(\d{2}),(\d{3}) \w+ (.*)$")


def secs(date, hh, mm, ss, ms):
    # date ignored: sessions in one log file are same-day / short-lived
    return int(hh) * 3600 + int(mm) * 60 + int(ss) + int(ms) / 1000.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", default=os.path.expanduser("~/.hermes/logs/agent.log"))
    ap.add_argument("-n", type=int, default=15, help="show last N paired utterances")
    args = ap.parse_args()

    try:
        lines = open(args.log, errors="ignore").read().splitlines()
    except OSError as e:
        print(f"cannot read {args.log}: {e}", file=sys.stderr)
        return 1

    rows = []
    pending = None  # (t_epoch, silence_val, date, hh, mm, ss, ms)
    for l in lines:
        m = LINE.match(l)
        if not m:
            continue
        date, hh, mm, ss, ms, rest = m.groups()
        t = secs(date, hh, mm, ss, ms)
        if "Silence detected" in rest:
            val = re.search(r"\(([\d.]+)s\)", rest)
            pending = (t, val.group(1) if val else "?", f"{hh}:{mm}:{ss},{ms}")
        elif "Transcribed " in rest and "command STT provider" in rest and pending:
            chars = re.search(r"\((\d+) chars\)", rest)
            dt = t - pending[0]
            rows.append((pending[2], pending[1], dt, int(chars.group(1)) if chars else 0))
            pending = None
        elif "continuous transcribe ->" in rest and pending:
            # patched INFO line can also close the pair (empty transcripts)
            m2 = re.search(r"success=(\w+) text_chars=(\d+)", rest)
            dt = t - pending[0]
            if m2:
                rows.append((pending[2], pending[1], dt, -int(m2.group(2))))
            pending = None

    if not rows:
        print("no paired Silence detected -> Transcribed lines found")
        return 0

    print(f"{'detect@':<14} {'silence':>7} {'proc(s)':>8} {'chars':>6}")
    for det, sil, dt, chars in rows[-args.n:]:
        label = str(chars) if chars >= 0 else f"empty"
        print(f"{det:<14} {sil:>6}s {dt:8.2f} {label:>6}")

    vads = [float(r[1]) for r in rows if r[1] != "?"]
    procs = [r[2] for r in rows]
    if vads:
        print(f"\nsilence window in force: {sorted(set(vads))}  | processing: "
              f"min {min(procs):.2f}s  median {sorted(procs)[len(procs)//2]:.2f}s  max {max(procs):.2f}s")
        print(f"user-perceived (silence window + processing) ~= {vads[-1] + sorted(procs)[len(procs)//2]:.1f}s")

    dlog = os.path.expanduser("~/.cache/moonshine-stt.log")
    if os.path.exists(dlog):
        tail = open(dlog, errors="ignore").read().splitlines()[-3:]
        print("\ndaemon log tail:")
        for t in tail:
            print("  " + t)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
