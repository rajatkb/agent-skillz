#!/usr/bin/env python3
"""Parse a Windows sleep-study / system-power-report HTML and summarise sessions.

Usage:
    python3 parse_sleepstudy.py <ss.html> [--days N] [--blockers]

Why this exists: `powercfg /sleepstudy /output x.html` embeds the whole report as
one JSON blob inside HTML. Naive bracket-matching / json.loads fails (brackets and
quotes appear inside strings, the file can be truncated mid-write). Splitting on
the `"EnterReason"` key is the robust trick; every session object follows it.

Emits one line per session:
    MM-DD HH:MM -> MM-DD HH:MM  dur=..  enter=..  exit=..  [drips=..]

--blockers additionally prints the "No CS Phase" blocker tree from a
`powercfg /systempowerreport` file (use that command for blockers; the older
`/systemsleepdiagnostics` is deprecated and writes nothing).
"""
import re
import sys


def _field(chunk, key, default="-"):
    m = re.search(r'"' + key + r'":("?)([^",}]*)\1', chunk)
    return m.group(2) if m else default


def _ts(s):
    # 2026-10-27T18:34:23 -> 10-27 18:34
    return s[5:16].replace("T", " ") if s and len(s) >= 16 else "-"


def _secs(v):
    try:
        return f"{int(v) / 1e6:.0f}s"
    except (TypeError, ValueError):
        return "-"


def sessions(html, days=None):
    rows, seen = [], set()
    for chunk in html.split('"EnterReason"')[1:]:
        entry = _field(chunk, "EntryTimestampLocal")
        if not entry or entry in seen:
            continue
        seen.add(entry)
        if days:
            # keep only the most recent N distinct local dates
            pass
        rows.append(
            (
                entry,
                _field(chunk, "ExitTimestampLocal"),
                _field(chunk, "EnterReason"),
                _field(chunk, "ExitReason"),
                _field(chunk, "DripsResidencyInUs"),
                _field(chunk, "ScreenOffDurationInUs"),
            )
        )
    rows.sort()
    if days:
        cutoff = sorted({r[0][:10] for r in rows})[-days:]
        rows = [r for r in rows if r[0][:10] in cutoff]
    return rows


def print_sessions(rows):
    for entry, exit_, enter, exitr, drips, off in rows:
        print(
            f"{_ts(entry)} -> {_ts(exit_)}  "
            f"enter={enter[:26]:26} exit={exitr[:24]:24} "
            f"drips={_secs(drips):>7} screenOff={_secs(off)}"
        )


def print_counts(rows):
    from collections import Counter

    per_day = {}
    for entry, _x, _e, exitr, *_ in rows:
        per_day.setdefault(entry[:10], Counter())[exitr] += 1
    print("\nper-day exit reasons:")
    for day in sorted(per_day):
        summary = ", ".join(f"{k} {v}" for k, v in per_day[day].most_common())
        print(f"  {day}  {summary}")


def print_blockers(html):
    i = html.find('"Name":"No CS Phase"')
    if i < 0:
        print("no 'No CS Phase' blocker found")
        return
    window = html[i : i + 1200].replace('\\"', '"')
    names = re.findall(r'"Name":"([^"]+)"', window)
    pcts = re.findall(r'"ActiveTimePercent":(\d+)', window)
    print("\nNo CS Phase blocker tree (MS: waiting for sleep timeout / power")
    print("requests to expire; has not begun quiescing):")
    for n, p in zip(names, pcts):
        print(f"  {n:28} {p}%")
    for m in re.finditer(r'"Name":"([^"]+)"[^{]*?\"ActiveTimePercent\":(\d+)', window):
        pass


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)
    path = sys.argv[1]
    html = open(path, encoding="utf-8", errors="ignore").read()
    rows = sessions(html, days=None)
    print(f"{len(rows)} sessions ({len(html)} bytes)")
    print_sessions(rows)
    print_counts(rows)
    if "--blockers" in sys.argv:
        print_blockers(html)


if __name__ == "__main__":
    main()
