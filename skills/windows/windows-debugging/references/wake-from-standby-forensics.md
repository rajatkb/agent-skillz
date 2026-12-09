# Wake-from-standby forensics — worked case (G14 GA403, Windows 11 26H2, Oct 2026)

Symptom as reported: *"after updating Windows to 26H2, whenever my screen is off, waking it requires pressing the power button — clicking my Bluetooth mouse doesn't work."*

Everything below is read-only output. No settings were changed.

## Timeline correlation

`Get-HotFix` + Setup log:

```
KB5121794  26-10-2026
KB5127694  26-10-2026      <- 26H2 feature update pair
KB5127648  14-10-2026
```

```
Setup 2026-10-27 04:46 | 2 | Package KB5127694 was successfully changed to the Installed state.
Setup 2026-10-27 04:46 | 2 | Package KB5121794 was successfully changed to the Installed state.
Setup 2026-10-27 04:45 | 4 | A reboot is necessary before package KB5127694 can be changed to the Installed state.
```

Registry: `DisplayVersion 26H2`, `CurrentBuild 26300`, `UBR 9711`. First "power button required" wake after the update: 10:57 same day.

## Sleep states

```
powercfg /a
  Standby (S0 Low Power Idle) Network Disconnected
  Hibernate
  Fast Startup
  ...
  Standby (S0 Low Power Idle) Network Connected
    Connectivity in standby is disabled by policy.
```

S1/S2/S3/Hybrid Sleep all unavailable (firmware + Device Guard + hypervisor reasons). Only S0 Low Power Idle exists → HID wake is governed by the wake arm + whether the BT controller stays powered during DRIPS.

## Wake device lists

```
powercfg -devicequery wake_armed
HID-compliant mouse (003)

powercfg -devicequery wake_programmable
Microsoft Input Configuration Device
ASUS Precision Touchpad
USB4 Root Router (1.0)
HID-compliant mouse (003)
```

No MediaTek Bluetooth Adapter, no BLE HID node, no BTHLE enumerator in either list → the Bluetooth path offers **no** wake capability, which is why the mouse's Device Manager Power Management tab is absent. Only one mouse node is wake-capable, and powercfg cannot name it (all mice are `HID-compliant mouse`).

Power management / wake flags:

```
MSPower_DeviceEnable      (root\wmi) — HID|BTH|USB_13D3 filtered
USB\VID_13D3&PID_3602&MI_00\...                              = True    (MediaTek BT adapter)
BTHLEDevice\{00001812...}_DEV_VID&02045E_PID&0B13_...        = True    (Xbox controller)
BTHLEDevice\{00001812...}_DEV_VID&02046D_PID&B034_...        = True    (Logitech MX Master 3S)
BTHLEDevice\{00001812...}_DEV_VID&023151_PID&5004_...        = True    (Kreo Swarm65 BT1)

MSPower_DeviceWakeEnable  (root\wmi) — 4 instances total, no HID mouse, no BT adapter
USB4\ROOT_DEVICE_ROUTER&VID_1022&PID_151C\...   = False
HID\ASCE1206&Col01\...                           = True     <- ASUS Precision Touchpad
HID\ASCE1206&Col02\...                           = False
HID\ASCE1206&Col03\...                           = False
```

## CM_POWER_DATA per mouse node (`DEVPKEY_Device_PowerData`)

| Device | Capabilities | DeepestSystemWake |
|---|---|---|
| `HID\ASCE1206&Col01` (ASUS Precision Touchpad) | 0x89 = D0+D3+**wake-from-D3** | 5 = Hibernate |
| `HID\VID_258A&PID_002A` (USB mouse) | 0x7F = D0..D3 + wake-from-D0/D1/D2 | 1 = Working (S0) |
| `HID\{00001812...}046D/B034` (MX Master 3S BLE) | 0x5D = D0+D2+D3 + wake-from-D0/D2 | 1 = Working (S0) |
| `HID\VID_0B05&PID_19B6` (ASUS HID) | 0x7F | 1 = Working (S0) |

Only the touchpad reports a system-level wake capability; every mouse node reports it can wake only from the working state. Matches `wake_programmable` having exactly one armed input cluster beyond the touchpad.

## Timeouts (hex seconds, AC / DC)

```
VIDEOIDLE      AC 0xb4 = 180 s   DC 0xb4 = 180 s
STANDBYIDLE    AC 0     never    DC 0xb4 = 180 s
HIBERNATEIDLE  AC 0     never    DC 0x708 = 1800 s
RTCWAKE        AC 0 (disabled)   DC 0 (disabled)
HYBRIDSLEEP    AC 1              DC 1   (moot: S3 unavailable)
```

On AC there is no idle-sleep and no hibernate leg at all → a plugged-in reproduction cannot be a hibernate problem; it is purely the missing BT wake path.

## Last episode, Power-Troubleshooter Event 1 (raw XML)

```
TimeCreated 2026-10-27T05:27:33Z
SleepTime   2026-10-27T05:26:49Z
WakeTime    2026-10-27T05:27:32Z
SleepDuration 2996   WakeDuration 2722   DriverInitDuration 2476   BiosInitDuration 9287
HiberWriteDuration 2144   HiberReadDuration 1324   HiberPagesWritten 355121
TargetState 6   EffectiveState 5
WakeSourceType 0     WakeSourceTextLength 0     WakeTimerOwnerLength 0
```

- `WakeSourceType 0` renders as **"Wake Source: Unknown"** → Windows could not attribute the wake to a device; consistent with the EC power-button path.
- `HiberPagesWritten 355121` → a hiberfile really was written/read in this transition (values vary per episode: other episodes show 746372 / 848461).
- Earlier episodes on 2026-10-17 also carry TargetState 5 / EffectiveState 5 with hiberfile numbers.

## Kernel-Power 42 / 107 (do not use for the timeline)

```
2026-10-27 10:56:54 | Id=107 | The system has resumed from sleep.
2026-10-27 10:56:51 | Id=42  | The system is entering sleep. Sleep Reason: Application API
2026-10-17 23:54:33 | Id=42  | ... Sleep Reason: Hibernate from Sleep - Fixed Timeout
```

