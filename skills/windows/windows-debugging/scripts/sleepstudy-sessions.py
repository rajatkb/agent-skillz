#!/usr/bin/env python3
"""Parse a `powercfg /sleepstudy` HTML report into a per-session state table.

Why: the sleepstudy embeds Windows' OWN view of each standby session, including
EventLog.InputSuppressionState and EventLog.LidState. That makes it the cheapest way to show
"suppression engaged while lid opened" across many dates -- i.e. a documented-precondition
violation -- without any tracing or administrator rights.

Usage:
    powercfg /sleepstudy /output C:\\Users\\<u>\\spr.html      # run elevated once
    python3 sleepstudy-sessions.py /mnt/c/Users/<u>/spr.html [--since 2026-10-27] [--tsv]

Output columns:
    entry(local)  suppression  lid  austerity  exit reason  dark(min)

Notes:
  * The HTML is one big JS literal; sessions are objects beginning
    {"Type":<n>,"SessionId":<n>}. Splitting on that is far more robust than trying to
    json.loads the whole file (it is not valid JSON: single-quoted values, trailing blobs).
  * Values appear both quoted ("Engaged") and bare (0/false) -- handle both.
  * A missing key prints as ''. Do not read '' as "no suppression"; it means the session
    did not record that field.
"""
import re
import sys

KV = lambda key: re.compile(
    r'"Key":"(?:EventLog|Info|Settings)\.' + re.escape(key) + r'","Value":"?([^",}]*)"?'
)


def parse(path):
    html = open(path, encoding="utf-8", errors="ignore").read()
    chunks = re.split(r'\{"Type":\d+,"SessionId":', html)
    rows = []
    for c in chunks[1:]:
        m = re.search(r'"EntryTimestampLocal":"([^"]+)"', c)
        if not m:
            continue

        def kv(key):
            mm = KV(key).search(c)
            return mm.group(1).strip().strip("'") if mm else ""

        ex = re.search(r'"ExitReason":"([^"]*)"', c)
        dur = re.search(r'"Duration":(\d+)', c)
        rows.append(
            {
                "entry": m.group(1)[:19].replace("T", " "),
                "suppression": kv("InputSuppressionState"),
                "lid": kv("LidState"),
                "austerity": kv("AusterityMode"),
                "exit": ex.group(1) if ex else "",
                "dark_min": int(dur.group(1)) / 1e7 / 60 if dur else 0.0,
            }
        )
    return rows


def main():
    positional, since = [], None
    it = iter(sys.argv[1:])
    for a in it:
        if a == "--since":
            since = next(it, None)
        elif not a.startswith("--"):
            positional.append(a)
    if not positional:
        print(__doc__)
        return 2
    rows = parse(positional[0])
    if since:
        rows = [r for r in rows if r["entry"] >= since]
    hdr = f"{'entry (local)':19s} {'suppression':12s} {'lid':9s} {'aust':5s} {'exit reason':24s} dark(m)"
    print(hdr)
    print("-" * len(hdr))
    for r in rows:
        print(
            f"{r['entry']:19s} {r['suppression']:12s} {r['lid']:9s} "
            f"{r['austerity']:5s} {r['exit'][:24]:24s} {r['dark_min']:6.1f}"
        )
    # one-line verdict helper
    viol = [r for r in rows if r["suppression"] == "Engaged" and r["lid"] == "Opened"]
    if viol:
        print(
            f"\n!! {len(viol)} session(s) with InputSuppressionState=Engaged while LidState=Opened"
            f" -- first {viol[0]['entry']}, last {viol[-1]['entry']}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
