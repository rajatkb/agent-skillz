# Modern Standby: wake-capability audit, PnP-219 root cause, vendor-package churn

Session-derived detail for chapter 10 (wake-from-standby forensics). Use together with
`scripts/StandbyWakeAudit.ps1`, which runs the whole audit below in one pass.

---

## 1. Audit what is *actually* allowed to wake the machine

Three different questions, three different sources — do not conflate them:

| Question | Command / source |
|---|---|
| What is armed **right now**? | `powercfg -devicequery wake_armed` |
| What *could* be armed? | `powercfg -devicequery wake_programmable` |
| What did the platform actually declare? | `CM_POWER_DATA` per device (`DEVPKEY_Device_PowerData`) |
| What really woke it, empirically? | Kernel-Power **507** `Reason:` field, or `powercfg /sleepstudy` exit column |

`wake_armed` alone is not evidence a device can wake the machine. Arming is step (b) of three:
(a) device declares wake capability → (b) armed → (c) **parent controller/EC routes the wake**.

### Reading CM_POWER_DATA (byte layout, 56 bytes)

```
0   DWORD PD_Size
4   DWORD PD_MostRecentPowerState
8   DWORD PD_Capabilities
12  DWORD D1Latency   16 D2Latency   20 D3Latency
24  DWORD PowerStateMapping[7]
52  DWORD PD_DeepestSystemWake   (0 Unspecified, 1 Working/S0, 2 S1, 3 S2, 4 S3, 5 S4, 6 S5)
```

`PD_Capabilities` bits: `0x01` D0, `0x02` D1, `0x04` D2, `0x08` D3,
`0x10` wake-from-D0, `0x20` wake-from-D1, `0x40` wake-from-D2, `0x80` wake-from-D3.

Interpretation cheat-sheet:

- `0x7F` = D0–D3 + wake from D0/D1/D2, **deepest system wake = Working (S0)**
  → device-level wake only, **cannot** raise a platform wake.
- `0x89` = D0 + D3 + wake-from-D3, **deepest system wake = S4**
  → genuinely declares platform wake capability.

### Real GA403WR table (2026-10, useful as a shape reference)

| Device | save-power | wake-capable | caps | deepest |
|---|---|---|---|---|
| `USB\VID_0B05&PID_19B6` ASUS keyboard | **True** | none | `0x007F` | S0 |
| ASUS keyboard HID cols (COL01–COL0A) | – | none | `0x007F` | S0 |
| `ACPI\ASCE1206` touchpad I²C | **True** | – | `0x0089` | S4 |
| `HID\ASCE1206&Col01` (mouse) | – | **True** ← only armed source | `0x0089` | S4 |
| `HID\ASCE1206&Col02/03` | – | False | | |
| `USB\VID_258A&PID_002A` MI_00/MI_01 wired | **True** | none | `0x007F` | S0 |

Consequence worth stating to the user: **a keyboard with `0x7F`/S0 simply cannot wake this
machine — its silence is correct, not broken.** Only the touchpad is a real platform wake
source, so a touchpad that is armed but does nothing is the actual defect.

### Where the two checkboxes really live

The Device Manager checkboxes are **not** reliably readable as registry values under
`HKLM\SYSTEM\CurrentControlSet\Enum\...\Device Parameters` — on this machine that scan
returned nothing. Query the WMI classes that back them instead:

```powershell
Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceEnable      # "turn off to save power"
Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceWakeEnable  # "allow to wake"
```

`InstanceName` is the device instance path with a `_0` suffix.

---

## 2. Kernel-PnP 219 / WUDFRd 0xC0000365 — the documented G14 root cause

Community repo `ntd252/windows-sleep-fix-g14` names **GA401QEC and GA403WR** explicitly:
Modern Standby wake failures traced to **`\Driver\WUDFRd failed to load` on the ASUS HID
keyboard collection (`...&PID_19B6&Col03`), status `0xC0000365`**, clashing with keyboard
power management at ACPI wake.

- Symptom cluster reported by users (matches this machine): panel won't come back on input,
  **Caps Lock LED dead**, **keyboard backlight stays off**, only the power button works,
  intermittent ("works for months, then not at all, then works again").
- Documented fix: Device Manager → the ASUS keyboard's *USB Input Device* → Power Management
  → **uncheck "Allow the computer to turn off this device to save power"**
  (i.e. `MSPower_DeviceEnable=False` on `USB\VID_0B05&PID_19B6`).
- Check the evidence with: `Get-WinEvent -FilterHashtable @{LogName='System';
  ProviderName='Microsoft-Windows-Kernel-PnP'; Id=219}` — 20 occurrences in 3 days on the
  affected machine, always the same HID collection plus
  `ROOT\WINDOWSHELLOFACESOFTWAREDRIVER`.

**Validity rule learned the hard way:** applying that fix while the machine never actually
sleeps (`STANDBYIDLE = Never`) tests nothing — the crash path is never exercised. Confirm
the machine genuinely enters standby before judging the fix, and undo the change if the
test was run under the wrong conditions.

---

## 3. Vendor-package churn invalidates A/B tests

Windows Update installs ASUS packages **unbidden and repeatedly**, which silently overwrites
driver/package rollbacks:

```
WU installs Store app "ASUS PC Assistant" → its setup runs
ASUSSystemControlInterfacev3_..._V3.1.73.0_...exe from C:\Windows\Temp\is-*.tmp
→ DriverStore import → setupapi binds new INF to ACPI\ASUS2018
```

Observed: three SCI versions in three days (3.1.70 → 3.1.72 → 3.1.73), one arriving mid-session.

