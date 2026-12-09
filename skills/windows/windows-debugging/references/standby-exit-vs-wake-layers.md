# Standby exit vs wake: layer discipline

Scope: "screen won't come back / only the power button works" on Modern Standby (S0ix) laptops.
The single most common failure of this class of investigation is arguing about the wrong layer.
Settle the layer first, then theorise.

## 1. Scope first: screen-off-awake vs real sleep

- Kernel-Power **506** = "entering Modern Standby". It fires on **every display timeout**
  (raw `Reason=12`, message text `The system is entering Modern Standby Reason: Idle Timeout.` —
  quote it as "Idle Timeout", not "Video Idle Timeout"). On an S0ix laptop this is normal,
  long-standing behaviour —
  verify with a per-day 506 count before claiming "Windows newly started entering standby".
- The **507** payload decides the vocabulary:

  | Field | Meaning |
  |---|---|
  | `SleepEntered` | false → panel off but **system fully awake** (no wake exists; failure is display-on) |
  | `DripsResidencyInUs` | >0 → platform really reached low-power idle |
  | `SleepDurationInUs` | length of actual sleep |
  | `ScreenOffDurationInUs` | length of panel-off |
  | `LidOpenState`, `ExternalMonitorConnectedState` | clamshell/bag posture |
  | `MonitorPowerOnTime` | ms the panel took to re-light (proof the display path executed) |

- `SleepEntered=false` + `DRIPS=0` → **do not investigate wake routing** (armed devices, GPE, `_PRW`,
  EC wake masks). Nothing sleeps; the defect is the display-on step. Most of the ACPI/EC work in this
  class of bug is wasted effort until this is checked.
- Script: `scripts/kernel-power-sessions.ps1` prints the per-session table.

## 2. Audit wake *capability*, not just arming

- `powercfg -devicequery wake_armed` / `wake_programmable`; `powercfg /waketimers`; `powercfg /lastwake`.
- The Device Manager checkboxes are backed by **root\WMI** classes, not the registry:
  `Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceEnable` ("turn off to save power")
  and `MSPower_DeviceWakeEnable` ("allow this device to wake"). A recursive scan of
  `HKLM\SYSTEM\CurrentControlSet\Enum\...\Device Parameters` returns nothing on modern builds.
- `CM_POWER_DATA` (`DEVPKEY_Device_PowerData`, 56 bytes): capabilities DWORD at **offset 8**,
  `DeepestSystemWake` at **offset 52**.
- `PD_MostRecentPowerState` sits at **offset 4** of the same blob (1=D0, 2=D1, 3=D2, 4=D3).
  Sample it per device during a dark window to settle "is the GPIO/input controller actually powered
  down?" — that is the free substitute for WPA's *Device Dstate* graph.

  | Caps | Bits | Deepest wake | Interpretation |
  |---|---|---|---|
  | `0x0089` | D0,D3,WkD3 | S4 | genuinely wake-capable (touchpad) |
  | `0x007F` | D0–D3,WkD0/1/2 | Working (S0) | can only "wake" inside S0 — **cannot wake from real sleep** (internal keyboard, wired KB) |
  | `0x0009` | D0,D3 | Unspecified | no wake bits (I2C controllers, GPIO controller) |

- Consequence on ASUS laptops: the internal keyboard and Bluetooth mouse are typically **not
  wake-capable at all**. Their failure to wake is by descriptor, not a symptom. Audit first.

## 3. Input delivery: measure the channel that matters

- Raw HID read (`\\?\HID#...#{4d1e55b2-f16f-11cf-88cb-001111000030}` + CreateFile/ReadFile) proves a
  device still reports while the panel is dark.
  Working starter: `templates/hid-report-reader.cs` (registry-enumerated paths, `##?#`→`\\?\` with the
  `#` separators preserved, thread per device, timestamped hex dump, OPEN FAIL err=5/32 logged for the
  collections the OS owns — expected, not a code bug).
