#!/usr/bin/env python3
"""Locate a Windows power-policy value name inside ntoskrnl.exe and find its code xrefs.

Why: Modern Standby decisions (input suppression, display-on, clamshell) are made by a
string-keyed policy table in ntoskrnl.exe. Nothing in user mode exposes those decisions, but
the table, the storage slots and the gate logic are all readable offline.

Usage:
    kernel-policy-xref.py <binary> <ValueName> [--objdump PATH] [--no-disasm]

Example:
    kernel-policy-xref.py /mnt/c/Windows/System32/ntoskrnl.exe EnableInputSuppression

Stdlib only. Needs llvm-objdump or objdump on PATH for step 3 (skip with --no-disasm).

Notes baked in from experience:
  * Do NOT use capstone for full-section disassembly of kernel images: Cs.disasm() stops at the
    first invalid byte and returns zero xrefs (a false negative that reads as "unreferenced").
  * Policy records are stride 0x28: {key_path_ptr, value_name_ptr, storage_ptr, 0, 0}.
  * The storage dword reads 0xFFFFFFFF in the file = "not yet initialised"; the compiled
    default lives in code, not in data.
"""
import struct
import subprocess
import sys
import tempfile
import os
import re


def parse_pe(data):
    if data[:2] != b"MZ":
        raise SystemExit("not a PE file")
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    if data[e_lfanew:e_lfanew + 4] != b"PE\0\0":
        raise SystemExit("missing PE signature")
    coff = e_lfanew + 4
    nsec = struct.unpack_from("<H", data, coff + 2)[0]
    size_opt = struct.unpack_from("<H", data, coff + 16)[0]
    opt = coff + 20
    magic = struct.unpack_from("<H", data, opt)[0]
    if magic == 0x20B:
        image_base = struct.unpack_from("<Q", data, opt + 24)[0]
    elif magic == 0x10B:
        image_base = struct.unpack_from("<I", data, opt + 28)[0]
    else:
        raise SystemExit("unknown optional-header magic 0x%x" % magic)
    secs = []
    tbl = opt + size_opt
    for i in range(nsec):
        o = tbl + i * 40
        name = data[o:o + 8].rstrip(b"\0").decode("ascii", "replace")
        vsize, va, rsize, raw = struct.unpack_from("<IIII", data, o + 8)
        secs.append({"name": name, "va": va, "vsize": vsize, "raw": raw, "rsize": rsize})
    return image_base, secs


def off_to_rva(secs, off):
    for s in secs:
        if s["raw"] <= off < s["raw"] + s["rsize"]:
            return s["va"] + (off - s["raw"]), s["name"]
    return None, None


def rva_to_off(secs, rva):
    for s in secs:
        if s["va"] <= rva < s["va"] + max(s["vsize"], s["rsize"]):
            return s["raw"] + (rva - s["va"])
    return None


def wide_string(data, secs, va, image_base):
    o = rva_to_off(secs, va - image_base)
    if o is None:
        return None
    end = o
    while end + 1 < len(data) and data[end:end + 2] != b"\0\0":
        end += 2
    try:
        return data[o:end].decode("utf-16-le")
    except UnicodeDecodeError:
        return None


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    path, name = sys.argv[1], sys.argv[2]
    objdump = "llvm-objdump"
    disasm = True
    if "--no-disasm" in sys.argv:
        disasm = False
    if "--objdump" in sys.argv:
        objdump = sys.argv[sys.argv.index("--objdump") + 1]

    data = open(path, "rb").read()
    image_base, secs = parse_pe(data)
    print("image base : 0x%x" % image_base)
    print("size       : %.1f MB" % (len(data) / 1048576.0))

    needle = name.encode("utf-16-le")
    offs = [m.start() for m in re.finditer(re.escape(needle), data)]
    if not offs:
        raise SystemExit("value name not found (UTF-16LE): %s" % name)
    print("\nstring hits:")
    vas = []
    for off in offs:
        rva, sec = off_to_rva(secs, off)
        if rva is None:
            continue
        va = image_base + rva
        vas.append(va)
        print("  file 0x%x  section %-8s  VA 0x%x" % (off, sec, va))
        if sec in ("INIT", "INITDATA"):
            print("      (INIT section: policy read at boot; code is discarded afterwards)")

    # 1) policy-record table entries: 8-byte pointers to the string
    print("\npolicy records (stride 0x28, 8-byte pointer to the name):")
    for va in vas:
        ptr = struct.pack("<Q", va)
        for m in re.finditer(re.escape(ptr), data):
            loc = m.start()
            print("  record @ file 0x%x" % loc)
            for back in (0, 8, 16):
                s = loc - back
                if s < 0:
                    continue
                vals = [struct.unpack_from("<Q", data, s + i * 8)[0] for i in range(5)]
                if vals[1] == va or vals[2] == va:
                    print("    struct @ 0x%x: %s" % (
                        s, ", ".join("0x%x" % v for v in vals)))
                    for i, v in enumerate(vals):
                        if i in (0, 1) and image_base <= v < image_base + len(data):
                            s_txt = wide_string(data, secs, v, image_base)
                            if s_txt and s_txt.isprintable():
                                print("      [%d] \"%s\"" % (i, s_txt))
                        if i == 2 and image_base <= v < image_base + len(data):
                            o = rva_to_off(secs, v - image_base)
                            if o:
                                print("      [2] storage dword = 0x%08x %s" % (
                                    struct.unpack_from("<I", data, o)[0],
                                    "(0xffffffff = not-initialised sentinel)"))
                    break

    if not disasm:
        return

    # 2) code xrefs via llvm-objdump (annotates RIP-relative targets as `# 0x...`)
    print("\ndisassembling with %s (this takes ~10-20 s on ntoskrnl)..." % objdump)
    tmp = tempfile.NamedTemporaryFile("w+", suffix=".asm", delete=False)
    try:
        cmd = [objdump, "-d", "--no-show-raw-insn", "--x86-asm-syntax=intel", path]
        if "llvm-objdump" not in os.path.basename(objdump):
            cmd = [objdump, "-d", "-M", "intel", path]
        subprocess.run(cmd, stdout=tmp, stderr=subprocess.DEVNULL, check=False)
        tmp.flush()
        targets = ["0x%x" % v for v in vas]
        # storage slots discovered above are the more useful search keys
        found = 0
        with open(tmp.name, encoding="utf-8", errors="ignore") as fh:
            for i, line in enumerate(fh, 1):
                if any(t in line for t in targets):
                    print("  line %d: %s" % (i, line.rstrip()))
                    found += 1
                    if found >= 40:
                        print("  ... (truncated)")
                        break
        if not found:
            print("  no annotated xrefs found.")
            print("  If you expected hits: search for the STORAGE VA printed above instead,")
            print("  and make sure the disassembler is llvm-objdump (it annotates targets).")
    finally:
        name_tmp = tmp.name
        tmp.close()
        try:
            os.unlink(name_tmp)
        except OSError:
            pass


if __name__ == "__main__":
    main()
