# Reversing ntoskrnl power-policy knobs (the input-suppression gate)

Use when a Modern Standby decision is reproducible but invisible: no API exposes *why* Windows
suppressed input, refused a display-on request, or thinks the lid is shut. The decision logic
and its tunables live in `ntoskrnl.exe` as a **string-keyed policy table** — readable offline,
no debugger, no symbols.

Companion files: `input-suppression-and-display-on.md` (the measurement layer),
`scripts/kernel-policy-xref.py` (automates steps 1–3 below).

---

## 1. Recipe (worked end-to-end on 26100.9818 / 26H2 26300.9818)

1. **Find the value-name string** in `C:\Windows\System32\ntoskrnl.exe` (12.6 MB) as UTF-16LE.
   `EnableInputSuppression` landed at VA `0x140c973d8`, inside the **`INIT` section** — i.e. the
   policy is read during boot and the code is discarded afterwards.
2. **Find the policy record table**: search for the 8-byte VA of the string. Exactly one hit.
   Records are stride **0x28**, layout `{ key_path_ptr, value_name_ptr, storage_ptr, 0, 0 }`
   (e.g. `{"Power", "EnableInputSuppression", 0x140e0b7f8, 0, 0}`). The *storage* dword reads
   **`0xFFFFFFFF`** in the file — the "not yet initialised" sentinel; the real default comes
   from code, not data.
3. **Find the code** that touches the storage slot:
   ```bash
   llvm-objdump -d --no-show-raw-insn --x86-asm-syntax=intel ntoskrnl.exe > /tmp/nt.asm
   grep -n -E "0x140e0b7f8|0x140e0b7fc" /tmp/nt.asm     # llvm annotates RIP-relative targets
   ```
   **Do not use capstone for this.** `Cs.disasm()` stops at the first invalid byte; kernel
   sections contain inline data, so a full-section pass returns **zero xrefs — a false
   negative** that looks like "no code references this string".
4. Read the initialiser (in `INIT`) then the consumer/gate function.

## 2. Knobs sitting in the same table (all under `HKLM\SYSTEM\CurrentControlSet\Control\Power`)

`EnableInputSuppression`, **`IgnoreLidStateForInputSuppression`**, `EnablePowerButtonSuppression`,
`EnforceAusterityMode`, `EnforceDisconnectedStandby`, `EnforceConsoleLockScreenTimeout`,
`SuppressResumePrompt`, `AllowSystemRequiredPowerRequests`, `RestrictedStandbyDozeTimeoutSeconds`,
`PlatformAoAcOverride`, `MSDisabled`, `PowerPolicySimulate`,
`DisableDisplayBurstOnPowerSourceChange`, `DirectedDripsAction`, `DripsWatchdogAction`.

Unset = compiled default. These are undocumented-but-real; useful for *diagnosis* long before
they are useful as fixes.

## 3. The suppression gate (addresses are build-specific — re-derive, don't hardcode)

```
; initialiser (INIT)
mov  eax,[IgnoreLidStateForInputSuppression]   ; 0x140e0b7fc
cmp  eax,-1 / je skip                          ; -1 = unset → flag left untouched
setne [0x140e67941]                            ; ignoreLid flag
call EmClientQueryRuleState                    ; feature-rule engine (CBT/velocity)
cmp  [rsp+0x30],2 / jne normal
mov  byte [0x140e67940],1                      ; ← feature rule FORCES suppression on
normal:
mov  eax,[EnableInputSuppression]              ; 0x140e0b7f8
setne [0x140e67940]                            ; enabled flag

; gate (state 0/1/2 → WNF → Win32k 700/701)
cmp  [0x140e67af0],0 / jne no_suppress         ; feature-rule override disables suppression
cmp  [0x140e67941],0 / jne skip_lid_check      ; ignoreLid
test r15b,r15b / je no_suppress                ; r15b = (clamshell var == 0)  ← lid closed
test bl,bl     / je no_suppress                ; supported/initialised
test sil,sil   / jne no_suppress               ; external-display veto
mov  ebx,1                                     ; SUPPRESS
cmp  [0x140e67940],0 / cmove ebx,2             ; disabled-by-policy
call ZwUpdateWnfStateData                      ; → Win32k logs 700 (1) / 701 (0)
```

Key variables:

