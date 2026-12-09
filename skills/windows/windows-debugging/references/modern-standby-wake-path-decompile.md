# Decompiling the wake path (ntoskrnl / win32kfull / win32kbase)

Use when the symptom is *"the panel times out and nothing wakes it but the power button"* and runtime
instrumentation is blocked. Static analysis answers **"which gates exist and which are open"**; it
cannot answer "which one is closed right now" — say so explicitly instead of implying the decompile
finished the job.

---

## 0. Record the build FIRST — every address below is build-specific

```powershell
(Get-Item 'C:\Windows\System32\ntoskrnl.exe').VersionInfo.FileVersion
(Get-Item 'C:\Windows\System32\ntoskrnl.exe').LastWriteTime
(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuild + '.' + (...).UBR
Get-HotFix | Sort-Object InstalledOn -Descending | Select-Object -First 3 HotFixID, InstalledOn
```

**Real incident:** addresses were derived at build `26300.9818`; Windows installed `KB5132061` +
`KB5132688` and moved to `26300.9974` mid-investigation. Every symbol shifted by tens of bytes and the
old instruction boundaries no longer lined up — the disassembly simply did not contain `0x140aa5270`.
A silent "checksum" for this: the instruction you expect to find is not at the address, but nearby
code is present. **Re-derive, do not re-use.** Also re-test the symptom: the binary you described may
no longer be the binary on the machine.

## 0.5 Name the gates from the public PDB BEFORE reading hex

Hex addresses are unreadable and invite wrong guesses ("this byte is the lid state" — it was not).
Load symbols first: see `references/kernel-symbol-resolution.md` for the full cdb recipe.

Build-independent names for this subsystem (addresses drift, names do not):

| symbol | role |
|---|---|
| `PopEvaluateInputSuppressionRequired` | the suppression gate |
| `PopIgnoreLidStateForInputSuppression` / `PopEnableInputSuppression` | policy flags (registry-backed) |
| `PopLidStateForInputSuppressionOverride` | **separate** override — proves the gate's lid byte is a state input, not the policy |
| `WNF_PO_INPUT_SUPPRESS_NOTIFICATION` | the WNF state the gate publishes |
| `PopPdcCsDeviceNotification` | display-power notification path |
| `PopAdaptiveStandby*` | the owning subsystem (Adaptive Standby), incl. `…CheckRestrictedStandbyBudgetAction` |
| `Feature_AggressiveInputSuppression__private_featureState` | staged flag — same binaries, different behaviour |
| `SetProtocolType` (win32kbase) | writes the `+0xdc08` session-protocol word |

Fastest vocabulary hit before any symbol: scan the binary's strings for `Suppress` — that is how
`InputSuppressionMonitorOnRequestUserInputRejected` (a named event for this exact symptom) surfaced.

## 1. Naming an unknown kernel global — the `.rdata` policy table

Any `[nt+0x…]` global that is initialised from registry policy appears in a policy-descriptor table of
this shape (24 bytes per entry):

```
{ section_path_ptr, value_name_ptr, storage_ptr }
```

Example that identified a gate in this session:

```
file offset 0xc0b280:  0x140c95570 "Session Manager\Power"
                       0x140c954f0 "IdleScanInterval"
                       0x140e0b560   ← storage
```

So: **find the storage address in .data → scan .rdata for its 8-byte little-endian pointer → walk back
two qwords → decode both pointers as UTF-16 → you have `HKLM\SYSTEM\CurrentControlSet\Control\<section>\<value>`.**
That turns "mystery byte" into a registry knob you can read in one command. Do this before speculating
about what a flag means.

## 2. The path, with every gate (build 26300.9974)