- **PITFALL**: vendor-defined collections (ASUS Col06/Col02, `0x5D …` 33-byte frames) chatter in
  standby and are **not keystrokes**. The real collections (`HID Keyboard Device` Col04,
  touchpad `ASCE1206 Col01`) are held exclusively by the system → CreateFile `err=5` / `err=32`.
  A vendor-channel capture therefore does **not** prove input reaches the OS. Say so explicitly.
- **Synthetic `SendInput` is not a valid control** for hardware input — it yields a different Win32k
  event signature (IDs 7/1/88/63 …) than device input. Fingerprint with real keystrokes instead.
- Win32k ETW (`{8C416C79-D49B-4F01-A467-E56D3AA8234C}` level 5) is a firehose (~2.9k ev/s idle,
  300 MB in 25 s) and most event IDs are undocumented. Only use it for **spike-vs-baseline ID
  diffing** with a matched real-input control.

## 4. Probe safety (learned the hard way)

- **Never** broadcast `SC_MONITORPOWER` (`WM_SYSCOMMAND 0xF170`) into a locked/blanked session:
  `SendMessageTimeout` blocks ~58 s and then returns `err=5` access-denied. It looks like the
  machine misbehaving. Only send it with the user sitting at an unlocked desktop, and tell them the
  screen will blank first.
- `SetThreadExecutionState(ES_DISPLAY_REQUIRED)` is non-blocking and safe. Pair with
  `RegisterPowerSettingNotification(GUID_CONSOLE_DISPLAY_STATE {6fe69556-704a-47a0-8f24-c28d936fda47})`
  to log ON/DIM/OFF transitions — that tells you whether a display request actually flipped state.
- Remember a display-on request issued while the workstation is locked can legitimately be ignored;
  do not read "request ignored" as "display path broken" without the unlocked control.

## 5. Entry vs exit is the discriminating question

- Baseline the **507 exit reasons by day** (Input Mouse / Touchpad / Keyboard vs Power Button).
  Input exits present before the onset and absent after ⇒ the regression is exit-on-input.
- Check whether the *state* is new (506 count + reason per day across the whole log) before
  asserting a behaviour change. Entering Modern Standby on display timeout is usually years old.

## 6. Falsify community fixes before applying them

- `Kernel-PnP 219` / `WUDFRd 0xC0000365` is endemic on ASUS HID collections and often **predates** the
  symptom by weeks. Group 219 events by date and compare against the onset date. Constant ≠ cause.
- Check mechanism direction: a *per-device* driver-load failure cannot gate another device's wake
  unless it is plausibly on the shared resume path. State the mechanism, or don't apply the tweak.
- Uninstalling an enablement package restores binaries, **not** side-effect state (registry, policy,
  firmware NVRAM, EC). But verify the setting actually changed: e.g. `EnableInputSuppression=1` and
  `Win32k 700` events existed for months before the onset, so suppression was not the change.

## 7. Reporting discipline (this user)

- Label every claim: **measured** vs **hypothesis** vs **withdrawn**. Never present correlation as cause.
- When a hypothesis dies, say "withdrawn" in one line, state what still stands, and keep a running
  scoreboard. The user tracks the chain across turns and reacts badly to silent reversals
  ("which one to trust", "that's the third diagnosis").
- One variable per test; undo your own diagnostic edits (disabled services, edited power schemes)
  before drawing conclusions — otherwise every later test is confounded.
- Propose the experiment and wait. Do not chain probes without a checkpoint.

## 8. Prove (or disprove) the display-on request directly

The decisive measurement for "panel stays dark, machine awake" is the **power-request list**, not the
device state. Sample `powercfg /requests` on a fast loop through one dark window:

- Script: `scripts/watch-display-requests.ps1` (250 ms sampling, writes `timestamp|D=<display>|S=<system>`).
- Result shape that indicts the OS: `DISPLAY: None.` on **every** sample across the whole window while
  Win32k is demonstrably busy (Kernel/Win32k ETW at ~5k ev/s). Nothing is asking for the panel — not a
  user process, not the system.
- Counter-shape: `DISPLAY: [PROCESS] …` appears at the input times → win32k *did* request the panel and
  the request was ignored → defect below win32k.

