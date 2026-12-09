# Device-form misclassification: the wake bug that is not a wake bug

**Check this FIRST on any "nothing wakes the laptop but the power button" report.**
It is one `reg query` — or run `scripts/device-form-audit.ps1`, which also lists the wake-armed
devices and prints a verdict. Everything else in this library (input-suppression gate, clamshell
byte, PEP attribution, WNF state machine) took days; this takes ten seconds and can explain
the entire symptom set on its own.

## The check

```powershell
reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM" /v DeviceForm
```

| Value | Microsoft classification (DeviceForm doc) |
|---|---|
| 2 | Tablet |
| 3 | Desktop |
| **4** | **Notebook** — *"portable clamshell device with an attached keyboard that cannot be removed"* |
| 5 | Convertible |
| 6 | Detachable |
| **46 (0x2E)** | **Gaming handheld** — *"portable gaming device, battery powered with the main input method being gamepad"* |

A laptop with `DeviceForm = 0x2E` is being treated as a handheld console.

## Why that breaks wake

- `Feature_Servicing_GamingHandheldPowBtnFilter` — **feature ID 61200493**, present in the
  on-disk catalogs (`C:\Windows\System32\featurestaging-ext-*.dll`). Confirmed present in
  26H2 builds alongside `Feature_DisableAutoRotationOnGameHandheld` (59442499) and
  `Feature_PreferSecondScreenOnlyOnGameHandheld` (59442502).
- The kernel-side handler is `PopPowerAggregatorHandleActiveIntent` — **verified present in
  the Microsoft PDB** (one of 75 `PopPowerAggregator*` symbols: `HandleModernStandbyIntent`,
  `HandleResumeIntent`, `NotifySystemWake`, `EngageAggressiveStandbyActions`, …). This is the
  state machine that accepts or rejects a wake "active intent".
- With the handheld filter active, wake intents from HID/lid/peripherals are rejected
  (reported by the original finder as `0xC0000001 STATUS_UNSUCCESSFUL`); only the physical
  power button is whitelisted.

## Symptom signature (matches the GA403WR case line for line)

- Keyboard, touchpad, Bluetooth mouse: none wake it.
- Opening the lid does not wake it.
- External peripherals do not wake it.
- A single light power-button press wakes it instantly.
- Started after a Windows update (the *filter feature* shipped/enabled; the stale
  classification had been sitting in the registry for months).
- Posture-independent: fails on AC and DC, lid open or closed.
- Suppression levers do nothing (`EnableInputSuppression=0`, lid action, `IgnoreLidState…`).

## Evidence state on the GA403WR (what is proven vs inferred)

| Claim | Status |
|---|---|
| `DeviceForm = 0x2E (46)` on the machine | **verified** (`reg query`, twice) |
| 46 = Gaming handheld, 4 = Notebook | **verified** (MS Learn DeviceForm table) |
| `Feature_Servicing_GamingHandheldPowBtnFilter` = 61200493 exists in the OS | **verified** (catalog parse) |
| `PopPowerAggregatorHandleActiveIntent` is a real kernel symbol | **verified** (PDB symbol scan) |
| The flag is switched on via a store override | **refuted** — absent from all ~5600 live entries; if active it is compiled-on (current-build PDB is unpublished, so the default cannot be proven) |
| Registry value → kernel filter relay | **inferred** — no power-stack binary (`ntoskrnl`, `win32kfull`, `umpo`, `powrprof`) contains the string `DeviceForm` or the OEM path, so the value is presumably consumed in user mode and forwarded as a platform state |

Do not upgrade the last row to "verified" without a trace or the current PDB.

## How the value gets set

Not by Chris Titus WinUtil — `config/tweaks.json` has **zero** occurrences of `DeviceForm`
(checked against the live repo). It comes from handheld/Xbox Full Screen Experience tweak
scripts, handheld-mode guides, or a manual `reg add`. Ask the user what they ran; the tweak
usually also flips shell/rotation settings.

## Forensics: find the tool, its backup, and everything else it changed

Two tools account for nearly all of these, and both leave a readable trail. Read the trail
before touching the registry — it gives you the *original* value and the full blast radius.

### `8bit2qubit/XboxFullScreenExperienceTool` (most common; this was the GA403WR case)

```
C:\Program Files\8bit2qubit\Xbox Full Screen Experience Tool\
    DeviceForm.bak                     ← ORIGINAL value, plain text ("4"), with a timestamp
    XboxFullScreenExperienceTool.log   ← full audit trail of every action, every run
    Albacore.ViVe.dll                  ← proves it toggles feature IDs, not just the DWORD
```

Its log answers everything in one read:

```
--- Starting Enable Process ---
Backed up original DeviceForm value (4) to ...\DeviceForm.bak.
Registry key successfully set to 46 (0x2E).
Resetting Feature ID overrides before enabling: 52580392, 50902630, 59765208...
Enabling Feature IDs: 52580392, 50902630, 59765208...
Features enabled successfully.
Scheduled task 'XFSET-SimulateTouchService' has been created.
Non-handheld environment detected: Creating Registry maintenance task...
Scheduled task 'XFSET-SetPanelDimensions' has been created.
...
Status Check: Core=True, Native=True, Registry=True (Value is 46), Drv=False, TestSigning=False
```

So it changes **four** things: the DWORD, three feature-ID overrides (all still ENABLED in the
store on the GA403WR: 52580392 prio 8, 50902630 prio 8, 59765208 prio 4), two scheduled tasks,
and in some paths a panel-dimension override. The tasks can later vanish while the value and
the feature overrides orphan in place — that is the usual stuck state, and it means nothing
will re-apply or clean up the classification for you.

### `vinytek/Enable-XboxFullScreenExperience`