```
INPUT
 └─ win32kfull input→presence fn
      GATE A: word [sessionstate+0xdc08] == 0
              non-zero ⇒ PoSetUserPresent is NEVER called (input still processed)
      └─ nt!PoSetUserPresent (nt+0x47a3d0)
           ├─ PoSetSystemState(ES_USER_PRESENT=4, value)
           └─ presence handler (nt+0x47a5c0)
                GATE B: [nt+0xf0d2ec] & 0x40000      → alternate path
                GATE C: byte [nt+0xf0c8e1] == 3      → deferred path
                GATE D: [nt+0xe0b560] == 0           → SKIP PUBLISH
                        (= Session Manager\Power\IdleScanInterval,
                           boot default 30, clamped to 300; unset ⇒ 30 ⇒ open)
                └─ publish state bit 0x80
                     └─ dispatcher (bsf over pending bits, table at nt+0x2f60)
                          └─ bit 0x02 ES_DISPLAY_REQUIRED → nt+0xaa5270 (old build)
                               └─ compute display state (nt+0xaa5484)
                                    └─ walk subscriber list nt+0xf0d230
                                         └─ 0x140aa5968: KeSetEvent per subscriber
                                              └─ dxgkrnl → GPU driver → panel

SEPARATELY — why the screen blanks in the first place
 clamshell byte [nt+0xe0b564], sole writer nt+0x140acc217 (fn 0x140acc1f8),
   registered via PEP callback table slot +0x20 (entry 0x140acc1d0)
 └─ suppression gate nt+0x76f6b6 → publishes WNF state
      state 1 = suppress          → input dropped entirely (Win32k 700)
      state 2 = suppress-disabled → input processed, presence still not published
      state 0 = no suppression    → correct wake path
```

### Name that state, and it explains the whole symptom

The publish call takes a state-name pointer (`lea rcx,[nt+0x…]`). Read those 8 bytes: **low dword =
`id1`, high dword = `id2`**.

| 8-byte value | id1 / id2 | WNF name | documented meaning |
|---|---|---|---|
| `0x41C6013DA3BD3075` | `A3BD3075` / `41C6013D` | `WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX` | "input suppression state … based on power source, lid state, **monitor state**, external monitor state and opted-in policy" |
| `0x41C6013DA3BD1875` | `A3BD1875` / `41C6013D` | `WNF_PO_INPUT_SUPPRESS_NOTIFICATION` | "triggered when device is sourced from battery(DC) with lid closed and no external monitor connected" |

This is the design-level answer to *"why does screen-off behave like clamshell?"* — **monitor state is a
documented input to the suppression state.** A machine publishing the `_EX` variant recomputes
suppression on every display-off, even with the lid open; the older non-`EX` rule could not. It also
explains why the external-display veto never saved the user: the same platform "displays off"
notification is what clears it.

Full resolution recipe, public name lists and a decoder: `references/wnf-state-lookup.md`.

### Why `EnableInputSuppression=0` restores input but not the display

