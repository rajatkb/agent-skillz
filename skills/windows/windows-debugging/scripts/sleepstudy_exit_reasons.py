#!/usr/bin/env python3
"""Extract Modern Standby sessions from a `powercfg /sleepstudy` HTML report.

The report is a multi-MB HTML shell whose data lives in an embedded JSON blob
keyed `"ScenarioInstances"`. This script bracket-matches that array, parses it,
and prints:

  * one line per session (enter/exit reason, duration, local timestamps)
  * a per-day tally of ExitReason values, so a cut-over (a feature update, a
    driver install, a BIOS flash) is visible at a glance

That before/after tally is the whole point: "every session exited on Input
Mouse until 04:46, then Power Button for every session after" is a dated fact,
not a theory.

Usage:
    python3 sleepstudy_exit_reasons.py ss.html
    python3 sleepstudy_exit_reasons.py ss.html --all          # every row type
    python3 sleepstudy_exit_reasons.py ss.html --since 2026-10-20
    python3 sleepstudy_exit_reasons.py ss.html --type 1,2,6

Generate the input (needs elevation):
    powercfg /sleepstudy /output C:\\Users\\<user>\\AppData\\Local\\Temp\\ss.html

Row `Type` values observed:
    0  = screen on/off span          (EnterReason=MonitorOn, ExitReason=MonitorOff)
    1  = Modern Standby session      <- the one that carries the wake cause
    2  = sleep transition
    6  = hibernate / API sleep
    11 = odd short span

ExitReason strings seen in the wild: Input Mouse, Input Touchpad,
Input Keyboard, Power Button, Transition To Sleep, AC/DC Display Burst,
Hibernate, or Shutdown, Unknown.
"""

import argparse
import collections
import json
import sys

KEY = '"ScenarioInstances":'


def load_sessions(path):
    with open(path, encoding="utf-8", errors="ignore") as fh:
        blob = fh.read()

    i = blob.find(KEY)
    if i < 0:
        sys.exit(f"{path}: no {KEY} blob found - is this a sleepstudy report?")

    start = blob.index("[", i)
    depth = 0
    end = None
    for j in range(start, len(blob)):
        ch = blob[j]
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
            if depth == 0:
                end = j + 1
                break
    if end is None:
        sys.exit("unterminated JSON array in sleepstudy blob")

    return json.loads(blob[start:end])


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("html", help="path to the sleepstudy HTML report")
    ap.add_argument(
        "--type",
        default="1",
        help="comma-separated row Types to print; 'all' for every row (default: 1)",
    )
    ap.add_argument("--since", help="only rows on/after this local date (YYYY-MM-DD)")
    args = ap.parse_args()

    rows = load_sessions(args.html)

    wanted = None
    if args.type.strip().lower() != "all":
        wanted = {int(t) for t in args.type.split(",") if t.strip()}

    def keep(row):
        if wanted is not None and row.get("Type") not in wanted:
            return False
        if args.since and (row.get("EntryTimestampLocal") or "")[:10] < args.since:
            return False
        return True

    selected = [r for r in rows if keep(r)]
    if not selected:
        sys.exit("no matching sessions (try --type all or a wider --since)")

    print(f"{'entry (local)':<19} {'exit (local)':<19} {'dur':>9}  type  enter -> exit")
    print("-" * 96)
    for r in selected:
        dur = (r.get("Duration") or 0) / 1e9
        print(
            f"{r.get('EntryTimestampLocal', '')[:19]:<19} "
            f"{r.get('ExitTimestampLocal', '')[:19]:<19} "
            f"{dur:>8.1f}s  {r.get('Type'):>4}  "
            f"{r.get('EnterReason')} -> {r.get('ExitReason')}"
        )

    # Per-day tally of exit reasons — the cut-over view.
    tally = collections.Counter(
        ((r.get("EntryTimestampLocal") or "")[:10], r.get("ExitReason"))
        for r in selected
    )
    print("\nexit reasons by day")
    print("-" * 40)
    for (day, reason), n in sorted(tally.items()):
        print(f"{day}  {reason:<26} {n}")

    # Consensus before/after hint: does the newest day differ from the rest?
    days = sorted({d for d, _ in tally})
    if len(days) >= 2:
        newest = days[-1]
        new_reasons = {r for (d, r) in tally if d == newest}
        old_reasons = {r for (d, r) in tally if d != newest}
        if new_reasons.isdisjoint(old_reasons):
            print(
                f"\nCUT-OVER: {newest} uses {sorted(new_reasons)} exclusively; "
                f"earlier days use {sorted(old_reasons)}. "
                "Correlate that date with Setup-log package installs / driver dates."
            )


if __name__ == "__main__":
    main()