Single PowerShell script, same DWORD, backup at `C:\ProgramData\DeviceForm_backup.txt`.
Interactive: re-running it offers `[R]estore / [D]elete / [S]kip`, so re-running **is** a
working revert for that tool.

### Reading the trail

- `DeviceForm` is the **only** value under the OEM key in a tweak case — no OEM ever shipped it.
- No `XFSE*` tasks + no FSE package + `DeviceForm=46` ⇒ orphaned tweak.
- `grep -ril DeviceForm` over the user's scripts/Downloads usually finds nothing: these tools
  are binaries, or were deleted after use.

## The objection that kills this theory — and the answer

**"The registry value is old, so it can't be the cause."** False. On the GA403WR the value was
written **17 Aug 2026**; the wake failures began **27 Oct 2026** when 26H2 arrived carrying
`Feature_Servicing_GamingHandheldPowBtnFilter`. The classification had been silently wrong for
ten weeks and only started being *enforced* with the update. Compare the value's age against the
enforcing feature's arrival, never against the symptom onset.

## Reverting

Restore the classification only, and leave the three feature IDs enabled so Xbox Full Screen
Experience itself keeps working — `DeviceForm` says what the device *is*; the feature IDs are
what turn the shell on. If the tool is still installed, prefer its own disable path (it also
resets its feature IDs and removes its tasks). Verify no `XFSET-SetPanelDimensions` task is
still queued to write the value back.


## Applying the correction

```powershell
reg export "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM" "$env:USERPROFILE\Desktop\OEM-Backup.reg" /y
reg add    "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM" /v DeviceForm /t REG_DWORD /d 4 /f
# reboot
```

**CONFIRMED FIXED — GA403WR, Dec 2026.** The user applied the DWORD + reboot and reported
immediately: *"yes it worked."* Lid-open wake, keyboard, touchpad and power button all
behave normally again; no driver work, no BIOS, no reinstall.

### What it costs: the Settings › Gaming toggle (confirmed, and expected)

Setting `DeviceForm = 4` also **removes the "Full screen experience" option from
Settings › Gaming** on that machine — reported the same session: *"I did lose the option for
xbox fse application choice from my window settings menu, which i think the xbox fse tool
enabled."*

That is not a bug in the fix, and it is not something the tool wrote separately. Decompiling
the tool's own `XboxFullScreenExperienceTool.dll` shows it touches only:

```
HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM          → DeviceForm
HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Control Panel\DeviceRegion
feature IDs via Albacore.ViVe (52580392, 50902630, 59765208)
scheduled tasks (XFSET-SimulateTouchService, XFSET-SetPanelDimensions)
```

…with no "show the toggle" value anywhere. The Settings page decides on `DeviceForm` alone,
so **the toggle and the wake bug are the same switch**:

| `DeviceForm` | Settings › Gaming › FSE toggle | Mouse / keyboard / lid wake |
|---|---|---|
| **46** (handheld) | visible | **broken** |
| **4** (notebook) | hidden | **works** |

Options, in order of preference:

1. **Keep 4.** The setting *page* is hidden, not the feature — if FSE was already enabled it
   can still launch (Xbox app / Game Bar). Loses only the ability to flip it from Settings.
2. **Flip to 46 when you need to change FSE settings, back to 4 after.** `DeviceForm` is read
   at boot, so it is a reboot each way — workable, clunky.
3. **Stay at 46** and keep the wake bug. Only if FSE matters more than reliable wake.

### Side effect worth recording: the tool mutates feature state

Its "enable" path logs `Resetting Feature ID overrides before enabling` and its disable path
`Resetting Feature ID overrides before disabling`. On the GA403WR, after the revert,
`Feature_PEP` (62753472) had moved from `state=1 (disabled), priority 9` to `state=2
(ENABLED), priority 4` — i.e. an override was cleared and the OS default took over. Harmless
that session (wake worked), but it means **re-check feature states after touching these
tools**; they are not "one DWORD" instruments.

### The miss this reference exists to prevent

Chapter 4 of this same skill had carried `DeviceForm = 46` on this exact machine since the
game-settings investigation — it was written down, in this file tree, the whole time. Chapter
10 never queried it, and instead went: `wake_armed` → BT driver ladder → input suppression →
clamshell byte → PEP/WNF/`PoSetUserPresent` decompilation → ASUS EC package rollback → **ten
weeks of machine time** — before another user's agent found it with one `reg query`.

The generalisable rules:

- **Audit persistent tweaks before theorising about mechanism.** Any registry value a tweak
  tool wrote is a candidate cause; `DeviceForm`, `PlatformAoAcOverride`, EC/panel overrides,
  `EnableInputSuppression` — start from *"what has been modified on this box?"*, not *"how does
  the mechanism work?"*.
- **Cross-check findings between chapters.** A value that explains one symptom (hidden game
  settings) can explain a completely different one (wake filtering). Same key, different
  chapter — search the skill for the value, not only for the symptom.
- **Prefer the cheapest falsifier first.** One `reg query` beats 300 MB of disassembly; the
  expensive path is only justified once the cheap gates are eliminated.

**Ask before applying.** This user's rule is "validate, don't fix" unless they say otherwise.

## Relation to the suppression machinery in this skill

The suppression chain documented in `input-suppression-state-machine.md` /
`standby-suppression-pep-presence-chain.md` is real and was measured on this machine
(WNF `A3BD3075/41C6013D` going 0 → 1 at display-off). But if `DeviceForm = 0x2E`, that
state is downstream of a wake-intent gate that makes every suppression experiment
meaningless — which is exactly why `EnableInputSuppression=0` "restored input but never the
display". Ordering matters: **device form → wake-armed audit → suppression state → PEP
attribution**.