107/42 land 3 s apart while the Power-Troubleshooter event places the same wake 38 s later — the two providers do not share a clock for these transitions. Trust `SleepTime`/`WakeTime` inside Power-Troubleshooter Event 1.

## Bluetooth stack versions

```
MediaTek Bluetooth Adapter            1.1045.0.566   (12-06-2025)   USB\VID_13D3&PID_3602
Microsoft Bluetooth Enumerator        10.0.26100.9711
Microsoft Bluetooth LE Enumerator     10.0.26100.9711
Microsoft Bluetooth Avrcp Transport   10.0.26100.9549   (17-09-2026)
```

`10.0.26100.x` on a 26H2 machine is normal — 26H2 shares the servicing branch, so inbox driver version strings do not prove the update didn't apply. Newer MediaTek packages seen in the wild: 1.1045.0.567, 1.1147.0.627.

## External corroboration

- Microsoft Q&A 5819636 — after 25H2, external BT keyboard/mouse stop waking a **clamshell** Modern Standby laptop "even though `powercfg -devicequery wake_armed` shows them armed". Microsoft moderator answer: input suppression while the lid is closed is by design; workarounds offered are the power button, `powercfg -h off` (hybrid-sleep angle), or a USB input device.
- ASUS FAQ 1042630 — if the device transitioned into **hibernate** after a period of sleep, "the device cannot be awakened via the keyboard; you must press the power button".
- `ntd252/windows-sleep-fix-g14` (GitHub) — G14 GA401QEC/GA403WR Modern Standby sleep/wake issues, incl. the Kernel-PnP 219 / WUDFRd keyboard-power-state hang; fix is unchecking "Allow the computer to turn off this device to save power" on the USB input device.
- `admin365.blog` (Aug 2026) — Windows 11 now transitions Modern Standby → hibernate on low battery, i.e. the hibernate leg of S0 machines is being touched by recent releases.

## Fix ladder presented to the user (ID-tagged, one applied at a time) — **SUPERSEDED, see Round 2**

> ⚠️ This ladder was built before the decisive datum arrived. It assumes a *single-device* wake failure. One round later the user reported **the touchpad and nothing-else-but-the-power-button also failing**, which voids A–E entirely (the BT wake path is irrelevant if no input wakes the machine). Keep it only for the genuinely BT-only case.


| ID | Action | Cost |
|---|---|---|
| A | Clear power management on BT radio + the three BLE HID nodes (`MSPower_DeviceEnable=False`) | small standby battery drain; best chance of restoring BT wake |
| B | Enable `ConnectivityInStandby` (`f15576e8-98b7-4186-b944-eafa664402d9` = 1) so the combo chip stays up in standby | small battery cost, reversible |
| C | Update/rollback the MediaTek BT driver, reboot, re-check `wake_programmable` for a BT entry | needs an ASUS package + reboot |
| D | Pair the mouse via a Logi Bolt/USB receiver — USB HID is the path that is wake-armed and survives feature updates | needs the dongle |
| E | Set `HIBERNATEIDLE` DC 1800 s → 0 so a long idle can never land in hibernate | loses hibernate-on-idle power saving; does not fix BT wake |

---

# Round 2 — the actual cause: Modern Standby input suppression

User's follow-up: *"even my laptop touchpad is not getting the screen on, only pressing power button … and I don't think it sleeps when the screen is off."* Both halves were correct, and that sentence re-ordered the whole diagnosis.

## Kernel-Power 506/507 session records (the decisive evidence)

Compact dump (PowerShell, one-liner in SKILL.md Step 5). Same day, after the 04:46 update:

```
10:47:00 ENTER 506 reason=12 lid=true extMon=true
10:47:47 EXIT  507 reason=1 sleepEntered=false screenOff=46785ms  active=46786ms  inSupp=0 pwrBtnSupp=0 monOn=1000ms drips=0 modernActions=7/0
10:57:32 ENTER 506 reason=20
10:57:33 EXIT  507 reason=1 ... screenOff=1345ms   active=1346ms   inSupp=0 ...  monOn=1109ms
11:16:05 ENTER 506 reason=12
11:18:45 EXIT  507 reason=1 ... screenOff=160852ms active=160852ms inSupp=0 ...  monOn=670ms
11:19:02 ENTER 506 reason=1
11:19:26 EXIT  507 reason=1 sleepEntered=TRUE screenOff=3279ms active=23929ms inSupp=1 pwrBtnSupp=1 monOn=697ms
11:29:39 ENTER 506 reason=12
11:31:04 EXIT  507 reason=1 ... screenOff=84557ms  active=84557ms  inSupp=0 ...  monOn=661ms
```

Reading:

- `SleepEntered=false`, `DripsResidencyInUs=0`, `DripsTransitions=0`, and `ScreenOffDurationInUs == ActiveResidencyInUs` in every session — **screen off, CPU fully active, never DRIPS**. The 26 Oct session is the extreme case: `screenOff=31,166,129 ms` (8.7 h) with `active` identical.
- `InputSuppressionActionCount=1` + `PowerButtonSuppressionActionCount=1` on the 11:19 session → the power manager logged that it **saw and discarded** one input action and one power-button action.
- `MonitorPowerOnTime` 661–1109 ms on every exit → the panel path is healthy; when Windows decides to wake, the monitor comes back in <1.2 s. Rules out GPU/DWM/panel-relight as the cause, with no driver work needed.
- `LidOpenState=true`, `ExternalMonitorConnectedState=true` in all 506 entries.
- Event 42 at 10:56:51 carried `TargetState=6 EffectiveState=5 Reason=4` plus a 355,121-page hiberfile — one real hibernate episode coexists with the screen-off sessions; it is not the recurring symptom.

## The knob

```
HKLM\SYSTEM\CurrentControlSet\Control\Power
  EnableInputSuppression          1     <- default; 0 disables
  EnablePowerButtonSuppression    1
  HibernateEnabledDefault         1
```