| VA | meaning | written by |
|---|---|---|
| `0x140e67940` | suppression enabled | initialiser (registry + feature rule) |
| `0x140e67941` | ignore lid state | initialiser |
| `0x140e67af0` | feature-rule "never suppress" override | `EmClientQueryRuleState == 2` |
| **`0x140e0b564`** | **clamshell/lid state — `0` means "closed", required for suppression** | **only** `0x140acc248`, reached via a function-pointer slot at `+0x20` of a PoFx/device-notification callback table (`0x140acc220`) |

So the published spec ("lid closed AND no external display AND lid action ≠ Do nothing") is
literally this gate. Nothing here is a policy you can read from the registry — the interesting
inputs are runtime state published by a **callback registered by a driver**.

## 4. Negative results — do not spend reboots on these

- **`IgnoreLidStateForInputSuppression = 0` is a no-op** when the value is unset: `-1` makes the
  initialiser skip the `setne`, leaving the flag at BSS `0`. Explicit `0` produces the identical
  state. (Confirmed by decompiling, not by testing — cheaper.)
- **The lid *signal* is not the fault** in the GA403WR case: `GUID_LIDSWITCH_STATE_CHANGE`
  reported OPEN and never changed, and the 506 payload said `lid=true extMon=true AC`, while the
  gate still behaved as "closed". Conclusion: the **callback-fed clamshell variable**, not the
  ACPI lid device or EC, is the wrong input.
- **`EnableInputSuppression = 0` fixes input, not display-on** (see the A/B table in
  `input-suppression-and-display-on.md` §9). Zero `Win32k 700` and a live Caps Lock LED, but 507
  still exits on `Power Button`.

## 5. Unifying hypothesis (SUPERSEDED 2026-11-10 — kept for the reasoning shape)

> **Superseded, then partly re-opened.** The clamshell variable was never *proven* wrong. A
> cleaner A/B in one session showed **display topology** looked like the binding trigger: with an
> external display attached (HDMI → dGPU, internal panel on the iGPU) neither input **nor lid**
> woke either panel; detached, input woke in 30 s of idle (17:15:53 OFF → 17:16:18 ON) and lid in
> 296 ms. **But the owner then stated flatly that the failure happens regardless of HDMI**
> ("forget HDMI, it happens regardless"), so topology is at most a *modifier* — the detached-success
> runs may have been lucky windows, not a cured state. Do not present topology as the trigger, and
> do not build a workaround (port swap, MUX mode) on it without an A/B the user agrees is clean.
> What survives is the method — articulate the mechanism, then falsify it with a measurement that
> can fail.

If the clamshell variable reads "closed" whenever the panel is off, then **one** wrong state
explains both symptoms, because clamshell semantics are "internal panel stays dark on input":

| Observation | Explanation |
|---|---|
| input suppressed | clamshell gate |
| Caps Lock dead before the fix | input discarded |
| internal panel won't light on input | clamshell: internal display off |
| `ES_DISPLAY_REQUIRED` ignored | same |
| power button / lid work | explicit wake bypasses the gate |

The "clamshell ⇒ no internal panel on input" step is Windows behaviour, **not** decompiled —
say so when reporting.

## 6. Where the wrong state would come from

The clamshell variable is fed by a registered callback, so the feeder is a driver or a
kernel-internal device notification — never policy. Eliminate suspects read-only first.

| Suspect | Check | Verdict (GA403WR, 2026-11) |
|---|---|---|
| AMD PEP (`amdppm.sys`) | imports + strings | **not it** — no `LID`/`CLAM`/`_DSM` strings, no ACPI-evaluation imports; only `PoFxRegisterDevice`, `PoFxActivateComponent`, `PoFxProcessorNotification` (processor power) |
| ASUS SCI (`ACPI\ASUS2018`) | driver + user-mode files | weak — installed 93 s before the first bad event, but driver rollback and disabling every ASUS service changed nothing |
| **G-Helper "Clamshell mode"** | `app/Helpers/ClamshellModeControl.cs` | **not it** — `EnableClamshellMode()` is only `PowerNative.SetLidAction(0, true)` (lid-close action → "Do nothing") when AC + external display; `DisableClamshellMode()` restores the default. No EC writes, no ACPI calls, no clamshell flag. Corroborated: the fault persisted with G-Helper fully closed |
| origin of the callback table | addresses written into the handler struct | all **kernel-internal** (`nt+0xa33c60`, `nt+0x772f40`, `nt+0xacc220`, …) → feeder is inside ntoskrnl via a device notification, not a vendor PEP |

