#!/usr/bin/env python3.11
"""Run cua-driver MCP tool calls inside ONE persistent stdio MCP session.

Why: cua-driver's get_window_state element_tokens (`<snapshot_id>:<N>`) are
scoped to the MCP session/transport. One-shot `cua-driver call ...` invocations
are separate sessions, so a token captured via one CLI call is refused with
`stale_element_token` in the next. This helper keeps one `cua-driver mcp`
process and runs the whole get_window_state -> click sequence in it.

Usage:
  python3.11 cua_session.py '<json array of [tool, args]>'
  python3.11 cua_session.py '[["get_window_state",{"pid":8480,"window_id":1443746}]]'

Options:
  --shot-prefix DIR   where to write PNGs decoded from screenshots
                      (default: /tmp; files cua-shot-<n>.png)
  --save PATH         write the LAST screenshot PNG to PATH
  --full              print full structured JSON per call (default: summary)
"""
import argparse
import glob
import base64
import json
import os
import queue
import subprocess
import sys
import threading
import time

def _default_exe() -> str:
    hits = sorted(glob.glob(os.path.expanduser("~/.hermes/cua-driver/*/cua-driver.exe")))
    return hits[-1] if hits else os.path.expanduser("~/.hermes/cua-driver/cua-driver.exe")

EXE = os.environ.get("CUA_DRIVER_EXE") or _default_exe()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("actions", help="JSON array [[tool, args], ...]")
    ap.add_argument("--shot-prefix", default="/tmp")
    ap.add_argument("--save", default=None)
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--timeout", type=float, default=120.0)
    a = ap.parse_args()

    actions = json.loads(a.actions)
    if isinstance(actions, dict):  # tolerate {"actions": [...]}
        actions = actions["actions"]

    p = subprocess.Popen([EXE, "mcp"], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         text=True, bufsize=1)
    q = queue.Queue()
    threading.Thread(
        target=lambda: [q.put(l) for l in p.stdout if l.strip()], daemon=True
    ).start()

    def rq(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    def rd(mid, timeout=a.timeout):
        end = time.time() + timeout
        while time.time() < end:
            try:
                d = json.loads(q.get(timeout=max(0.1, end - time.time())))
            except queue.Empty:
                break
            if d.get("id") == mid:
                return d
        raise TimeoutError(f"no MCP response for id {mid}")

    rq({"jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                   "clientInfo": {"name": "hermes-skill-cua-session",
                                  "version": "0.1"}}})
    rd(1)
    rq({"jsonrpc": "2.0", "method": "notifications/initialized"})

    shot_n = 0
    last_png = None
    for i, item in enumerate(actions, start=2):
        tool, args = item[0], (item[1] if len(item) > 1 else {})
        rq({"jsonrpc": "2.0", "id": i, "method": "tools/call",
            "params": {"name": tool, "arguments": args}})
        d = rd(i)
        res = d.get("result", {}) or {}
        sc = res.get("structuredContent")
        txt = ""
        for c in res.get("content", []) or []:
            if c.get("type") == "text":
                txt = c.get("text", "")
        print(f"== {tool} #{i}")
        if a.full and sc:
            print(json.dumps(sc)[:4000])
        elif sc:
            print(json.dumps(sc)[:600])
        elif txt:
            print(txt[:1500])
        png_b64 = (sc or {}).get("screenshot_png_b64") if isinstance(sc, dict) else None
        if not png_b64:
            for c in res.get("content", []) or []:
                if c.get("type") == "image" and c.get("data"):
                    png_b64 = c["data"]
                    break
        if png_b64:
            shot_n += 1
            path = os.path.join(a.shot_prefix, f"cua-shot-{shot_n}.png")
            with open(path, "wb") as f:
                f.write(base64.b64decode(png_b64))
            last_png = path
            print(f"-- screenshot saved: {path}")

    if a.save and last_png:
        with open(a.save, "wb") as f:
            f.write(open(last_png, "rb").read())
        print(f"last screenshot -> {a.save}")

    try:
        p.terminate()
    except Exception:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