MS docs (`/windows-hardware/customize/power-settings/power-controls-enableinputsuppression`): value `1` = enabled (default), `0` = disabled; the feature targets *Modern Standby clamshell systems … lid closed and no external display connected*; since 24H2 it also evaluates on AC and **suppresses the power-button action**; "if an external display is connected while the lid is closed, input suppression does not apply". Documented preconditions were **not** met here (lid open, external monitor attached) yet suppression fired → over-broad application in 26H2.

Fix proposed (elevated + reboot, reversible):

```
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Power" /v EnableInputSuppression /t REG_DWORD /d 0 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Power" /v EnablePowerButtonSuppression /t REG_DWORD /d 0 /f
```

Trade-off stated to the user: accidental wakes return (a BT mouse nudged inside a bag can wake the machine). Verification: after reboot re-read 506/507 — `InputSuppressionActionCount` must stop incrementing and one mouse click must end a session.

## What ruled out the other branches

- **GPU / DWM / MPO:** zero `4101/4102/4103` display-driver resets anywhere in the log; `MonitorPowerOnTime` <1.2 s per exit. (Machine also carries the Chapter 2 MPO workaround keys: `OverlayTestMode=0`, `OverlayMinFPS=0`, `DisableOverlays=1` — they survived the 26H2 upgrade.)
- **Hibernate:** `STANDBYIDLE`/`HIBERNATEIDLE` are 0 on AC, and the sessions show `SleepEntered=false`, so a plugged-in reproduction cannot be hibernate.
- **Bluetooth wake arming:** dead end once the touchpad failed — the touchpad was armed (`MSPower_DeviceWakeEnable=True`, deepest wake = Hibernate) and still did not wake the screen.
- **26H2 known issues** (`status-windows-11-26h2`, page dated 2026-10-21): AVD black screen after sign-in, RDP `0xC000000D`, AC-3 audio, domain trust, USB audio Class 1.0 — nothing about wake/display-off, so no official fix is pending.

## Two discriminators that stayed unresolved (useful if this recurs)

- Whether the exit `Reason=1` records mean "input" or "power button" — no Microsoft enum is published for the 506/507 `Reason` field, and the rendered messages omit it. Don't assert either.
- Whether a plain **keyboard** keypress (vs pointing devices) also fails — the user never tested it; under suppression it should. Ask for that single test before touching anything, it is the cheapest possible confirmation.

---

# Round 3 — `powercfg /sleepstudy` settles it (SUPERSEDES Round 2)

Round 2 above (input suppression) was **wrong**, and the reason is worth keeping: the `InputSuppressionActionCount=1` that carried the conclusion appeared in exactly one session. Every later failing session — including the 27-minute one in which the user typed and clicked repeatedly — recorded `inSupp=0 pwrBtnSupp=0`. A single non-zero counter is not a mechanism.

## What the user reported at this point

1. Touchpad **and** keyboard also fail; only the power button brings the panel back. (Kills every BT-specific theory.)
2. "I don't think it sleeps when the screen is off." (Correct — see the DRIPS fields in Round 2.)
3. Notepad test: typed a lot while the screen was off, nothing landed in Notepad, **and they had to sign in again afterwards.**

Point 3 is a trap: the session was **locked**, so keystrokes went to the secure desktop and could never reach Notepad. The test was invalid as designed, not evidence. Confirmation that the session locks: `Microsoft-Windows-IsolatedUserMode` Id 1 `BioIso.exe` (Windows Hello trustlet) starting 9 s / 13 s after the two wakes.

## The instrument: `powercfg /sleepstudy`

Needs elevation. Run once from WSL with one UAC prompt, alongside the two other admin-only queries:

```bash
powershell.exe -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-Command','powercfg /sleepstudy /output C:\Users\<user>\AppData\Local\Temp\ss.html; powercfg /requests | Out-File -Encoding utf8 C:\Users\<user>\AppData\Local\Temp\req.txt; powercfg /energy /output C:\Users\<user>\AppData\Local\Temp\en.html /duration 15'"
```

Outputs (read them from `/mnt/c/Users/<u>/AppData/Local/Temp/`, never into context raw): `ss.html` ≈ 4.3 MB, `req.txt` ≈ 130 B, `en.html` ≈ 54 KB.

`ss.html` carries the whole report as JSON inside a `<script>`. Extract with `execute_code`:

```python
import json
s = open('/mnt/c/Users/<u>/AppData/Local/Temp/ss.html', encoding='utf-8', errors='ignore').read()
i = s.find('"ScenarioInstances":'); start = s.index('[', i); depth = 0
for j in range(start, len(s)):
    if s[j] == '[': depth += 1
    elif s[j] == ']':
        depth -= 1
        if depth == 0: end = j + 1; break
arr = json.loads(s[start:end])          # 64 sessions here
for x in arr:
    if x['Type'] == 1:                   # 1 = Modern Standby session
        print(x['EntryTimestampLocal'], '->', x['ExitTimestampLocal'],
              'enter=', x['EnterReason'], 'exit=', x['ExitReason'])
```

`Type` values seen: 0 = screen on/off span (`EnterReason=MonitorOn`, `ExitReason=MonitorOff`), 1 = Modern Standby session, 2 = sleep transition, 6 = hibernate/API sleep, 11 = odd short span.

## The result — a clean before/after across the update boundary

| Date | Modern Standby sessions | Exit reason |
|---|---|---|
| 2026-10-20 → 10-26 | 20 | **Input Mouse** ×18, **Input Touchpad** ×2, **Input Keyboard** ×1 — zero power-button exits |
| 2026-10-27 02:29 | 1 | Input Mouse (last good session) |
| 2026-10-27 04:09 | 1 | AC/DC Display Burst *(update staging)* |
| **2026-10-27 04:46:51 → 12:30** | **8** | **Power Button — every single one** |

`04:46:51` is the reboot that completed KB5121794 + KB5127694 (Setup log). The first post-update session is the first session ever to end on `Power Button`, and every one since does; entry reason stays `Video Idle Timeout` (normal 180 s display timeout). `powercfg /requests` in the same step: `DISPLAY: None. SYSTEM: None. AWAYMODE: None. …` → nothing holds the machine awake.