**Never propose a reboot or a device restart as a "state reset" for this class of bug.** If the
flag were stuck from boot, any reboot would already clear it. The symptom surviving dozens of
reboots means it is **re-derived on every display-off** — consistent with the panel working
normally while awake and with suppression firing ~9 ms *before* the 506 entry event.
`pnputil /restart-device` on the lid device or the PEP re-runs exactly the init a reboot does, so
it cannot help. (Suggested once in-session and withdrawn; the user caught the inconsistency.)

**The one measurement worth taking** for "is the lid signal itself faulty": watch a real
*transition*, not the initial value. Run `scripts/power-signal-watcher.cs`, have the user close
the lid for 5 s and reopen, then look for `LID = 0 (CLOSED)` followed by `LID = 1 (OPEN)`.

Measured (GA403WR, 2026-11-01): `23:21:17.618 LID = 0 (CLOSED)` → `23:21:25.785 LID = 1 (OPEN)`.
Sub-second, correct polarity both ways ⇒ **the lid path is healthy and the gate decision is what
is wrong** (Microsoft side). Only an empty log *across a real transition* would put it on the
EC/ACPI (vendor) side. Observing the startup `LID = 1 (OPEN)` alone proves nothing — an empty log
in an earlier run was simply because the user had not moved the lid, and was nearly misread as
evidence. Give the go-ahead for the physical action in a **separate** message after the watcher is
running and its live state has been printed; if you start the watcher and say "close the lid" in
the same breath, the window can expire before they act and you get a meaningless empty log.
When the user questions a capture ("what did you even log?"), paste the log **in full** — a
summary reads as concealment — and ask for the wall-clock time of the physical action before
drawing any conclusion from an empty file.

## 7. The other half of the chain: win32k → `PoSetUserPresent`

§3 covers the *suppression* gate (kernel side). The link from **input** to **display-on** is a
separate, much narrower path — worth reading when suppression is already disabled by A/B and the
panel still stays dark.

```
win32kbase.sys  imports: PoSetUserPresent  (also ZwPowerInformation)
win32kfull.sys  is the only caller — one function, TWO call sites:
  14018b394  "update user presence"
  14018b419  cmp  word ptr [sharedinfo+0xdc08], 0
  14018b420  jne  skip
  14018b424  call [PoSetUserPresent]        ; edi = presence flag
  ...
  14018b4ab  cmp  word ptr [sharedinfo+0xdc08], 0
  14018b4b2  jne  skip
  14018b4ba  call [PoSetUserPresent]
```

Finding the call sites: resolve the IAT thunk VA from the import table (`pefile`,
`entry.imports[i].address` is an **RVA**, so VA = `ImageBase + rva`), then
`llvm-objdump ... | grep <that VA>` — llvm prints the resolved thunk address in the annotation.

What this establishes:

- `PoSetUserPresent` (`nt` export; `0x140480230` on 26100.9818) does **not** consult the
  clamshell byte from §3. It records presence, queues work via `ExQueueWorkItem`, and calls the
  system-state helpers — so a *clamshell* explanation of "input processed but no display" has to
  live in the caller's condition or downstream, not in `PoSetUserPresent` itself.
- The caller is gated by `word [sharedinfo+0xdc08]`. If that word is non-zero the call is
  **skipped entirely**, and input can be fully processed (audible feedback, Caps Lock LED) while
  the power manager is never told the user is present. That is the mechanism to check for the
  "click made a sound but the screen stayed black" symptom.
- `+0xdc08` is a `tagSHAREDINFO` field compared as a **16-bit** value in ~40 places; without
  symbols its name is not safely derivable from disassembly. Treat it as an address to read at
  runtime, not something to infer.

Runtime values need **local kernel debugging** (`bcdedit /debug on` + reboot, WinDbg →
Kernel Debug → Local, then `db nt+0xe0b564` / `dd <sharedinfo>+0xdc08`). Read-only and reversible
with `bcdedit /debug off`, but it is a boot-config change — propose it, don't assume it.

## 7.1 Where the display-on half actually goes (system-state dispatcher)

`PoSetSystemState` (`nt+0x4802e0`) is a thin wrapper; the work happens in `nt+0x480328`:

```
test bl,0x4 / je         ; only ES_USER_PRESENT (0x4) reaches the presence handler
call nt+0x480420         ; records presence → [nt+0xe67790], ORs 0x80 into the
                         ; pending-state mask [nt+0xf0c164], queues a worker
```