Reading discipline: the sampler proves **no request was issued**, not **why**. It does not prove input
arrived. Pair it with an input-arrival measurement or report the narrow claim only:
"no process holds a DISPLAY request during the dark window; the panel returns instantly on the power
button". That statement is directly actionable for a vendor case and needs no theory attached.

## 9. Instrumentation details

Provider selection, the silent `-max` truncation, Kernel-Acpi event-ID decoding, FILETIME column
positions and the elevated-PowerShell pattern all live in `references/standby-wake-measurement.md`
— read it before starting any trace, it will save a wasted cycle.

Also worth knowing (measured in the Oct 2026 case, details in `standby-wake-measurement.md`):
`Input-HIDCLASS` logs only provider lifecycle events — never per-report — so its silence during a dark
window is **not** evidence that input stopped; `SPB-HIDI2C` bursts do track real touchpad taps; and
`tracerpt` expansion is brutal (60 MB ETL → ~190 MB CSV, 148 MB → 550 MB), so stream-parse the CSV.

## 10. Power-state modifiers and rebuild triage

When the user says "I ran a debloater" or asks which component to rebuild, read
`references/windows-power-state-modifiers.md`. It covers: Chris Titus WinUtil's three power tweaks
(`PlatformAoAcOverride` = the Modern Standby kill switch, the standby-network policy, `HibernateEnabled`),
the audit one-liners, why `PlatformAoAcOverride=0` is not a usable fallback when firmware reports
"S3 not supported" + Device Guard, the constant-vs-change dating rule, and the
evidence → action table (`DISPLAY: None.` across the window ⇒ repair install outranks driver work).

## 11. When WPA is genuinely needed — and how to get it

- `wpr.exe` ships with Windows (capture only). **`wpa.exe` and `xperf.exe` do not** — they come from the
  Windows ADK's *Windows Performance Toolkit*. Check `(Get-Command wpa.exe)` before promising a WPA
  analysis; on a stock machine it is absent.
- Minimal install (toolkit only, not the full 2–3 GB ADK):
  `winget install Microsoft.WindowsADK --override "/features OptionId.WindowsPerformanceToolkit /quiet /norestart"`
  or run the bootstrapper directly:
  `adksetup.exe /quiet /features OptionId.WindowsPerformanceToolkit /norestart /ceip off`
- Install failing with **`0x80091007`** = downloaded payload hash mismatch. Retry once; if it repeats,
  suspect a tunnel/VPN corrupting the transfer (Cloudflare WARP is a known offender — pause it, retry,
  resume). This is a transport problem, not a broken package.
- Built-in equivalents — exhaust these first:

  | WPA graph | Free equivalent |
  |---|---|
  | Power Requests (who holds DISPLAY) | `powercfg /requests` sampled at 250 ms (`scripts/watch-display-requests.ps1`) |
  | Device Dstate | `DEVPKEY_Device_PowerData` → `PD_MostRecentPowerState` at **offset 4** (1=D0 … 4=D3) |
  | Platform Idle State (DRIPS) | `powercfg /systempowerreport` per-session residency |
  | PDC Resiliency | Kernel-Power 312/313/317 + Kernel-Acpi method-storm IDs |

- **`powercfg /systemsleepdiagnostics` is deprecated**: it prints a redirect and writes nothing.
  Use `/systempowerreport`. That report is a ~10–12 MB HTML whose session data is embedded JSON —
  regex the `{"Type":…,"SessionId":…,"EnterReason":…,"ExitReason":…}` records instead of trying to
  parse the rendered HTML (it is a JS template full of `${Scope…}` placeholders).

- Deepest view when WPA is not enough: live kernel debugging + `!powertriage` (prints per-device power
  state, devices holding `WAIT_WAKE_IRP`, system wake caps, and the pending `PopAction`) with
  `!podev`, `!irp`, `!wdfkd.wdflogdump`, `!rcdrkd.rcdrlogdump`. It is the only way to read live kernel
  power state; no user-mode tool exposes it.