Evidence trail, in order of usefulness:

| Source | What it shows |
|---|---|
| `Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-WindowsUpdateClient'}` | Id 43/19 name the **Store app** that ran the installer |
| `C:\Windows\INF\setupapi.dev.log` | `Published ... to 'oemNNN.inf'`, DriverVer, and the `is-*.tmp` source path |
| `C:\ProgramData\ASUS\EC_Logs\EC_Update.txt` | **EC DLL version history with timestamps** (e.g. 2.0.0.1 → 2.0.0.4) — correlate against onset to the second |
| `...\AsusSoftwareManager\AsusLiveUpdate\Filter_Updateitems.log` | which updates were offered/filtered (BIOS, drivers, keyboard FW) |
| `pnputil /enum-drivers` + DriverStore folder DriverVer | every package version still on disk, incl. the previous one |

Rules: pin state before any test (`ExcludeWUDriversInQualityUpdate=1`,
`SearchOrderConfig=0`, stop `ASUSSoftwareManager`, remove `*ASUSPCAssistant*`), and record
package+EC-DLL versions **at the moment of the test**.

---

## 4. BIOS: don't promise a sleep-mode toggle that isn't there

A widely-cited fix (LG Gram) is BIOS "Low Power S0 Idle Capability" off → reboot → on.
**Not available on GA403.** Verified by scanning the decompressed BIOS image:

```
ASCII "ModernStandby"  → only AMD CPM token names (PcdModernStandbyEnable) + "CrbModernStandbySmm"
ASCII "S0i3"           → AMD Agesa internals (PcdLpcRstS0i3, PcdWLANS0i3SaveRestore) + SSDT refs
UTF16 "Modern Standby" → one hit, inside AMD CBS *security level* description text
UTF16 "Sleep State"    → generic AMI "ACPI Settings" page (S1 / Suspend Disabled), not exposed by ASUS
UTF16 "Low Power S0 Idle" / "Sleep Mode" / "S0 Idle" → zero hits
```

Method: search the image twice — ASCII **and** UTF-16LE — because UEFI setup labels are UCS-2.
A hit only counts as a menu option if it sits in an HII string package page, not in a token
name or descriptor text. On AMD platforms S0ix enablement is a build-time PCD, not a menu item.

Also: **a BIOS package may contain no EC firmware at all.** Prove it rather than assume —
search for EC markers, read the tail region, and scan for any large high-entropy string-less
block (an encrypted/compressed EC blob). For GA403WR.312: no EC markers, tail is 0xFF except a
48-byte `$JIG$ … IT8987` identity block, zero such blobs → flashing the BIOS cannot change EC
firmware, which explains "BIOS update didn't fix it" without invoking a new theory.

---

## 4b. Probe safety when the session is blanked/locked

- `SendMessageTimeout(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, …)` **blocks ~60 s**
  while the session is locked and the panel is blanked — the window manager isn't pumping.
  It returns late with `err=5` (access denied), and the stall looks like a hang to the user.
  Never use it to blank or restore a display under diagnosis.
- Use `SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED)` instead: non-blocking,
  returns immediately, and `powercfg /requests` then shows `DISPLAY: [PROCESS] …` — proof the
  OS **accepted** the request. If the panel still stays dark with the request accepted, then
  "input never arrives" is eliminated in a single measurement.
- Read the display state from `RegisterPowerSettingNotification` with
  `GUID_CONSOLE_DISPLAY_STATE {6fe69556-704a-47a0-8f24-c28d936fda47}`. It needs a **real,
  non-message-only window** (create it with style 0 and parent `IntPtr.Zero`; `HWND_MESSAGE`
  does not receive it). You then get explicit `ON` / `DIM(2)` / `OFF` transitions to align
  against Kernel-Power 506/507.
- Raw HID reads: device-interface paths use **`#` separators**, e.g.
  `\\?\HID#VID_0B05&PID_19B6&Col04#7&158463d9&0&0003#{4d1e55b2-f16f-11cf-88cb-001111000030}`.
  Converting `#` → `\` gives `ERROR_PATH_NOT_FOUND (3)`. `ERROR_ACCESS_DENIED (5)` /
  `ERROR_SHARING_VIOLATION (32)` means another owner holds it exclusively (e.g.
  `AsusPTPService` on the touchpad collections) — read the siblings that do open, and cover
  the shared device through its bus ETW provider instead.

---

## 5. Reporting discipline for long hardware hunts

The user pushed back mid-investigation with *"I don't get it. which one to trust and what"*
after the diagnosis moved several times. What worked afterwards, and should be the default:

- Keep an explicit three-way status: **verified / hypothesis / withdrawn**, stated per claim.
- When evidence kills your own theory, say so in the first sentence, not the fourth
  ("the EC-DLL theory is largely falsified — here's why").
- Never open a new theory without first closing the previous one with the measurement that
  killed it; otherwise the user cannot tell which model is current.
- Separate *where a mechanism lives* from *what changed*. "Wake is implemented in EC firmware"
  says nothing about a regression when the firmware is byte-identical across the failure —
  a constant cannot be the variable.
- Distinguish "the machine never sleeps" (`SleepEntered=false`, `DRIPS=0`) from "wake failed":
  if it never slept, wake routing was never exercised, and the fault is display power-on.
- Prefer one measurement that splits two candidates over two more theories. A display-required
  request (`SetThreadExecutionState(ES_DISPLAY_REQUIRED)`) that the OS accepts while the panel
  stays dark eliminates "input never arrives" in a single step.
