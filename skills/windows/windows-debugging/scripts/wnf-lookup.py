#!/usr/bin/env python3
"""Decode a WNF state name from a kernel binary address, or from a raw 8-byte qword.

WNF state names are 8-byte values stored in .rdata; kernel code loads them with
`lea rcx,[rip+...]` before calling ZwUpdateWnfStateData. Layout:

    id1 = value & 0xFFFFFFFF      (low dword)
    id2 = value >> 32             (high dword)

Public name lists print them as `id2 || id1`, e.g.
    41C6013DA3BD3075  ->  WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX

Usage:
    python wnf-lookup.py 0x41C6013DA3BD3075
    python wnf-lookup.py 0x41C6013DA3BD3075 --list /tmp/Wnf.txt
    python wnf-lookup.py --from-binary /mnt/c/Windows/System32/ntoskrnl.exe --va 0x1400207c8
"""
import argparse
import struct
import sys


def read_at(binary, va):
    try:
        import pefile
    except ImportError:
        sys.exit("pefile is required for --from-binary (pip install pefile)")
    pe = pefile.PE(binary, fast_load=True)
    base = pe.OPTIONAL_HEADER.ImageBase
    rva = va - base
    for s in pe.sections:
        if s.VirtualAddress <= rva < s.VirtualAddress + s.Misc_VirtualSize:
            off = s.PointerToRawData + (rva - s.VirtualAddress)
            with open(binary, "rb") as f:
                f.seek(off)
                raw = f.read(8)
            if len(raw) != 8:
                sys.exit(f"short read at file offset 0x{off:x}")
            return struct.unpack("<Q", raw)[0]
    sys.exit(f"VA 0x{va:x} is not mapped in {binary}")


def lookup(id1, id2, path):
    key = f"{id2:08X}{id1:08X}"
    try:
        with open(path, encoding="utf-8", errors="ignore") as f:
            for line in f:
                if line.strip().upper().startswith(key):
                    return line.strip()
    except OSError as exc:
        return f"(cannot read {path}: {exc})"
    return "(not found in list)"


def main():
    ap = argparse.ArgumentParser(description="Decode WNF state names")
    ap.add_argument("value", nargs="?", help="8-byte qword as hex, e.g. 0x41C6013DA3BD3075")
    ap.add_argument("--from-binary", help="kernel/PE image to read the name from")
    ap.add_argument("--va", help="hex VA of the state name inside that image")
    ap.add_argument("--list", dest="lst", help="path to a Wnf.txt name list (rbmm/WnfNames)")
    args = ap.parse_args()

    if args.from_binary and args.va:
        value = read_at(args.from_binary, int(args.va, 16))
    elif args.value:
        value = int(args.value, 16)
    else:
        ap.error("provide a hex qword, or --from-binary together with --va")

    id1 = value & 0xFFFFFFFF
    id2 = (value >> 32) & 0xFFFFFFFF
    print(f"value = 0x{value:016X}")
    print(f"id1   = {id1:08X}")
    print(f"id2   = {id2:08X}")
    if id2 == 0x41C6013D:
        print("note  : id2 41C6013D = power (PO) state family")
    if args.lst:
        print("entry =", lookup(id1, id2, args.lst))
    else:
        print("hint  : add --list <Wnf.txt> to resolve the name and description")


if __name__ == "__main__":
    main()
