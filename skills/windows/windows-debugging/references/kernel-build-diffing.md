# Diffing Windows kernel builds — answering *"what was different before?"*

Use when behaviour regresses after an update and the user demands the difference rather than
another workaround. There are only two possible answers — **code changed** or **state/flag
changed** — and both are settled with binaries already on the disk, no debugger, no reboot.

---

## 1. WinSxS keeps the previous kernels — the pre-regression binary is still there

`C:\Windows\WinSxS\amd64_microsoft-windows-os-kernel_31bf3856ad364e35_10.0.26100.<build>_none_<hash>\ntoskrnl.exe`

```powershell
Get-ChildItem 'C:\Windows\WinSxS' -Recurse -Filter 'ntoskrnl.exe' -EA SilentlyContinue |
  ForEach-Object { $_.VersionInfo.FileVersion + '  ' + $_.LastWriteTime.ToString('yyyy-MM-dd') + '  ' + $_.FullName }
```

Real case (GA403WR, regression began 2026-10-27):

| build | date | role |
|---|---|---|
| `10.0.26100.9711` | 2026-10-14 | **pre-regression** — what was running when it still worked |
| `10.0.26100.9818` | 2026-10-30 | after |
| `10.0.26100.9974` | 2026-11-12 | current |

Copy them somewhere writable (`C:\Temp\kd\k\`) and analyse from WSL under `/mnt/c/Temp/kd/k/`.

## 2. First check: did *any* file change in the regression window?

```powershell
$s=[datetime]'2026-10-27 04:00'; $e=[datetime]'2026-10-27 06:00'
Get-ChildItem 'C:\Windows\System32' -File -EA SilentlyContinue | Where-Object { $_.LastWriteTime -ge $s -and $_.LastWriteTime -le $e }
Get-ChildItem 'C:\Windows\System32\drivers' -File -EA SilentlyContinue | Where-Object { $_.LastWriteTime -ge $s -and $_.LastWriteTime -le $e }
```

**Empty result is a finding, not a failed probe.** Here it proved the 26H2 enablement installed
zero binaries — so the change was a build/feature-flag flip, and hunting for "the new code" was
never going to work. State that before disassembling anything.

## 3. Diff one function, never the whole binary

A 13 MB kernel disassembles to ~126 MB of text (`llvm-objdump -d --no-show-raw-insn
--x86-asm-syntax=intel`, 1–3 min, run it in the background with `notify_on_complete`). Whole-file
diffing is noise; anchor on a landmark and compare locally:

**a. Landmark → VA.** Find a known 8-byte constant (a WNF state name) or a known global, convert
file offset → VA with `pefile` sections. Example: the input-suppress WNF name sits at file
`0x208c8` → VA `0x1400208c8` in 9711, file `0x207c8` → VA `0x1400207c8` in 9974.

**b. VA → function.** `grep -n "<VA>" <asm>`; the `lea rcx,[rip+…]` at the publish site identifies
the function. Walk back to the `int3` boundary for the prologue.

**c. Compare structurally, not by address.** For each build record: the ordered condition list,
the state values produced, the number/addresses of callers, the compiled default of key bytes,
and the count of references to key globals.

```bash
grep -c "call.*0x<gate_start>" nt_9711.asm     # callers: same count == same call graph
grep -n "140e0b579" nt9711.asm                 # 10 reference sites, same relative layout
```

## 4. The result that ends the loop: identical code ⇒ the difference is a runtime value

Measured between 9711 (pre) and 9974 (current) on the input-suppression path:

- gate instructions — **identical** (same conditions, same `cmove ebx,2` state-2 mapping)
- callers — **the same 3**
- WNF constants and publish call — identical
- compiled default of the clamshell byte — **`0x01` in both**
- reference sites to that byte — same count and relative layout

Conclusion to deliver verbatim-ish: *"Microsoft did not change the suppression code; the enablement
installed no binaries; the same code that woke the screen on 26 Oct suppressed it on 27 Oct.
Therefore the difference is a runtime value, and no further decompiling can find it."*

That is what converts an endless "decompile more" request into the only remaining productive
work: **eliminate inputs by experiment** (disable the writer → observe; disable the state machine
→ observe), not more disassembly.

## 5. Pitfalls

- **Never reuse an address across builds.** The same byte moved `0xe0b564 → 0xe0b579`; every
  gate address shifted by tens of bytes. Re-derive per build.
- **Publish-grade PDBs may not exist for the build you are on** (preview/26H2: every key form
  404s at `msdl.microsoft.com`). Name functions from the cached PDB of a *nearby* build's
  minidump — map by **role**, not address; treat `ln <base+RVA>` hits as candidates only when the
  surrounding code agrees.
- **Drift makes `ln` land on neighbours.** A hit on `MmDeleteProcessAddressSpace` for the
  clamshell writer is drift, not a discovery.
- Write disassembly to `~/tmp` (tmpfs `/tmp` is wiped), and expect ~126 MB per kernel.
- Compare **callers and defaults**, not just the body: a function can be byte-identical while its
  invocation or its initial data changed.

## 6. What this does *not* answer

Which specific runtime value differs. Static analysis cannot read live kernel memory (HVCI blocks
LiveKD; Secure Boot blocks `bcdedit /debug`). After the diff says "state, not code", the next step
is input elimination — and for that see the workaround ladder in
`references/modern-standby-wake-path-decompile.md` §9 and the enforcement point in §10a
(`hidclass.sys` reads the published WNF state, so state must reach 0).