The worker is the dispatcher at `nt+0x48ec00`: OR the pending bits into `[nt+0xf0cf48]`,
`bsf` the lowest set bit, clear it, then call the handler from a **per-state-bit function
pointer table at `nt+0x2f60`** (index = bit number):

| bit | state | handler (26100.9818) |
|---|---|---|
| 0x01 | ES_SYSTEM_REQUIRED | `nt+0xac8820` |
| 0x02 | ES_DISPLAY_REQUIRED | `nt+0xaa5270` |
| 0x04 | ES_USER_PRESENT | `nt+0xa733a0` |
| 0x40 | ES_AWAYMODE_REQUIRED | `nt+0x76cac0` |
| 0x80 | internal user-present | `nt+0xa34210` |

Re-derive the table (8-byte pointers in `.rdata`, RVA `0x2f60`):

```python
import pefile, struct
p = r'C:\Windows\System32\ntoskrnl.exe'
pe = pefile.PE(p, fast_load=True); raw = open(p, 'rb').read()
secs = [(s.VirtualAddress, s.Misc_VirtualSize, s.PointerToRawData, s.SizeOfRawData) for s in pe.sections]
def off(rva):
    for va, vs, pr, sr in secs:
        if va <= rva < va + vs: return pr + (rva - va)
for i in range(16):
    h = struct.unpack('<Q', raw[off(0x2f60) + i*8:][:8])[0]
    print(f"bit{i:2d} mask=0x{1<<i:08x} handler=0x{h:x}")
```

### Decision rule this unlocks

Suppression and display-on are **different bits of the same state machine**, which is why
`EnableInputSuppression=0` recovered input and left the panel dark — they are not one bug.
And because an explicit `SetThreadExecutionState(ES_DISPLAY_REQUIRED)` held for 25 s *also*
failed to light the panel, the **request side works and the effect side does not**. Stop
reading the request path; instrument delivery:

```powershell
logman start disp -p Microsoft-Windows-DxgKrnl 0xffffffffffffffff 5 `
                  -p Microsoft-Windows-Kernel-Power 0xffffffffffffffff 4 `
                  -o C:\Temp\disp.etl -ets
# panel dark → click / tap → wait ~30 s
logman stop disp -ets
```

| Trace shows | Meaning |
|---|---|
| display adapter gets a **D0 / D-state transition** after the click, panel still dark | GPU driver or panel power failure → AMD driver / OEM |
| **no D0 transition at all** | the power manager never notified the display → Windows |

Plain `logman` ETW, so this needs **no ADK/WPA install** — use it precisely when the
Performance Toolkit cannot be installed.

## 8. Operating notes for this class of task

- **Prefer non-elevated.** `Get-WinEvent` (System log), `CM_POWER_DATA` reads, file reads,
  `powercfg /change`, and PE parsing all work unelevated. **`powercfg /requests` requires
  admin.** The user strongly dislikes repeated UAC prompts — batch registry changes into a
  *single* elevated call and do everything else read-only.
- **Background PowerShell with nested inline quoting fails silently** (job never starts, log
  never appears). Write the script to `%TEMP%\x.ps1` and
  `Start-Process powershell -ExecutionPolicy Bypass -File ... -WindowStyle Hidden`.
- C#: a `foreach` iteration variable cannot be passed by `ref` — use an indexed `for` loop
  (this broke a `RegisterPowerSettingNotification` build).
- PowerShell XML: `$_.'#text'` — building the name as `'#' + 'text'` yields the literal string
  `text` and silently produces empty columns.
- **Repair-install mechanics** (set expectations honestly): an in-place upgrade replaces OS
  binaries and re-registers inbox drivers, but **keeps `HKLM\SYSTEM`, the user profile and
  third-party drivers** — so it does *not* clear a state/registry bug. `sfc`/DISM only replace
  damaged files: a clean scan means the binaries were never the problem (measured here: "no
  integrity violations"), which lowers the repair install's expected value and raises
  Reset-this-PC (keep files) above it.
- **And a clean install is not a proof either.** An ASUS TUF F16 owner with the same
  `Win32k 700/701` pair did clean install → ASUS drivers by serial → second clean install +
  MyASUS → BIOS update, and the fault survived all of it. When that pattern holds, stop
  re-installing and spend the effort on the vendor case; state the negative result explicitly so
  the user does not pay for a rebuild that the evidence says will fail.
