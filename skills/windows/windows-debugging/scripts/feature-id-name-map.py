#!/usr/bin/env python3
"""Name Windows feature-staging overrides (registry keys) back to Feature_* names.

Usage:
  # 1) snapshot overrides first (in this skill: scripts/feature-override-snapshot.ps1,
  #    writes lines of "<key> <EnabledState>")
  python3 feature-id-name-map.py --snapshot /mnt/c/Temp/kd/featureids.txt --filter power

  # 2) or just dump the ID->name catalog
  python3 feature-id-name-map.py --dump

Why this exists: the registry stores overrides under h(raw_id), a transformed number, and
ntoskrnl's runtime table is keyed by GUID — neither is human-readable. The only local source of
names is the JSON catalog embedded in C:\\Windows\\System32\\featurestaging-ext-1*.dll.
See references/windows-feature-staging-ids.md for the full write-up.
"""
import argparse
import glob
import json
import re
import sys

DEFAULT_DLL_GLOB = '/mnt/c/Windows/System32/featurestaging-ext-*.dll'
DEFAULT_FILTER = r'power|display|pep|standby|sleep|wake|lid|suppress|idle|monitor|clamshell'


def rol(x, n):
    return ((x << n) | (x >> (32 - n))) & 0xFFFFFFFF


def bswap(x):
    return int.from_bytes(x.to_bytes(4, 'little'), 'big')


def h(x):
    """raw feature id -> registry override key (verified transform)."""
    t = (x ^ 0x74161A4E) & 0xFFFFFFFF
    t = bswap(t)
    t ^= 0x8FB23D4F
    t = rol(t, 1)          # kernel encodes this as `ror ebx, 0xFF`
    t ^= 0x833EA8FF
    return t


def load_catalog(pattern=DEFAULT_DLL_GLOB):
    mapping = {}
    blob = re.compile(rb'\{"\d+":"Feature_[^"]*"(?:,"\d+":"Feature_[^"]*")*\}')
    for f in sorted(glob.glob(pattern)):
        raw = open(f, 'rb').read()
        for m in blob.finditer(raw):
            try:
                mapping.update(json.loads(m.group(0).decode('ascii')))
            except Exception:
                pass
    return mapping


def load_snapshot(path):
    out = {}
    with open(path, encoding='ascii', errors='ignore') as fh:
        for line in fh:
            parts = line.split()
            if len(parts) == 2 and parts[0].isdigit():
                out[int(parts[0])] = parts[1]
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--snapshot', help='file of "<key> <EnabledState>" lines')
    ap.add_argument('--filter', default=DEFAULT_FILTER, help='regex over feature names')
    ap.add_argument('--dump', action='store_true', help='print the full ID->name catalog')
    ap.add_argument('--dll-glob', default=DEFAULT_DLL_GLOB)
    args = ap.parse_args()

    mapping = load_catalog(args.dll_glob)
    if not mapping:
        sys.exit('no feature catalogs parsed — check --dll-glob')
    print(f'catalog: {len(mapping)} feature ids', file=sys.stderr)

    if args.dump or not args.snapshot:
        for k in sorted(mapping, key=int):
            print(f'{int(k):>10d}  key={h(int(k)):<11d}  {mapping[k]}')
        return

    rev = {h(int(k)): (int(k), v) for k, v in mapping.items()}
    snap = load_snapshot(args.snapshot)
    named = sum(1 for k in snap if k in rev)
    print(f'overrides: {len(snap)} total, {named} named', file=sys.stderr)

    kw = re.compile(args.filter, re.I)
    for state, label in (('2', 'ENABLED'), ('1', 'DISABLED')):
        rows = [(rev[k][0], rev[k][1]) for k, v in snap.items()
                if v == state and k in rev and kw.search(rev[k][1])]
        print(f'\n=== {label} (state={state}) matching /{args.filter}/ : {len(rows)} ===')
        for raw, name in sorted(rows):
            print(f'  raw={raw:>9d}  key={h(raw):<11d} {name}')

    unnamed = [k for k in snap if k not in rev]
    if unnamed:
        print(f'\n{len(unnamed)} overrides have no name in these catalogs '
              f'(other staging sets exist); rerun with --dump to eyeball ids', file=sys.stderr)


if __name__ == '__main__':
    main()
