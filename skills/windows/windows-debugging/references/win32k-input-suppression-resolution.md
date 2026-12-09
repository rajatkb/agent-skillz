# Win32k `INPUT_SUPPRESS_REQUEST` — the flag that explains "only the power button wakes it"

Round 5 of the 26H2 wake case (G14 GA403WR, RTX 5070 Ti Laptop, Windows 11 25H2/26H2, Oct 2026).
Rounds 1–3 (wake-arm / BT stack / clamshell) are in `wake-from-standby-forensics.md`; this file is the
resolution and the reusable method.

## Why it took five rounds

Every query up to this point had been filtered to the power subsystem:

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=506,507,...}
```

The suppression decision is mirrored by a **different provider — `Win32k`** — so it never appeared.
The flag was found by dumping *every* System event in a failure window with no provider filter and
reading it top-down.

## The evidence, verbatim

Failure window (`15:33:50 → 15:35:20`), full System log, no provider filter:

```
15:34:21.350  Win32k 700   Power Manager has requested suppression of all input (INPUT_SUPPRESS_REQUEST=1)
15:34:21.353  Win32k 700   (repeated — two Win32k sessions/desktops)
15:34:21.358  Kernel-Power 566   system session transitioned 0 → 1, Reason SessionUnlock
15:34:21.361  Kernel-Power 506   entering Modern Standby, Reason: Idle Timeout
        ── 26.6 s of display-off; every keystroke/click discarded at the input layer ──
15:34:47.960  Kernel-Power 507   exiting Modern Standby, Reason: Power Button
15:34:47.974  Win32k 701   Power Manager has NOT requested suppression of all input (INPUT_SUPPRESS_REQUEST=0)
```

The flip window (`04:44 → 04:50`) shows the first occurrence and the change ledger in one frame:

```
04:45:17.551  WindowsUpdateClient 43   Installation Started: ASUSTeK COMPUTER INC System Driver
04:45:23.250  SCM 7040 ×6              six ASUS services: disabled → auto start
04:45:24.031  WindowsUpdateClient 19   Installation Successful: ASUSTeK … (3.1.72.0)
04:45:46.394  Kernel-Power 109         shutdown transition: Power Action Reboot
04:46:02.130  Kernel-General 12        OS started
04:46:49.266  EventLog 6009            Windows 10.00.26300  (26H2 active)
04:46:50.029  SCM 7045                 AsusSAIO service installed
04:46:51.885  TPM-WMI 1041/1038        pre-attestation checks
04:46:51.891  Win32k 700 ×2            ← FIRST input suppression of the day
04:46:51.892  Kernel-Power 566 / 506   SessionUnlock, entering Modern Standby (Idle Timeout)
04:47:01–06   SCM 7040 ×6              ASUS services: auto → disabled (debloat re-applying)
04:48:46.546  WindowsUpdateClient 19   Windows 11, version 26H2 installed
```

## Day-grouped counts — the cut-over test

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Win32k'; Id=700,701} |
  ForEach-Object { $_.TimeCreated.ToString('yyyy-MM-dd') } | Group-Object | Select-Object Count,Name
```

```
Count Name
   90 2026-10-27     ← regression day
    4 2026-10-18
    8 2026-10-17     ┐ these all coincide with Hibernate-from-idle transitions —
   20 2026-10-11     │ 700/701 on real sleep is NORMAL, not the bug
    4 2026-09-20     │
   20 2026-09-12     ┘
```

First event of regression day, to the millisecond:

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Win32k'; Id=700; StartTime=(Get-Date).Date} |
  Sort-Object TimeCreated | Select-Object -First 8 |
  ForEach-Object { $_.TimeCreated.ToString('HH:mm:ss.fff') }