**Verdict:** input events stopped reaching the power manager as wake events at the update boundary. Windows does not name a device in any post-update session — it never sees one. Not suppression (counters 0), not the display path (`MonitorPowerOnTime` 0.62–1.1 s on exit), not a blocker (`/requests` empty), not per-device (four different buses fail: BLE mouse, USB mouse, USB keyboard, I²C-HID touchpad). An OS-level regression on this AMD/Modern-Standby platform — a setting or driver re-arm cannot restore it.

## `powercfg /energy` side findings from the same run

```
Errors:  Power Policy:Sleep timeout is disabled (Plugged In)
         USB Suspend:USB Device not Entering Selective Suspend — USB\VID_0B05&PID_19B6 (internal keyboard)
         USB Suspend:USB Device not Entering Selective Suspend — USB\VID_258A&PID_002A (USB mouse)
Warnings: USB Suspend:USB Device Rarely Entering Selective Suspend — USB\VID_13D3&PID_3602 (MediaTek BT, 4% suspended)
          Platform Timer Resolution:Outstanding Timer Request — Cloudflare WARP.exe (10000)
```

## Options given (ID-tagged, one at a time)

| ID | Action | Note |
|---|---|---|
| A | Re-register HID wake: `powercfg -devicedisablewake` / `-deviceenablewake` on the touchpad + armed mouse, and set USB selective suspend = Disabled in the Balanced scheme | 10 min, reversible; low odds but it is the only software re-registration available |
| B | Roll back the feature update (`Settings → Recovery → Go back`, or `DISM /Online /Remove-Package` for KB5121794 + KB5127694) | only certain restore; ~10-day rollback window; the machine demonstrably worked for 8 days of standby sessions beforehand |
| C | Live with it (long display timeout) + file Feedback Hub with the before/after table | 26H2 release-health page lists nothing about wake, so nothing is pending |

## Checkpoint state at end of session

A was recommended first, then B while the rollback window is open. **No change had been applied** — the user had not yet given the go-ahead when the session ended, so this case is still open and starts again at option A. *(Superseded by Round 4 for the rollback mechanics: the restore is cheaper than "B" implied.)*

---

# Round 4 — public corroboration sweep + rollback identity

User: *"can you search over the internet for this problem for this device"* (ASUS ROG Zephyrus G14 GA403WR, AMD Ryzen AI 9 HX 370 + RTX 5070 Ti, 26H2).

## What is publicly on record: nothing matching

