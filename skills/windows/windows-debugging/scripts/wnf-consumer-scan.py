#!/usr/bin/env python3
"""Find which Windows binaries publish / consume a WNF state name.

Usage:
    python wnf-consumer-scan.py                      # default: WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX
    python wnf-consumer-scan.py --id1 A3BD3075 --id2 41C6013D
    python wnf-consumer-scan.py --name 0x41C6013DA3BD3075

WNF state names are 8 bytes. Humans quote them as id1/id2 (low dword / high dword),
so the 8-byte value is  (id2 << 32) | id1.  Binaries store the name in native
(little-endian) order, but tables built at compile time sometimes appear reversed,
so both orders are scanned.

Why this matters: naming the WNF state tells you what Windows computes; finding the
*consumer* tells you where the behaviour is enforced. For input suppression the
consumer is hidclass.sys (it imports ExSubscribeWnfStateChange / ExQueryWnfStateData
and no update API), which means the published state is the only control point —
fixing it at win32k is not possible.

Output: one line per hit with module, byte order, file offset, and whether the
module imports a WNF API plus which role that implies.
"""
from __future__ import annotations

import argparse
import os
import struct
import sys

WNF_IMPORTS = {
    # api name -> role hint
    "ExSubscribeWnfStateChange": "subscribe",
    "ExUnsubscribeWnfStateChange": "subscribe",
    "ZwSubscribeWnfStateChange": "subscribe",
    "NtSubscribeWnfStateChange": "subscribe",
    "ExQueryWnfStateData": "query",
    "ZwQueryWnfStateData": "query",
    "NtQueryWnfStateData": "query",
    "NtUpdateWnfStateData": "update",
    "ZwUpdateWnfStateData": "update",
    "ExUpdateWnfStateData": "update",
}

DEFAULT_ID1 = 0xA3BD3075  # WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX
DEFAULT_ID2 = 0x41C6013D


def imports_of(path: str) -> dict[str, str]:
    """Return {wnf api: role} for a PE, empty dict if unreadable."""
    try:
        import pefile  # noqa: WPS433 (optional dependency)
    except ImportError:
        return {}
    try:
        pe = pefile.PE(path, fast_load=True)
        pe.parse_data_directories(
            directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_IMPORT"]]
        )
    except Exception:
        return {}
    found: dict[str, str] = {}
    for entry in getattr(pe, "DIRECTORY_ENTRY_IMPORT", []) or []:
        for imp in entry.imports:
            if not imp.name:
                continue
            api = imp.name.decode(errors="ignore")
            if api in WNF_IMPORTS:
                found[api] = WNF_IMPORTS[api]
    return found


def role_of(imports: dict[str, str]) -> str:
    roles = set(imports.values())
    if "update" in roles:
        return "publisher (updates the state)"
    if roles:
        return "consumer (read-only)"
    return "name present, no WNF api imported (check by hand)"


def scan_file(path: str, pats: tuple[bytes, bytes]) -> list[tuple[str, int]]:
    try:
        with open(path, "rb") as fh:
            raw = fh.read()
    except OSError:
        return []
    hits = []
    for label, pat in (("LE", pats[0]), ("BE", pats[1])):
        start = 0
        while True:
            idx = raw.find(pat, start)
            if idx < 0:
                break
            hits.append((label, idx))
            start = idx + 1
            if len(hits) > 8:
                return hits
    return hits


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--id1", default=f"{DEFAULT_ID1:08X}", help="low dword of the WNF name")
    ap.add_argument("--id2", default=f"{DEFAULT_ID2:08X}", help="high dword of the WNF name")
    ap.add_argument("--name", help="full 8-byte value, e.g. 0x41C6013DA3BD3075 (overrides id1/id2)")
    ap.add_argument("--root", default=r"C:\Windows\System32", help="directory to scan")
    ap.add_argument("--limit", type=int, default=0, help="stop after N hits (0 = all)")
    args = ap.parse_args()

    if args.name:
        name = int(args.name, 16)
    else:
        name = (int(args.id2, 16) << 32) | int(args.id1, 16)

    print(f"WNF name : 0x{name:016X}   id1=0x{name & 0xFFFFFFFF:08X}  id2=0x{name >> 32:08X}")
    pats = (struct.pack("<Q", name), struct.pack(">Q", name))

    targets: list[str] = []
    for root in (args.root, os.path.join(args.root, "drivers")):
        if not os.path.isdir(root):
            continue
        for entry in os.scandir(root):
            if entry.is_file() and entry.name.lower().endswith((".sys", ".dll", ".exe")):
                targets.append(entry.path)

    print(f"scanning {len(targets)} binaries under {args.root} …")
    total = 0
    for path in sorted(targets):
        hits = scan_file(path, pats)
        if not hits:
            continue
        imports = imports_of(path)
        role = role_of(imports)
        for order, off in hits:
            print(f"  HIT {os.path.basename(path):45s} {order} file+0x{off:x}  -> {role}")
            if imports:
                joined = ", ".join(sorted(imports))
                print(f"      imports: {joined}")
            total += 1
            if args.limit and total >= args.limit:
                print("hit limit reached")
                return 0
    if not total:
        print("no binary references this state name — it may be created dynamically by name id")
    return 0


if __name__ == "__main__":
    sys.exit(main())
