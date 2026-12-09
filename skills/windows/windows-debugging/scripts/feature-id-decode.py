#!/usr/bin/env python3
"""
Decode Windows feature-staging overrides into human names.

Two facts this tool encodes (both verified on Win11 26H2 / build 26300.9974):

  1. Registry override keys are NOT raw feature IDs. The kernel derives the key with a
     fixed 32-bit transform:
         key = rol1( bswap(id ^ 0x74161A4E) ^ 0x8FB23D4F ) ^ 0x833EA8FF
     (found by following the "%s\\%lu" path-formatter in ntoskrnl)

  2. Feature NAMES live on disk as embedded JSON in the staging catalogs:
         C:\\Windows\\System32\\featurestaging-ext-10*.dll
     each holding {"<raw id>":"Feature_SomeName", ...} (~9.7k pairs).
     ViVeTool's FeatureDictionary.pfs is a stale 2023 equivalent; don't rely on it
     for recent features.

Input: a text file of "<registryKey> <state>" per line (state 2=on, 1=off), e.g. written by
PowerShell:
    Get-ChildItem 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\FeatureManagement\\Overrides' -Recurse |
      ? { $_.PSChildName -match '^\\d{6,}$' } |
      % { $_.PSChildName + ' ' + (Get-ItemProperty $_.PSPath).EnabledState } |
      Out-File -Encoding ascii C:\\Temp\\featurekeys.txt

Usage:
    python3 feature-id-decode.py /mnt/c/Temp/featurekeys.txt [--filter power|pep|lid|wake]

NOTE: a name in the catalogs does NOT mean the feature exists in this build's store.
      Symbols can survive after the store entry is gone. Always confirm with
      RtlQueryFeatureConfiguration (featstate.exe); rc=0xC0000225 = STATUS_NOT_FOUND.
"""
import glob
import json
import re
import sys

ROT = 0xFFFFFFFF


def rol1(x: int) -> int:
    return ((x << 1) | (x >> 31)) & ROT


def bswap(x: int) -> int:
    return int.from_bytes(x.to_bytes(4, "little"), "big")


def key_from_id(fid: int) -> int:
    t = (fid ^ 0x74161A4E) & ROT
    t = bswap(t)
    t ^= 0x8FB23D4F
    t = rol1(t)
    t ^= 0x833EA8FF
    return t & ROT


def load_names(win_root="/mnt/c/Windows/System32"):
    mapping = {}
    for path in sorted(glob.glob(f"{win_root}/featurestaging-ext-*.dll")):
        raw = open(path, "rb").read()
        for m in re.finditer(rb'\{"\d+":"Feature_[^"]*"(?:,"\d+":"Feature_[^"]*")*\}', raw):
            try:
                mapping.update(json.loads(m.group(0).decode("ascii")))
            except Exception:
                pass
    return {int(k): v for k, v in mapping.items()}


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    src = sys.argv[1]
    filt = None
    if "--filter" in sys.argv:
        filt = re.compile(sys.argv[sys.argv.index("--filter") + 1], re.I)

    names = load_names()
    rev = {key_from_id(fid): (fid, n) for fid, n in names.items()}
    print(f"# {len(names)} named features loaded; {len(rev)} usable names")

    total = named = 0
    rows = []
    for line in open(src, encoding="ascii", errors="ignore"):
        p = line.split()
        if len(p) != 2 or not p[0].isdigit():
            continue
        total += 1
        key = int(p[0])
        state = p[1]
        if key in rev:
            named += 1
            raw_id, name = rev[key]
            if filt and not filt.search(name):
                continue
            tag = {"2": "ON ", "1": "off", "0": "dflt"}.get(state, state)
            rows.append((name, raw_id, key, tag))

    for name, raw_id, key, tag in sorted(rows):
        print(f"  {tag}  id={raw_id:<10d} key={key:<11d} {name}")
    print(f"# {named}/{total} keys decoded to a name")
    return 0


if __name__ == "__main__":
    sys.exit(main())
