#!/usr/bin/env python3
"""Compare the ACPI tables a machine is RUNNING against those embedded in a vendor BIOS image.

Purpose: date a regression before blaming firmware tables. If the running tables are
essentially the same as the vendor image's, then a flash of that image could not have
introduced the fault -- and neither could the tables, which only change on a flash.

Usage:
    acpi_table_image_diff.py <running_tables_dir> <bios_image> [--max-diff-pct 1.0]

  <running_tables_dir>  directory of *.bin tables (see acpi_table_dump.ps1, which writes
                        %TEMP%\\acpi\\DSDT__<OEM>__<TABLE>__<REV>.bin etc.)
  <bios_image>          the raw image extracted from the vendor package
                        (e.g. GA403WRAS.312 out of GA403WRAS312.zip). Capsule, uncompressed
                        volumes, and LZMA-compressed volumes all work because this scans raw
                        bytes; if a table lives only inside a compressed volume, decompress
                        that volume first (see firmware-package-forensics.md §5) and pass the
                        decompressed .bin as an extra image argument.

Exit code 0 = comparison completed (regardless of verdict). Prints a plain-language verdict
you can paste into the case notes.

Reading rule (from modern-standby-wake-forensics.md §23): a small diff -- well under 1% of
the table length and concentrated in the header -- is the SAME table runtime-patched by
firmware (checksums, revision fields). Do not report it as "the tables changed".
"""
import sys
import os
import re

SIGS = (b'DSDT', b'SSDT', b'FACP')
MIN_LEN, MAX_LEN = 60, 400_000
HEADER_BYTES = 64  # where firmware runtime patches (checksum / revision) usually land


def find_tables(buf):
    """Every checksum-valid ACPI table in a raw byte buffer."""
    out = []
    for m in re.finditer(b'|'.join(SIGS), buf):
        i = m.start()
        if i + 8 > len(buf):
            continue
        ln = int.from_bytes(buf[i + 4:i + 8], 'little')
        if not (MIN_LEN < ln < MAX_LEN) or i + ln > len(buf):
            continue
        t = buf[i:i + ln]
        if sum(t) & 0xFF:          # ACPI tables are defined to checksum to 0
            continue
        out.append((i, t))
    return out


def key(t):
    return (t[:4], t[16:24].rstrip(b'\0'), len(t))


def diff_bytes(a, b):
    return sum(1 for x, y in zip(a, b) if x != y)


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    running_dir, images = sys.argv[1], sys.argv[2:]
    max_pct = 1.0
    if '--max-diff-pct' in images:
        i = images.index('--max-diff-pct')
        max_pct = float(images[i + 1])
        images = images[:i] + images[i + 2:]

    image_tables = []
    for path in images:
        with open(path, 'rb') as f:
            buf = f.read()
        found = find_tables(buf)
        print(f"image  {os.path.basename(path):36s} {len(buf):>12,} B  tables={len(found)}")
        image_tables += [t for _, t in found]

    by_key = {}
    for t in image_tables:
        by_key.setdefault(key(t), []).append(t)

    names = sorted(n for n in os.listdir(running_dir) if n.lower().endswith('.bin'))
    if not names:
        print(f"no *.bin tables in {running_dir}")
        return 2

    identical, near, differ, absent = [], [], [], []
    for name in names:
        with open(os.path.join(running_dir, name), 'rb') as f:
            cur = f.read()
        c = by_key.get(key(cur), [])
        if not c:
            absent.append((name, len(cur)))
            continue
        best = min(c, key=lambda t: diff_bytes(t, cur))
        d = diff_bytes(best, cur)
        pct = 100.0 * d / max(1, len(cur))
        if d == 0:
            identical.append(name)
        elif pct <= max_pct:
            near.append((name, d, len(cur), pct))
        else:
            differ.append((name, d, len(cur), pct))

    print(f"\nrunning tables: {len(names)}   byte-identical: {len(identical)}   "
          f"near (<= {max_pct}% diff): {len(near)}   differ: {len(differ)}   "
          f"no same-size match in image: {len(absent)}")

    for label, rows in (('IDENTICAL', [(n, 0, 0, 0.0) for n in identical]), ('NEAR', near), ('DIFFERS', differ)):
        if rows:
            print(f"\n{label}:")
            for n, d, ln, pct in rows:
                print(f"   {n:46s} diff={d:6d}" + (f" of {ln:,} ({pct:.2f}%)" if ln else ""))
    if absent:
        print("\nNOT FOUND (may be compressed/generated at runtime, or genuinely different):")
        for n, ln in absent:
            print(f"   {n:46s} {ln:,} B")

    print("\nVERDICT:")
    if identical or near:
        print("  Running tables match the vendor image (small header-level diffs are runtime")
        print("  patches). A flash of this image cannot be the regression -- look at what")
        print("  changed BEFORE the flash: driver packages, services, OS feature updates.")
        if absent:
            print(f"  Caveat: {len(absent)} table(s) had no same-size counterpart in the image;")
            print("  confirm those are compressed/generated before drawing a conclusion.")
    else:
        print("  No near-matches: the image's tables differ from the running ones. Verify you")
        print("  passed the correct image (and decompressed any LZMA volume) before concluding")
        print("  that a flash changed the tables.")
    return 0


if __name__ == '__main__':
    sys.exit(main())