The gate does `cmove ebx, 2` when suppression is wanted but policy-disabled. State becomes **2, not
0**. Anything downstream testing "suppression state == 0" (win32k's `+0xdc08`, and the presence path)
still sees a non-zero value, so input is delivered but never turns into a display request. This is the
single most useful sentence for explaining the "Caps Lock works, screen stays black" observation.

Gate that *would* yield a true 0: `[nt+0xe67b00]`, set at boot from a feature-staging rule
(`EmClientQueryRuleState`). **Do not offer this as a fix until the descriptor is verified** — see the
retraction below.

### The gate's full input set — and the one that looks like a boolean but is not

Decode the whole condition before theorising about which input changed (build 26300.9974):

```
suppression = clamshell==0 AND bl!=0 AND sil==0 AND [0xe67b18]==0 AND [0xe67b00]==0
              then: EnableInputSuppression==0 → publish 2, else publish 1
```

| local | expression | note |
|---|---|---|
| `r15b` | `[0xe0b564] == 0` | the clamshell byte (sole writer = PEP callback) |
| `sil` | `[0xe67b1c] != 0 \|\| [0xe67956] != 0` | veto; any non-zero ⇒ no suppression |
| `bpl` | `[0xe67b18] == 0` | dword, written in the `0xa36xxx` block |
| `bl` | `[0xe67948] ? dil : (r14b \|\| dil)` | `0xe67948` is set to 1 in the **same boot init** that parses `IgnoreLidState`/`EnableInputSuppression` |
| `dil` | `1 && ([[0xf0d0c8]+0x1c] != 0)` | object-pointer chain; zero here vetoes suppression — still unnamed after this session |
| `r14b` | `[0xf0d06c] == 1` | **NOT a boolean — see below** |

**`[0xf0d06c]` is a processor index, not a policy flag.** The same global is read elsewhere as
`movsxd rax, dword [rip+…]` then `imul rax, 0x1e8` and added to the array at
`HalPrivateDispatchTable+0x7b30` — `0x1e8` is `sizeof(POP_PROCESSOR_STATE)`, so this is "which CPU's
power state" used to index per-processor state. Reading `cmp dword [X], 1` and concluding "policy
version == 1" or "a boolean flag is set" is exactly the mistake this cost: **identify a global by how
the rest of the binary uses it (stride, array base, index arithmetic) before assigning meaning — the
comparison width tells you nothing.** Same discipline as the `.rdata` policy-table trick in §1.

Corollary for reporting: when the truth table has an input you cannot name, say so and name the two
places to look (writer of `[0xe67b18]`, the `[[0xf0d0c8]+0x1c]` object field) instead of asserting a
cause. Every other input is a runtime value that no registry snapshot will show.

### Retraction: a GUID near a feature API is NOT necessarily a feature descriptor

An earlier version of this note claimed the GUID at `nt+0x140029768` (begin `7a1a09e1-c110-4e58-8e19-…`)
was the `AggressiveInputSuppression` descriptor, and that enabling it would publish state 0. **That was
wrong and the user caught it.** Dumping the surrounding structure showed ASCII power-setting strings:

```
+0x40  "Critical"  +0x48 " Battery"  +0x50 " Index"  +0x58 "Low Batt…"
```

i.e. a *power-setting* GUID table, not a feature descriptor. Two durable rules:

- **A GUID is not a name.** Feature names (`Feature_AggressiveInputSuppression`) exist only as PDB
  symbols; the binary stores the GUID. Before calling a GUID a feature, dump ±0x60 bytes and decode the
  neighbours — power-setting tables sit next to human-readable descriptions, feature descriptors do not.
- **FeatureID is a 32-bit registry key name, not derivable on faith.** `Overrides\<FeatureID>\EnabledState`
  needs the ID Microsoft assigns; hash guesses (SHA-256/SHA-1 of the GUID, either byte order) are
  unverified and cost a reboot each to test. Say "unverified" instead of producing a plausible number.

## 3. `+0xdc08` in win32k = session protocol, not a mystery flag

```
win32kbase 0x1401b5c24  (WNF callback, symbol SetProtocolType)
   movzx ebx, word [rdx]        ; new value
   mov   [sessionstate+0xdc08], bx
   mov   [sessionstate+0x134], bx
   ... UserIsRemoteAndNotDisconnectConnection ...
called from win32kbase xxxRemoteConnect (0x1401ce23b)
```

Meaning: **console vs remote/RDP session.** The input path refuses to report user presence for remote
sessions — sensible design, catastrophic if it is ever non-zero on a console login. Check it in one
line instead of assuming:

```powershell
Add-Type -AssemblyName System.Windows.Forms
[System.Windows.Forms.SystemInformation]::TerminalServerSession   # False = console
```

## 4. Mapping win32k imports

`pefile` gives the IAT entry, but the printed VA can be base-mangled; resolve by name and then grep the
disassembly for the **low bytes of the RVA** (`3e1ca8`) rather than the full VA. Names seen here:
`W32GetUserSessionState`, `W32GetUserGdiSessionState`, `QueuePowerRequest`, `SetPendingInput`,
`PoSetUserPresent`. `QueuePowerRequest` on the non-presence branch is the giveaway that a path is
handling display power rather than user presence.

## 5. Test discipline (learned the hard way, twice)

- **Empty log ≠ negative result.** A watcher that logs nothing may simply not have overlapped the
  user's action. Before interpreting, state the exact sequence ("close lid, count 5, open, say done")
  and check the log has *any* activity in that window.
- **Start the watcher, confirm it is running, THEN tell the user to act** — and give the deadline.
  A 10-minute window announced in the same breath as "do this now" expired with zero events.
- **Never re-litigate a variable the user has ruled out.** "Forget HDMI, it happens regardless" is
  binding: drop the branch, do not reintroduce it as a hypothesis in the next message.
- **Prefer static analysis when the user rejects risky instrumentation.** Offer the invasiveness ladder
  (read-only trace → diagnostic channels → crash dump → HVCI off → Secure Boot off) with the cost of
  each, and let them choose. Do not push the one they already refused.
- **Long elevated `Start-Process -Wait` calls hang for minutes and get interrupted.** Launch detached,
  write results to a file, poll the file. An interrupted capture looks exactly like a broken one.

- **Label measured vs inferred, explicitly.** Presenting a decompiled model as fact gets corrected
  ("Do we have this bug?"). Correct shape: *measured* — suppression fires with the lid open, 700 precedes
  Kernel-Power 506 by 9 ms; *inferred* — the gate's lid input reads 0; *unresolved* — whether that value
  means "lid closed" or "platform entering low-power/clamshell phase". Name the alternative reading and
  say what measurement would separate them.
- **Do not stack experiments without consolidating.** After two failed probes the user needs a status
  paragraph (what was ruled out, what is left), not a third probe. "We need to figure that out" means
  consolidate and pick the single highest-value measurement.

## 5.5 The non-invasive runtime step that comes before any debugger

Windows ships diagnostic channels that log exactly the decision points these gates represent —
reversible, no reboot, no security change:

```powershell
wevtutil sl Microsoft-Windows-Kernel-Pdc/Diagnostic     /e:true /ms:134217728
wevtutil sl Microsoft-Windows-Kernel-Power/Diagnostic   /e:true /ms:134217728
wevtutil sl Microsoft-Windows-DxgKrnl/Power             /e:true /ms:134217728
wevtutil sl Microsoft-Windows-DxgKrnl/Diagnostic        /e:true /ms:134217728
```

Diagnostic channels are admin-readable, so read them from a SYSTEM / highest-privilege scheduled task
(`scripts/run-elevated-via-task.ps1`) rather than prompting for UAC at capture time. Set `/e:false` when
finished.

Escalation ladder — check the blocks before promising a kernel debugger:

1. diagnostic channels (above)
2. crash-on-demand dump (`CrashOnCtrlScroll` + `CrashDumpEnabled=2`)
3. Memory Integrity off → LiveKD works
4. Secure Boot off → `bcdedit /debug on` + `kd -kl` works

LiveKD is blocked while HVCI runs; `bcdedit /debug on` returns *"The value is protected by Secure Boot
policy and cannot be modified or deleted."* Both were hit in one session — verify first, and do not
propose the security downgrades (3, 4) without an explicit yes.

## 5.7 When the user asks "what changed?" — diff kernel builds before proposing anything

Decompiling the *current* kernel cannot explain a regression; you need the **pre-regression**
binary, and WinSxS keeps it. Full recipe in `references/kernel-build-diffing.md`.

Outcome to expect on this class of bug: the gate, its callers and the compiled default of the
clamshell byte were **byte-identical** between the kernel running before the regression
(`10.0.26100.9711`) and the current one, and **no files were written in the change window** — a
26H2 enablement package installs no binaries. So the difference is a runtime value, not code, and
"decompile more" has a hard ceiling. Say so plainly, then switch to input elimination.

## 6. Public report index (2026, ASUS hardware) — for the vendor case

| Source | Date | Substance |
|---|---|---|
| ROG forum — G815JMR | Sep 2026 | MS wake failure; BSOD `0x14F PDC_WATCHDOG_TIMEOUT`; bucket `PLM_IMAGE_ModernExecServer.dll`; "a system component failed to respond… preventing the system from exiting connected standby". BIOS/driver/ASPM changes did nothing |
| ROG forum — Z13 GZ302EA | Jun–Jul 2026 | "does not reliably wake the built-in panel… normal input does not recover the screen"; two separate units |
| ROG forum — G16 GU605CW | Mar 2026 | screen-timeout freeze traced to **iGPU owning the display pipeline**; workaround *Ultimate/MUX mode*; minidumps `0x113_19_nvlddmkm!unknown_function`, `0x116` TDR |
| MS Q&A — ProArt Studiobook | Mar 2026 | input suppression engaging with external displays attached; MS moderator agreed spec violated, workarounds only |
| MS Q&A 5972994 | Aug 2026 | in S0 Modern Standby, keyboard/mouse are **platform-level** wake sources — no per-device control exists |
| GitHub `ntd252/windows-sleep-fix-g14` | Apr 2026 | names GA403WR; its fix (disable keyboard power management) targets Kernel-PnP 219 / `WUDFRd`, **not** this symptom — verified ineffective here |
| MS release-health 25H2 / 26H2 | — | **nothing** on sleep, wake, display-off or input suppression |

Corroboration ≠ cause: each of these was checked against this machine's measurements and several were
ruled out (MUX mode still failed on the dGPU; the external display made no difference; the `0x113`
surprise-removal dump predated the symptom).

**Search by component name, not just symptom.** Symptom searches ("laptop won't wake, only power
button") return generic how-tos. Searching the driver the static analysis implicated —
`"AmdMicroPEP" OR "AMD Micro PEP" modern standby wake` — surfaced the one report matching both the
driver version and the trigger, and with it a tried workaround. So: when the user pushes back with
"surely someone has reported this", do not defend the negative — re-run the search using every name the
decompile produced (driver file, service name, symbol, WNF state) and report what those queries find.

## 7. Who supplies the "clamshell" byte — track the PEP plugin, never guess

Deciding *what* feeds `[nt+0xe0b564]` is the difference between "firmware is lying about the lid" and
"Windows misreads a platform state". Three static steps settle it with no debugger.

**7a. The value comes from a PEP plugin, not from Windows.** The registration function
(`nt+0x70ead0` on build 26300.9974) copies an **0x80-byte platform-state struct** into `nt+0xe67830`
and fills the caller's struct with handler pointers; slot **`+0x20`** is the byte setter
(`nt+0xacc1d0` → `nt+0xacc1f8`, sole writer of the byte). Struct + callback table = a PEP plugin
interface.

**7b. Find the plugin by import scan.** Walk `C:\Windows\System32\drivers\*.sys`, load each with
`pefile`, and keep the ones importing `PoFxRegisterPlugin` / `PoFxRegisterPluginEx`:

| driver | note |
|---|---|
| `AmdMicroPEP.sys` | AMD platform PEP ("AMD Micro PEP Device", `ACPI\AMDI000A`) — the only one on an AMD box |
| `intelpep.sys` | Intel equivalent |
| everything else | `PoFxRegisterDevice` only — not plugins, ignore |

**7c. Find what it listens to by scanning its bytes for known power-setting GUIDs**, in *both* byte
orders (`uuid.UUID(g).bytes_le` and `.bytes`) — a driver registers GUIDs as raw structs, so a plain
string search will miss them:

```
GUID_CONSOLE_DISPLAY_STATE   6FE69556-704A-47A0-8F24-C28D936FDA47   FOUND
GUID_MONITOR_POWER_ON        02731015-4510-4526-99E6-E5A17EBD1AEA   FOUND
GUID_LIDSWITCH_STATE_CHANGE  BA3E0F4D-B817-4094-A2D1-D56379E6A0F3   ABSENT
```

**The absence is the answer.** The driver never reads the lid — it subscribes to *display* state, so
"panel off" is what reaches the suppression gate. Resolves the lid-state-vs-low-power-phase ambiguity
in favour of the latter, statically.

**7d. What the driver actually does on display-off** (decompiled, `AmdMicroPEP.sys` 1.0.47.0 —
350 KB, ~49k lines of asm, disassembles in seconds). Three `PoRegisterPowerSettingCallback` calls share
one callback:

```
GUID_CONSOLE_DISPLAY_STATE  6FE69556-…  ┐
GUID_MONITOR_POWER_ON       02731015-…  ├→ one callback: compares the setting GUID,
786E8A1D-B427-4344-9207-09E70BDCBEA9    ┘  requires data size == 4, reads the dword
```

The third GUID is undocumented (not a public power setting) — dump the neighbours in `.rdata` before
guessing what it means.

Value mapping inside the callback:

| setting | value | action |
|---|---|---|
| `CONSOLE_DISPLAY_STATE` | `0` (display off) | `call 0x140026d10(cl = 1)` |
| `CONSOLE_DISPLAY_STATE` | `1` (display on) | `call 0x140026d10(cl = 0)` |
| `MONITOR_POWER_ON` | `0` | a **second, independent** path (gated by `0x140027d60` / `0x140027d90`) that also pushes value 1 |

Inside `0x140026d10`: notification type becomes **4 when off / 5 when on**, then
`call [vtable+0x58](this, 1, cl)` — i.e. **display-off is reported upward as the value 1**, which is
what lands in the gate's clamshell byte. Two consequences worth stating: (a) the driver is doing
exactly what its release notes say (S0i3 entry/exit notification), so this is a Windows-side
interpretation bug, not a rogue driver; (b) there are **two** display-off paths, so neutering one
is not a fix.

Technique: objdump does not label imports in a driver's `.text`, so resolve the IAT first and grep for
the printed comment form:

```python
import pefile
pe = pefile.PE(path, fast_load=True); pe.parse_data_directories()
for e in pe.DIRECTORY_ENTRY_IMPORT:
    for imp in e.imports:
        if imp.name and imp.name.decode() in ('PoRegisterPowerSettingCallback','PoFxRegisterPlugin'):
            print(imp.name.decode(), hex(imp.address))      # then grep asm for "# 0x<address>"
```

Then separate culprit from bystander by version: `AmdMicroPEP.sys` **1.0.44.0, dated 2024-09-15**,
unchanged across a regression that began 2026-10-27 → the behaviour change is Windows-side (servicing
or a staged feature flag), not the vendor driver.

### The external-display veto: why clamshell+monitor woke and lid-open does not

The gate vetoes on an external display (`test sil, sil / jne no_suppression`). That reconciles the
report that looks contradictory — *"in clamshell with the external monitor I could still wake it"*:
with an external display counted as present the veto fires and suppression never engages. The bug bites
only when the veto is disarmed, i.e. when Windows stops counting an external display as present.

**Treat such recollections as data, not noise** — this one is what exposed the veto. Measure it by
polling `root\wmi WmiMonitorBasicDisplayParams` (`Active` per `InstanceName`) every few seconds through
a dark window: if the external drops out of the active list at blank, the veto is disarmed exactly
then. Keep the poller script (`monpoll.ps1`) sampling every 4 s and line its timestamps up against the
`Kernel-Power 506` entry.

**Poller caveat — Modern Standby freezes user-mode processes.** Expect the log to stop dead at the
moment the panel blanks: samples every 4 s, then nothing. That is MS quiescing desktop apps, not a
script bug. The **last sample is the MS-entry timestamp**; line it up against `Kernel-Power 506` and
do not conclude the capture failed. Nothing running in user mode can observe the dark window — that is
why this class of bug is invisible to the usual tooling and why kernel-side channels (section 5.5) are
the only runtime option.

## 8. Verify which driver binary is actually loaded — `System32\drivers` can be stale

Before blaming (or exonerating) a driver version, resolve the service's real image:

```powershell
$d = Get-CimInstance Win32_SystemDriver -Filter "Name='amdmicropep'"
$d.PathName      # → C:\Windows\system32\DriverStore\FileRepository\amdmicropep.inf_amd64_…\AmdMicroPEP.sys
(Get-Item ($d.PathName -replace '^\\SystemRoot','C:\Windows')).VersionInfo.FileVersion
Get-CimInstance Win32_PnPSignedDriver | ? DeviceName -like '*Micro PEP*' |
    Select DeviceName, DriverVersion, DriverDate
```

Real incident: `System32\drivers\amdmicropep.sys` said **1.0.44.0 (2024-09-15)** while the loaded
DriverStore binary and `Win32_PnPSignedDriver` both said **1.0.47.0 (2025-11-06)**. Reading only the
System32 copy would have "proved" an outdated driver and sent the investigation into a pointless
update. Require agreement between `PathName` resolution and `Win32_PnPSignedDriver` before drawing a
version conclusion. Also check `LastWriteTime` of the DriverStore package — an old file date with a new
version number is normal (the package is re-stamped).

## 9. When the vendor layer is exonerated — the workaround ladder

Once the sole PEP plugin is shown to be current *and* unchanged across the regression, the fault is
Windows-side and only these options exist:

| option | effect | cost |
|---|---|---|
| `powercfg /change monitor-timeout-ac 0` | never enters the broken state | screen never blanks |
| `sc config amdmicropep start= disabled` + reboot | breaks the chain at source: no plugin ⇒ slot `+0x20` never fires ⇒ the byte never becomes "clamshell" | AMD platform power/performance brokering lost — fans, idle draw, boost |
| `PlatformAoAcOverride=0` | removes Modern Standby entirely | no sleep at all, higher idle |
| feature-flag override (`Feature_AggressiveInputSuppression`, Adaptive Standby) | targeted; keeps drivers and MS intact | needs the numeric FeatureID (ViVeTool) + reboot — **unverified on this build, see §2 retraction; do not set an override for a feature you cannot name** |

Precedent to cite for the service-disable: MS Q&A, June 2026 — AMD laptop, MS entered automatically on
idle, **AMD Micro PEP 1.0.44.0** in the stack, resolved with `sc config amdmicropep start= disabled`
**and** the same for `amdxe` (AMD Controller Emulation; verify whether `amdxe.sys` even exists on the
target — it was absent on GA403WR).

**Never call the service-disable free.** It trades CPU power management for wake. Present it as the
proof experiment, and `monitor-timeout-ac 0` as the daily driver, unless the user wants the targeted
feature-flag route.

## 10. Two checks that turn "probably" into "provably safe" before touching a driver

### 10a. Find who *enforces* the state — scan the binaries for the WNF name

Naming the published state (section 2) tells you what Windows computes. It does not tell you who acts
on it, and that changes the fix strategy. Scan every binary for the 8-byte name in **both** byte orders:

```python
name = 0x41C6013DA3BD3075          # WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX
pat_le = struct.pack('<Q', name)   # 75 30 bd a3 3d 01 c6 41
pat_be = struct.pack('>Q', name)   # 41 c6 01 3d a3 bd 30 75
# scan C:\Windows\System32\*.{sys,dll,exe} and \drivers\*
```

Returns in ~40 s on a full scan (`scripts/wnf-consumer-scan.py`). Interpreting the hits:

| binary | role | evidence |
|---|---|---|
| `ntoskrnl.exe` | **publisher** | the `lea rcx,[nt+0x207c8]` at the publish site |
| `hidclass.sys` | **consumer / enforcer** | imports `ExSubscribeWnfStateChange`, `ExQueryWnfStateData`, `ZwQueryWnfStateData`, `ExUnsubscribeWnfStateChange` — and *no* update API, so it can only read |
| shell / CDM DLLs | usually unrelated states with coincidentally adjacent ids | confirm by dumping the neighbouring name table before believing it |

Consequence worth stating out loud: suppression is enforced in the **HID class driver**, so the published
state is the single control point. "Input works but the display never wakes" cannot be fixed at win32k —
the state has to be 0. Say that instead of proposing another win32k experiment.

### 10b. Read the byte's compiled initial value — it decides whether disabling the writer is safe

Before recommending "disable the component that writes this flag", read what the variable holds when
*nobody* writes it. Map VA → section → file offset with `pefile` and read the bytes:

```python
for s in pe.sections:
    if s.VirtualAddress <= rva < s.VirtualAddress + s.Misc_VirtualSize:
        off = s.PointerToRawData + (rva - s.VirtualAddress)
        raw[off:off+4]            # 0x140e0b564 → 01 00 00 00
```

Result on build 26300.9974: `[nt+0xe0b564]` initialises to **0x01**, and the gate maps 1 → "lid open" →
*no suppression*. So the safe behaviour is the **default**, and the PEP is actively driving it to 0 at
every display-off. That single byte is what makes `sc config amdmicropep start= disabled` a sound
proposal rather than a gamble — with no writer it stays 1 forever.

Had it initialised to 0, disabling the writer would have changed nothing (suppression would persist) and
the whole workaround ladder in section 9 would have been wasted. **Read the initialiser first.**

Caveat on reading isolated bytes: neighbouring "flags" in this session decoded as `0x0c`, `0x79`, `0x00`
— i.e. mid-structure data, not booleans. Only trust a byte whose address is confirmed by a writer
(sole-writer scan) *and* whose alignment matches its access width in the disassembly.