| Source | Result |
|---|---|
| `status-windows-11-26h2` known-issues table (page dated 2026-10-21) | 5 items — AVD black screen after sign-in, RDP `0xC000000D`, AC-3 audio, domain trust, USB audio Class 1.0. **No sleep/wake/display entry.** |
| `learn.microsoft.com/api/search` (Q&A + docs) | Only the 25H2 clamshell thread (5819636) and a generic "keyboard & mouse no longer wake" thread (5925619) whose answer is just `wake_armed`. Nothing 26H2-specific. |
| GitHub issues API (`repo:seerge/g-helper`, `repo:ntd252/windows-sleep-fix-g14`, phrase `"26H2" "modern standby"`) | [g-helper #6241](https://github.com/seerge/g-helper/issues/6241) — **same model GA403WR, opened the same day, "Windows 11 26H2"**, but the symptom is freezes/hangs fixed by disabling the CPU temp limit in G-Helper. No repo anywhere reports lost Modern Standby input wake. |
| Reddit `r/ZephyrusG14` (search JSON + old.reddit) | Blocked ("Blocked" HTML), no index hits either. |
| elevenforum / ASUS ROG forum | Cloudflare wall on curl *and* browser; search-engine indexes show no matching thread. |
| ASUS FAQ 1042630 | "Only the power button wakes it" is documented — but only for the *hibernate* transition, which does not apply here (`SleepEntered=false`). |
| `whats-new-windows-11-version-26h2` | One adjacent line only: *"USB improvements increase reliability for displays connected through USB4 docks and hubs, particularly when devices resume from standby."* So 26H2 did touch resume paths. |

## The contract this machine violates (best citation for a bug report)

`windows-hardware/design/device-experiences/modern-standby-wake-sources`:

> "User input through these devices must always wake the SoC from the deepest idle state and turn on the display, unless the lid is closed and input suppression is engaged."

and the only documented exception:

> "Starting in Windows 11, version 24H2, … If excessive battery drain is detected, most wake sources will be disabled. In this state, the device can be woken from Modern Standby by pressing the power button **or opening the lid**."

Neither applies: AC power, no drain event, lid open — and lid-open did not wake it either. That gap between the documented contract and the observed behaviour is what makes this reportable rather than user error.

## Later confirmation: lid-open is dead too

```
13:51:24 EXIT 507  lidOpen=true extMon=true  screenOff=4286.4s (71 min)  sleepEntered=false  inSupp=0 pwrSupp=0
13:51:31 ENTER 506 reason=1  lidOpen=true extMon=true
13:51:34 EXIT  507 lidOpen=true  sleepEntered=true  screenOff=0.3s  inSupp=1 pwrSupp=1
```

A 71-minute session with the lid reporting open the whole time still ended only on `Power Button` — so lid-open (an ACPI wake source, independent of HID) is dead as well. Every wake source except the EC power-button path is gone.

## Rollback identity (the useful discovery of this round)

26H2 here is an **enablement package**, not an in-place upgrade — read-only, no elevation:

```
HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\Packages
  Microsoft-Windows-Ge-Client-Server-26300-Version-Enablement-Package~31bf3856ad364e35~amd64~~10.0.26100.9544
  Microsoft-Windows-Ge-Client-Server-26300-Version-Enablement-Payload-Package~31bf3856ad364e35~amd64~~10.0.26100.9544
  Package_for_KB5121794~31bf3856ad364e35~amd64~~26100.9544.1.2      (state 112 = installed)
  Package_4_n_for_KB5127694~...                                     (LCU component packages)
```

So the restore is **one uninstall + one reboot**, not a downgrade: Settings → Windows Update → Update history → Uninstall updates → the 26H2/KB5121794 entry. `DISM /Online /Remove-Package` is the last resort. Block re-offer with pause-updates or `TargetReleaseVersion=1` / `TargetReleaseVersionInfo="25H2"` under `HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate`. Pass/fail afterwards: one display timeout, then sleepstudy must show `Input Mouse` again.

## Round 5 — rollback mechanics verified on the machine

Three read-only checks that change what you tell the user:

1. **`Test-Path C:\Windows.old` → `False`.** No in-place upgrade happened, so *Settings → System → Recovery → "Go back"* is **not present**. Don't include it in the instructions for this machine.
   ```
   HKLM\SYSTEM\Setup  SystemSetupInProgress=0  SetupType=0  Upgrade=<empty>
   ```
2. **The feature pack is confirmed as the version carrier** (elevated, one UAC):
   ```
   dism /online /get-packageinfo /packagename:Microsoft-Windows-Ge-Client-Server-26300-Version-Enablement-Package~31bf3856ad364e35~amd64~~10.0.26100.9544
     Release Type : Feature Pack        Install Client : UpdateAgentLCU
     Install Time : 26-10-2026 23:16    Restart Required : Possible    State : Installed
   dism /online /get-packages  →  Package_for_KB5121794~31bf3856ad364e35~amd64~~26100.9544.1.2 | Installed | Update | 26-10-2026 23:16
   ```
   Removing only the KB5121794 *Update* leaves the build at 26300; the **Feature Pack** row is what carries 26200 → 26300. Settings' "Uninstall updates" handles the pair; DISM may refuse the enablement package (`0x800f0825`).
3. **Restore points exist and include a pre-update one** (elevated `Get-ComputerRestorePoint`):
   ```
   2026-10-26 22:38 UTC  Windows Modules Installer   <- 04:08 IST, created as 26H2 began installing
   2026-10-23 20:30      Windows Update
   2026-10-23 20:30      Windows Update
   2026-10-20 00:36      Windows Update
   ```
   `rstrui` → the "Windows Modules Installer" snapshot is the fallback if the uninstall is refused — and the cheapest evidence that the OS can be put back.

Escalation ladder handed to the user (Route 1 Settings → Route 2 DISM → Route 3 System Restore), then `TargetReleaseVersion=25H2` to stop re-offer, then the sleepstudy pass/fail.

Two command-plumbing gotchas from this round: elevated output redirected inside the wrapper (`Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-Command','dism … > C:\…\dism.txt 2>&1'`) lands as **UTF-16LE** — read it with `iconv -f UTF-16LE -t UTF-8`; and don't pipe the elevated command's output through `Select-String` inside the wrapper (it silently produced nothing here) — write the whole thing to a file and filter on the WSL side.

## Still open at hand-off

- Option A (re-register HID wake + USB selective suspend off) not attempted.
- G-Helper fully-exited test not attempted (worth one cycle: EC/power writes + a same-model 26H2 bug report).
- Feedback Hub report drafted in chat, not filed.
- Rollback mechanics confirmed (Round 5) but **not executed** — waiting on the user's choice of Route 1/2/3.

---

# Round 6 — a second variable changed in the same reboot (ASUS ACPI driver)

User: *"Can you check something, there was another Asus update today."* They were right, and it invalidates the single-variable verdict of Round 3.

## What landed, and when

`Get-ChildItem 'C:\Windows\System32\DriverStore\FileRepository' | ? Name -match asus` → three asussci2 packages, newest written on the update day:

```
asussci2.inf_amd64_197d319fab43e0fe  [10/27/2026 04:45:22]  DriverVer = 09/14/2026,3.1.72.0   <- NEW
asussci2.inf_amd64_ec0a7aca8834d5bc  [10/14/2026 05:29:18]  DriverVer = 08/19/2026,3.1.70.0   <- ran during every good session
asussci2.inf_amd64_40d9f1ecf566b220  [09/15/2026 03:29:17]  DriverVer = 08/04/2026,3.1.68.0
```

Active binding: `Get-PnpDevice -Class System` → **ASUS System Control Interface v3**, `DriverVersion=3.1.72.0`, `DriverDate=09/14/2026`, `DriverInfPath=oem76.inf`, provider ASUSTeK.

What `asussci2.inf` installs (grepped from the INF itself):

```
AddService = ATKWMIACPIIO, , …        ServiceBinary = %13%\%OptimizationFolder%\AsusWmiAcpi.sys
AddService = ASUSOptimization / ASUSSystemDiagnosis / ASUSSystemAnalysis
AddService = ASUSSoftwareManager / AsusAppService / ASUSSwitch
```

So the new package delivers **the ASUS WMI/ACPI kernel bridge** plus `AsusSAIO` and re-registers six ASUS services.

## Same-boot fingerprint (System log 7045 = service installed, 7040 = start-type change)

```
04:45:18–04:45:23  asussci2 3.1.72.0 staged; six ASUS services disabled → auto
04:46:01           boot session
04:46:49           AsusSAIO service installed
04:46:51           KB5121794 + KB5127694 → Installed   (Setup log)
04:47:01–04:47:06  six ASUS services auto → disabled      (debloat re-applying)
```

`04:45:22` (driver) and `04:46:51` (OS) are ~90 s apart, in one reboot. **The "cut-over at the update boundary" table from Round 3 has two candidate causes, not one** — and the driver is the better suspect on priors, because 3.1.70.0 was loaded for every good session (Oct 14 → Oct 26, 20 sessions all exiting on `Input Mouse`) while 3.1.72.0 is loaded for every failing one.

## Consequence for diagnosis ordering

Test the **cheapest** single variable first, not the biggest:

1. **Roll back the OEM driver** — Device Manager → System devices → *ASUS System Control Interface v3* → Driver → **Roll Back Driver** (previous package still in `DriverStore\FileRepository`, so the button is live) → reboot → retest + sleepstudy.
2. Only if that fails, uninstall the enablement package.
3. If the driver rollback fixes it, pin it against Windows Update (`Do not include drivers with Windows Updates`).

## Lesson to carry into any "it broke right after feature update X" case

A feature update and an OEM ACPI/EC/platform driver very often arrive in the **same** reboot — Windows Update stages the driver, the servicing stack flips the version, and the OEM services re-register in between. Before writing "the OS regressed", run the three checks from SKILL.md Step 7 (DriverStore mtimes, bound driver version, 7045/7040 for the update day). A single-variable conclusion from a multi-variable change is the failure mode this whole case kept repeating — five rounds of it.

---

# Round 7 — the rollback came back NEGATIVE (and what that leaves)

User: *"The issue is not fixed despite the rollback, that's my issue."* That is the most informative single message in the whole case.

## Rollback verified as complete, symptom unchanged

```
Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
  DisplayVersion : 25H2      CurrentBuild : 26200      UBR : 9711
dism /online /get-packages  →  Image Version: 10.0.26200.9711
                               no 26300 feature pack, no Package_for_KB5121794
Get-HotFix (newest)          →  KB5120708 27-10-2026 | KB5127648 14-10 | KB5127647 13-10
```

Build went 26300.9711 → 26200.9711, both 26H2 packages gone, no reboot-pending flags (`CBS\RebootPending` and WU `RebootRequired` both absent). **Screen-off still needs the power button.** So the OS version was not the variable — Round 3's "OS-level regression" verdict is refuted even though its evidence (the sleepstudy before/after table) remains valid. A dated cut-over proves *when*, never *what*.

## Post-rollback artifacts the user read as "the update won't go away"

- **`KB5120708`** = .NET Framework 4.8.1 rollup, `Package_for_DotNetRollup_481~31bf3856ad364e35~amd64~~10.0.9344.1`, `Description: Fix for KB5120708`, installed 27-10 09:25 — Windows Update installed it *after* the revert. Not uninstallable: `dism /online /get-packageinfo` → `0x800f0805 "The specified package is not valid Windows package"`.
- **`KB5127690`** (.NET Framework security update, Oct 2026) still pending in WU — pending ≠ installed, so there is nothing to uninstall.
- **Update history keeps `Windows 11, version 26H2  26-10-2026 22:38`** forever; trying to uninstall that line fails because there is nothing left. History is a log; `DisplayVersion`/`CurrentBuild` plus a DISM sweep are the truth.

## The last two variables, and how they scored

**ASUS SCI 3.1.72.0 — downgraded by binary diff, no reboot needed.** All three `asussci2` packages ship `AsusWmiAcpi.sys` at **exactly 50,952 bytes**; the string sets differ only in build stamps:

```
only in 3.1.72.0: 20260914192915Z, 20260915033804.668Z …      (10 strings, all build/verson stamps + noise)
only in 3.1.70.0: 20260819190554Z, 20260820034438.013Z …      (21 strings, same kind)
```

No power/wake/HID/ACPI-method strings added or removed (345 vs 351 total). A recompile, not a functional change ⇒ keep as second variable, do not spend a reboot on it first. (`bsitf.sys` did change size 55,120 → 55,632; `AsusSAIO.sys` byte-different, same size.)

**G-Helper — the only software still writing the power path every cycle.** `%APPDATA%\GHelper\log.txt`:

```
14:14:46  Monitor Power Off
14:14:46  Sleep 19B6|63: 5A-BA-C5-C4-00      <- EC sleep opcode on every display-off
14:15:30  Monitor Power On
14:15:30  SlashWakeUp:5D-41-53-55-53-20-54-65-63-68-2E-49-6E-63-2E-  (re-init on wake)
14:54:10  Changed Lid Action to 1 ; Disengaging Clamshell Mode
14:54:47  Lid Closed → Monitor Power Off → Sleep 19B6|63
14:55:11  Changed Lid Action to 0 ; Engaging Clamshell Mode
```

`config.json` carries `toggle_clamshell_mode: 1`. Version history from `App launched: ROG Zephyrus G14 GA403WR_GA403WR :0.288.0.0` — same build all week, so the tool itself did **not** change today; but it writes the EC and rewrites the lid-close action (the documented input-suppression precondition) on every screen-off, and it is the only remaining actor in that subsystem. Per-day counts of the EC sleep write: 2 (Oct 24), 6 (Oct 25), 4 (Oct 26) — present during the good sessions too, so it is a co-factor question, not a proven cause.

## Open state / test ladder (cheapest first)

1. **Quit G-Helper fully** (tray → Quit) → one display timeout → click mouse. No reboot, no config change. Then if implicated: update G-Helper (0.288 → current) or change the setting that drives the per-screen-off EC write.
2. **EC/firmware drain** — full shutdown, unplug AC + all USB-C/HDMI, hold power 40 s, boot. Clears EC state that survives OS rollbacks.
3. **ASUS SCI driver rollback** 3.1.72.0 → 3.1.70.0 (Device Manager → Roll Back Driver) → reboot.
4. If all three fail: the remaining hypothesis is firmware/EC-level gating of HID wake on this platform — Feedback Hub with the sleepstudy table (before/after + the 71-minute lid-open session) is the deliverable, since nothing is publicly documented (Round 4).

**Meta-lesson for the library:** the case burned five rounds because each round explained the visible evidence instead of first enumerating every component that changed in the window. The ledger (Step 0 of SKILL.md) would have surfaced OS + OEM driver + EC tool in round one.

---

# Round 8 — quitting the EC tool changed the *shape* of the failure, then it came back

G-Helper fully exited at 15:03:12 (`Disengaging Clamshell Mode`, `Changed Lid Action to 1` in its log; process count 0 afterwards). Immediately after, the user reported: *"my screen just turned off and I was able to turn my screen on by mouse."*

That was real, and it was visible in the records as a **change of shape**, not just of outcome:

```
13:52:59 → 14:53:48   type=1 (Modern Standby)  exit = Power Button
14:53:53 → 14:54:11   type=1                    exit = Power Button   (inSupp=1 pwrSupp=1)
14:54:47 → 14:54:57   type=1                    exit = Power Button
        ← 15:03:12 G-Helper quit
14:56:49 → 15:08:45   type=0 only — NO type=1 session created at all
```

With the tool gone, the display timeout no longer produced a Modern Standby session, so a mouse click simply re-powered the panel. Two conclusions worth carrying:

- **A tool writing the EC at every screen-off can change whether standby is even entered.** `Monitor Power Off` → `Sleep 19B6|63: 5A-BA-C5-C4-00` is the only software touching that path each cycle.
- **"Fixed" must be checked as a state change, not a feeling.** One clean cycle is not evidence.

Within the hour the user reported *"this is still not fixed"* — so G-Helper was a contributory variable at most, and the case moved on. Record the refutation, keep the tool as a co-factor, do not call it the cause.

# Round 9 — the observation that re-framed everything: it breaks when the monitor drops signal

User: *"I noticed when my external monitor stops receiving signal only after that this wake up display issue starts. Before that mouse click wakes it up!"*

That is the highest-value datum in the entire case, and it arrived at round nine because nobody had asked **when inside the screen-off period** the input wake stops working. It reclassifies the symptom:

| Phase | External monitor | HID wake |
|---|---|---|
| 0–~30 s after display timeout | still synced, "no signal" on screen | **works** |
| after the monitor enters its own standby | link/HPD gone, topology collapses | **dead**; only the power button (full mode-set) recovers |

Read-only topology check at that point:

```
Get-PnpDevice -Class Monitor → BenQ GW2780 (OK)  LastArrivalDate=27/10 15:15:16  LastRemovalDate=<none>
                                DisplayHDR (internal, OK)  LastArrivalDate=27/10 15:15:15  LastRemovalDate=<none>
nvidia-smi --query-gpu=display_active,display_mode,pstate,power.draw
  RTX 5070 Ti, Enabled, [deprecated], P8, 5.49 W
```

Both outputs are connected (HDMI → dGPU 1920×1080@60; internal OLED → AMD 890M 2880×1800@120), nothing was removed, dGPU sitting at P8 — so it is a power/handshake failure on an otherwise healthy topology, not a disconnect.

The isolation test that had been available since round one and never run: **unplug the external monitor, let only the internal panel time out, click the mouse.** Wakes → external/DPMS leg; dead → internal/iGPU leg (this machine's AMD driver `32.0.13062.3005` is dated 26 Jun 2025, 16 months older than the OS build — a real suspect against a rebuilt stack).

# Round 10 — the OEM driver rollback also came back NEGATIVE

Driver revert executed by the user, verified read-only:

```
ASUS System Control Interface v3 :: DriverVersion=3.1.70.0  DriverDate=08/19/2026  DriverInfPath=oem68.inf
AsusSAIO service: Running (Manual)
Boot: 27-10 15:14:52
Published ASUS INFs on disk: oem5.inf 3.1.68.0 | oem68.inf 3.1.70.0 | oem76.inf 3.1.72.0
```

Next standby session after the reboot:

```
15:23:09 ENTER 506 reason=12 lid=true extMon=true
15:24:00 EXIT  507 reason=1 sleep=false screenOff=51.6s inSupp=0 pwrSupp=0 monOn=658ms
          sleepstudy ExitReason = "Power Button"
```

**Third negative.** Ledger at hand-off:

| Variable that landed at 04:45–04:46 | Test | Result |
|---|---|---|
| Windows 26H2 (feature pack + KB5121794) | uninstalled → 26200.9711 | still broken |
| G-Helper (EC writes + clamshell mode) | quit entirely | shape changed, symptom returned |
| ASUS SCI 3.1.72.0 | rolled back to 3.1.70.0 + reboot | still broken |

Nothing revertable in software restores it → the remaining class is **state a reboot does not clear**: latched EC/firmware. A Windows restart keeps the EC powered; the breakage began at the 04:46 reboot that installed the update, so an EC state acquired there would survive every revert performed since. Recommended next, in order:

1. **EC drain** — shut down (not restart), unplug charger + all display/USB-C cables, hold power 40 s, boot, retest. (Was recommended at the end of the session; not yet performed.)
2. **External-monitor isolation** (Round 9) if the drain does not clear it.
3. **Firmware** — BIOS/EC check: installed `GA403WR.309` (17 Sep 2025) vs vendor `310` (22 Jul 2026).

Also surfaced in this round and worth clearing: `Kernel-PnP 219 \Driver\WUDFRd failed to load … HID\VID_0B05&PID_19B6&Col03 Status 0xC0000365` fires 6×/day, once per boot/wake — the ASUS vendor HID collection failing to initialise on every wake, a documented GA403WR defect with a one-checkbox fix (disable power management on that USB Input Device).

---

# Round 11 — three more settings changed, two made it worse; what actually moved the needle

Order of events (each revert verified before moving on):

| Change | Test result | Verdict |
|---|---|---|
| `MSPower_DeviceEnable=False` on 4 input devices (uncheck "allow the computer to turn off this device") — the documented G14 fix | next session still `Power Button` | reverted, no effect |
| `EnableInputSuppression 1→0` | Win32k 700 events stopped (0 after boot) **but** next session still exited `Power Button`; user then reported instant wake got *worse* | reverted to 1 |
| `powercfg -deviceenablewake` on touchpad + internal keyboard | user reported mouse wake stopped working; reverted | reverted, no effect |

**The one genuinely new fact out of the suppression experiment:** the Win32k signal.

```
Win32k 700 = "Power Manager has requested suppression of all input (INPUT_SUPPRESS_REQUEST=1)"
Win32k 701 = … INPUT_SUPPRESS_REQUEST=0

first Win32k 700 of the day: 27-10 04:46:51.891   ← same ms as the first post-update 506
per-day counts: 4–20/day on Sep 12, Sep 20, Oct 11, Oct 17, Oct 18 …
                90 on Oct 27, one pair per 3-minute display timeout
```

So suppression *was* being asserted at every display-off (over-broad — lid open, external monitor connected), which the `InputSuppressionActionCount=0` in the 507 records had hidden in Round 3. **Never use that counter as the suppression signal; use Win32k 700/701.** But disabling it does not restore wake, so it is a symptom of the same gate, not the gate.

## The historical exit-reason table (the strongest artefact of the whole case)

`powercfg` 507 message parsing per day (split message on newlines, take the `Reason:` line):

```
10-14  5 Mouse  3 Touch          10-20  5 Mouse
10-15 10 Mouse                    10-21  3 Mouse
10-16 11 Mouse                    10-22  2 Mouse 1 Touchpad
10-17  3 Mouse 2 Lid 2 Button     10-23  4 Mouse 1 Keyboard
10-18  7 Mouse 1 Keyboard 2 Lid   10-24–26  6 Mouse
10-19 10 Mouse  4 Touchpad        10-27  30 Power Button, 1 Mouse, 1 Touchpad
```

This settles the recurring user belief *"it never used to enter standby just because the display went off"*: **entry was always normal** (9–15 sessions/day on Oct 14–19, all exiting on input, invisibly). What changed is only the **exit**. Present this table rather than arguing.

## `powercfg /systempowerreport` — the phase blocker

`powercfg /systemsleepdiagnostics` is **deprecated** ("has been deprecated and replaced with the system power report"); use `powercfg /systempowerreport /output C:\…\spr.html` (4–5 MB, needs elevation).

```json
"Name":"No CS Phase"  "ActiveTimePercent":99  "ActivityLevel":3
  ├─ System Idle          99%
  ├─ Power Requests        0%  (MoUsoCoreWorker)
  └─ PDC Transition Worker 0%
```

"**No CS Phase** at 99%" = the Connected Standby phase never starts. Matches `DripsResidencyInUs=0` from sleepstudy. Note the report's blocker tree name is not a device — do not present it as "component X is blocking"; it is the platform failing to complete the transition.

## A falsified inference, kept as a pitfall

Reasoning "the EC blinks the keyboard backlight on successful standby entry, so no blink ⇒ EC never completed entry" sounded strong and was **wrong** — the user checked and the blink is normal. Do not infer EC transition state from the backlight blink. Ask, or leave it out.

## ETW sizing (cost real time)

`wpr -start Power -start DesktopComposition -start GPU -filemode` for ~4 minutes produced a **4 GB ETL**; `tracerpt → EVTX` was still running after 20 minutes with the output already past 5 GB and was killed (plus a stuck `tracerpt` process holding the file handle — `Get-Process tracerpt | Stop-Process -Force` before deleting). If a trace is truly needed: 2 providers, ≤90 s, via `logman` (Kernel-Power `{331c3b3a-2005-44c2-ac5e-77220c37d6b4}` + Win32k `{8c416c79-d49b-4f01-a467-e56d3aa8234c}`).

Cheaper than tracing, run while the fault is live: `SetThreadExecutionState(ES_DISPLAY_REQUIRED)` (power-manager display-on), broadcast `WM_SYSCOMMAND / SC_MONITORPOWER -1` (OS monitor-on), and a synthetic `mouse_event` move (input path). Whichever lights the panel names the broken layer.

## Vendor convergence — the layer nobody had touched

| Source | Content |
|---|---|
| ROG forum 1103867 (GA403WW, RTX 5070) | "display goes black at idle, **keyboard lighting remains active**, only hard power-off recovers"; **ASUS staff**: use the ASUS-provided graphics driver — uninstall the adapter in Device Manager, reboot, install our package |
| r/ZephyrusG14 "Black screen after sleep" | accepted fix: DDU the AMD driver, install AMD graphics driver from the G14 support page, plus latest chipset + NVIDIA |
| ROG forum 1143854 | GA403WR `0x113 VIDEO_DXGKRNL_FATAL_ERROR` |
| NVIDIA forums 560986 (Sep 2026) | 5070 Ti wake failures, `0x9F DRIVER_POWER_STATE_FAILURE` |
| NVIDIA "widespread crash during MUX switch" thread | asks ASUS for a **BIOS that implements S3 fallback** on GA403/GU605 2025 |

All of it points at the **display driver that owns the internal panel** — on this machine the AMD 890M, driver `32.0.13062.3005` dated **26 Jun 2025** (16 months older than the OS build). That is the correct next experiment after the EC drain, and it is cheap/ASUS-supported rather than exotic.

Reddit is unreadable from this host (Cloudflare on reddit.com/old.reddit, Anubis bot-check on every Redlib mirror, captcha on Google/Bing/Mojeek). Working substitute for ROG-forum threads:
`https://archive.org/wayback/available?url=<thread>` → `https://web.archive.org/web/<timestamp>id_/<thread>` returns the full thread text.

## Discipline rules this case earned

1. **Do not change a setting until the failing layer is identified.** Three settings were flipped in Round 11 and two made the symptom worse; each cost a user reboot and a chunk of trust.
2. **One change, one post-change metric.** `sleepstudy` exit reason, read after the change, on unchanged machine state. Nothing else counts.
3. **Keep and print the changed-vs-stock ledger** on every status request — the user asked twice, and rightly.
4. **Label inference vs observation** in every report; when the user falsifies an inference, drop it in one line and move on.
5. **Revert on the first "this broke something"** — no defence of the hypothesis, no retry with tweaked parameters.

## Tooling notes earned in Round 11 (WSL → Windows)

- Run elevated PowerShell without quoting hell: build the script, base64 it as UTF-16LE, then
  `powershell.exe -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-EncodedCommand','<b64>'"`.
  The elevated child's stdout is not captured — have it write results to a file on `C:` and read that back via `/mnt/c`.
- Python templating: if the generated script contains `%` (e.g. modulo in a poll loop), `"…%s…" % cs`
  raises `TypeError: not enough arguments for format string`. Use `.replace('__PLACEHOLDER__', text)`.
- Polling/probe scripts: use `[Environment]::TickCount` (**not** `GetTickCount`, which does not exist and
  kills the script silently), and wrap `Add-Type` in try/catch that logs the failure — a silent compile
  error otherwise looks exactly like "the probe ran and found nothing".
- Deleting multi-GB `Temp` artefacts: check for a lingering `tracerpt`/`wpr` process holding the handle
  (`Get-Process tracerpt | Stop-Process -Force`) before `rm`, or the delete silently fails.