```
→ `04:46:51.891` (twice), then `10:47:00.816`, `10:56:48.467`, `11:16:05.133`, … i.e. **every**
display timeout, with nothing before the update reboot.

## What this ruled out, and why the eliminations had all failed

| Theory | Test | Result |
|---|---|---|
| Windows 26H2 feature update | uninstall enablement package → 25H2/26200.9711 | still broken |
| G-Helper (EC `Sleep` opcode at every monitor-off; clamshell mode) | quit the tray tool fully | still broken |
| ASUS SCI driver 3.1.72.0 (`ATKWMIACPIIO` bridge) | Roll Back Driver → 3.1.70.0 / `oem68.inf` | still broken |
| HID device power management | `MSPower_DeviceEnable=False` on keyboard, wired mouse, touchpad | still broken |
| Kernel-PnP 219 / `WUDFRd` on `HID\VID_0B05&PID_19B6&Col03` (documented GA403WR defect) | cleared power management per `ntd252/windows-sleep-fix-g14` | still broken |

All five were genuine falsifications and are still worth doing — but they were *all* above the layer
that was actually discarding input. Win32k suppression makes the device, driver, arming and OS-version
questions moot, which is exactly why "nothing I revert changes it".

## The fix and its two-part verification

```
HKLM\SYSTEM\CurrentControlSet\Control\Power\EnableInputSuppression : 1 (default) → 0
HKLM\SYSTEM\CurrentControlSet\Control\Power\EnablePowerButtonSuppression : optional, undocumented sibling
```
Elevated write + **reboot** (power controls are read at power-manager init). Reversible; MS "does not
recommend" disabling it because a jostled BT mouse in a bag can then wake the display.

Pass criteria — require **both**:
1. `Win32k 700` stops appearing on an ordinary 3-minute display timeout (it may still fire on hibernate).
2. `powercfg /sleepstudy` exit reason becomes `Input Mouse` / `Input Touchpad` instead of `Power Button`.

### Correction after measurement — this restores input, not the display

Measured later on the same machine with a 250 ms WNF probe (`scripts/wnf-state-probe.cs`):

```
state 0 = no suppression   (input works AND display-on request is issued)
state 1 = suppressed       (input dropped by hidclass/win32k)
state 2 = opted out        (input works, display-on request STILL never issued)
```

Setting `EnableInputSuppression = 0` moves the state `1 → 2`. Caps Lock then toggles and typing
works, but the panel stays black. So the registry switch answers only one question — *"is
suppression what is eating my keystrokes?"* — and is **not** a cure for "screen stays off". Do not
present it to the user as the fix, and do not re-run it expecting a different result.

## Why the display still stays off — win32k has its own gate

`PoSetUserPresent` is the only call that asks the platform to light the panel. In `win32kfull.sys`
both call sites are wrapped in the same test:

```
14018941d  call [gSharedInfo]              ; session/global info
140189429  cmp  word ptr [rax+0xdc08], 0   ; session protocol type
140189430  jne  skip                       ; non-console session → no display-on request
140189432  call PoSetUserPresent
```

`+0xdc08` is written by `SetProtocolType` (symbol lives in `win32kbase.sys`), so it is the session's
protocol/transport type — not a suppression flag. Local console qualifies; RDP/indirect sessions do
not. Diagnostic consequence: on a local console this gate is normally **open**, so a dark panel with
live input means *no user presence was signalled upstream* (hidclass side), not that win32k refused
to act. State which of the two you have before proposing a lever.

### Locating such a call when grep fails (IAT resolution)

objdump listings of Windows binaries show imports as bare IAT slots, so grepping the symbol name
returns zero hits (`grep PoSetUserPresent nt.asm` → 0) even though the module clearly imports it.
Resolve the IAT VA first, then grep for that address:

```python
import pefile
pe = pefile.PE('/mnt/c/Windows/System32/win32kfull.sys')
for e in pe.DIRECTORY_ENTRY_IMPORT:
    for imp in e.imports:
        if imp.name and b'UserPresent' in imp.name:
            print(hex(imp.address), imp.name.decode())   # → 0x1403e1ca8  PoSetUserPresent
```

Same trick maps the HID consumer: `hidclass.sys` IAT `0x180034328` = `ExQueryWnfStateData`,
`0x180034378` = `ExSubscribeWnfStateChange` → subscription at `0x180042412`, callback at
`0x180018320`, state cached per HID collection at `+0x6f0`.

## Still open at hand-off

*What* flipped the power manager's condition at 04:46:51 is not established. The knob read `1` (its
default) both before and after, so the value was not the change — the *assertion behaviour* changed.
The documented preconditions (lid closed + no external display) were never met: every failing 506
recorded `LidOpenState=true`, `ExternalMonitorConnectedState=true`. Candidate explanations to test
once the symptom is gone: platform state left by the 04:45 OEM driver/service re-registration, or an
EC/ACPI state latched by the update's reboot (survives Windows restarts; only a full power removal
clears EC RAM).

## Reusable side-techniques from this case

Elevated PowerShell from WSL, output retrieved via a temp file (UAC child's stdout does not come back):

```bash
ENC=$(cat enc.txt)   # base64 of a UTF-16LE script — sidesteps nested-quote hell entirely
powershell.exe -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-EncodedCommand','$ENC'"
cat /mnt/c/Users/<u>/AppData/Local/Temp/out.txt
```

```python
# encode the script
import base64; base64.b64encode(script.encode('utf-16-le')).decode()
```

Reading a huge `sleepstudy` HTML without dumping 4 MB into context: find `"ScenarioInstances":`,
bracket-match the array, `json.loads`, then print `Type == 1` rows
(`EntryTimestampLocal`, `EnterReason`, `ExitReason`, `Duration`). `scripts/sleepstudy_exit_reasons.py`
in this skill does this plus the per-day tally.

WSL/UTC trap when diffing DriverStore for the update day:

```bash
# NTFS mtimes read as UTC in WSL — a 04:45 local install is 23:15 UTC the previous day.
find /mnt/c/Windows/System32/DriverStore/FileRepository -maxdepth 1 -type d \
     -newermt "2026-10-26 18:00" ! -newermt "2026-10-27 13:00" -printf '%TH:%TM UTC  %f\n'
```
The first attempt (`-newermt "2026-10-27 00:00"`) silently missed the OEM driver that launched the
whole investigation.

## Sources

- `learn.microsoft.com/en-us/windows-hardware/customize/power-settings/power-controls-enableinputsuppression` — value semantics, clamshell intent, the 24H2 power-button-suppression note
- `learn.microsoft.com/en-us/windows-hardware/design/device-experiences/modern-standby-wake-sources` — *"user input … must always wake the SoC from the deepest idle state and turn on the display, unless the lid is closed and input suppression is engaged"*; also the 24H2 battery-drain wake-source throttling note
- `learn.microsoft.com/en-us/windows/release-health/status-windows-11-26h2` — no wake/display entry (checked Oct 2026)
- `ntd252/windows-sleep-fix-g14` + r/ZephyrusG14 Kernel-PnP 219 write-up (keyboard power management fix; GA403WR listed)
- `seerge/g-helper#6241` — same-model 26H2 report (freezes, fixed by disabling the CPU temp limit)
