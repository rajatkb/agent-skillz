# Standby: display-path vs wake-path adjudication

Companion to the chapter-10 wake-forensics material. Use when a Windows machine
"won't wake from Modern Standby" — many such cases are **not** wake failures at all.

## The reframe that solves these

Established the hard way on a GA403WR (Oct 2026, multi-day investigation): every
wake-layer theory (wake arming, `_PRW`, GPE routing, EC DLL, signed EC protocol,
BIOS/EC firmware) failed, because **the machine never slept**. Sleepstudy said
`SleepEntered=false`, `DripsResidencyInUs=0` on every dark window — including
windows that worked before the regression. The system was fully awake with the
panel off. Nothing "woke"; the display simply had to be turned back on.

**Rule: before investigating wake routing, prove the system actually sleeps.**

## Decision procedure (in this order, stop at the first answer)

1. **Did it ever sleep?** Kernel-Power 506/507 payloads: `SleepEntered`,
   `SleepResidencyInUs`, `DripsResidencyInUs`, `DripsTransitions`, `PowerStateAc`.
   `SleepEntered=false` + DRIPS=0 ⇒ awake-with-panel-off. Compare against
   pre-regression sessions — it may be normal (AC with sleep=Never).
2. **Did input reach user mode?** Raw HID handle reader (recipe below). Reports
   arriving while the panel is dark, matching an awake control, ⇒ device,
   transport and HID delivery are all fine.
3. **Did the platform raise an interrupt?** `Kernel-Acpi` ETW (see command notes).
   Input delivered + no GPE raised ⇒ not a wake-routing fault. Do not then
   theorise about `_PRW`/EC wake masks; that layer isn't being exercised.
4. **Can a display-on request succeed?** `SetThreadExecutionState(ES_CONTINUOUS |
   ES_DISPLAY_REQUIRED)` from a small helper; confirm with `powercfg /requests`
   showing `DISPLAY: [PROCESS] ...`. Registered but panel still dark ⇒ the failure
   is in display power-on (GPU/panel/backlight path), not in input or wake.
5. Only now consider firmware/vendor packages.

## Probe safety — non-negotiable (violated once, user alarmed)

- **Never** `SendMessageTimeout(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER)`
  on a locked/blanked session. It blocks ~60 s (the SMTO timeout is not honoured
  in that state), returns `err=5`, and looks exactly like the machine
  malfunctioning. The user pressed the power button three times believing the
  probe broke the machine.
- Announce screen-affecting probes **verbatim before** running them: "your screen
  will go black, then I'll ask Windows to turn it back on". Never surprise the
  user with a blanked panel.
- Prefer non-blocking `SetThreadExecutionState` over any broadcast message.

## Tooling safety

- Elevated work: launch with `Start-Process powershell -Verb RunAs` **without**
  `-Wait`, write results to a status file, poll the file. `-Wait` chains hung
  ~180 s three times and got interrupted.
- Pin vendor state before any test: Windows Update pushes ASUS packages unbidden
  (a Store app `ASUSPCAssistant` ran an SCI 3.1.73.0 installer mid-session; PD
  firmware went 1→35 the same day). Record versions at test time or the result
  is uninterpretable.

## Reporting discipline (user preference, stated repeatedly)

- Label every claim **measured** vs **hypothesis**. Correlation is not cause: the
  EC DLL changed 83 s before onset and it was still only a hypothesis — it was
  never even loaded, and EC-driven functions (backlight, fan) kept working.
- When new evidence refutes your own theory, retract it **plainly and first** in
  the next message ("withdrawn — wrong layer"), don't bury it in a new theory.
- One variable at a time, plain status, no cascade of "maybe"s. Keep a scoreboard
  table: verified / ruled out / hypothesis.

## Machine facts (GA403WR, BIOS 312, Win11 26H2 26300.9818) — evidence pack

- Onset 2026-10-27 04:46:51.891. Before: 24 sleepstudy exits `Input Mouse`, 0
  `Power Button`. After: 100+ consecutive `Power Button`.
- HID delivery while dark: 54 and 37 reports in two separate dark windows, both
  matching an awake control. ASUS keyboards emit key events as 33-byte vendor
  frames on `Col06` (report id `0x5D`) + a 2-byte `Col02` report — **not** 8-byte
  boot-style keyboard reports. Absence of 8-byte reports is normal here.
- ACPI trace during dark windows: only GPEs were `payload 0x2` (GPP4 SD reader,
  masked bit). **No input-related GPE.** Methods still evaluated ~40–150/s:
  `\_SB.NPCF._DSM` (~9/s, trips `id=23` high-frequency), `\_SB.DBTP._ON`,
  `\_TZ.THRM`. Button IRP shows as `id=24/25`.
- `_PRW` exists only for GPP4 (SD), GPP6 (USB4), GPP7 (WWAN), GPP9 (dGPU). None
  for `XHC0–XHC3` or `I2CA/TPD1`; `TPD1._DSW` is an empty stub; `_S0W` returns D3
  only when EC bits `IC0D && IC0E` are set, and the DSDT never writes them.
- BIOS 312 capsule contains **no EC firmware**: FFS/FV walk + 32 KB+ high-entropy
  scan found 0 blobs; only a 48-byte `$JIG$ … IT8987` identity block. Flashing
  BIOS therefore cannot change EC firmware — an important falsifier.
- `Win32k 700` (input suppression action) fires at every display-off and existed
  since 12 Sep — predates onset. `EnableInputSuppression=0` removed suppression
  and input was accepted, but the panel still did not relight ⇒ suppression is
  necessary context, not the cause.
- Fastest way to date an ASUS EC-stack change: `C:\ProgramData\ASUS\EC_Logs\EC_Update.txt`
  (`EC_GetDLLVersion` lines with timestamps).

## Raw HID report reader (works while locked / panel dark)

- Enumerate `HKLM\SYSTEM\CurrentControlSet\Control\DeviceClasses\{4d1e55b2-f16f-11cf-88cb-001111000030}`
  subkeys; each key name is the device symbolic link using `#` separators, e.g.
  `##?#HID#VID_0B05&PID_19B6&Col06#7&158463d9&0&0005#{guid}`.
- Path = `"\\?\" + name.Substring(4)` — **keep the `#` separators**. Replacing
  `#` with `\` produces `ERROR_PATH_NOT_FOUND` (err=3), which looks like a path
  bug but is really a wrong-form path. Build the `\\?\` prefix from char codes
  `(char)92` to dodge C# verbatim-string escaping mistakes.
- `CreateFile(path, GENERIC_READ, FILE_SHARE_READ|WRITE, OPEN_EXISTING)` then a
  blocking `ReadFile` per device, one thread each; log timestamp + bytes.
- Collections owned exclusively by a service (touchpad under `AsusPTPService`)
  fail with err=5 / err=32; keyboard vendor collections open fine.
- Reports arrive regardless of session lock or window focus — this is why it
  beats low-level hooks and Raw Input, which only see the current desktop.

## Command notes

- `powercfg /systemsleepdiagnostics` is **deprecated** → use
  `powercfg /systempowerreport -output x.html`. The report is huge HTML with
  session data embedded as JSON under `"ScenarioInstances"`; regex the
  `EntryReason`/`ExitReason` pairs out of it instead of a full JSON parse.
- `tracerpt` CSV: Clock-Time is column 16, FILETIME (100 ns ticks). Duration
  fields divide by 1e7 for seconds.
- `logman create trace … -max NN` **silently caps** the ETL. A 60 MB cap at ~3k
  events/s covered only ~2 minutes and stopped before the experiment window —
  the trace looked "empty" for the window. Size the cap deliberately.
- `Kernel-Power` level 4 is a firehose (~86k events in 20 s) and carries no GPE
  data — exclude it when hunting GPEs. Use `Kernel-Acpi`
  `{C514638F-7723-485B-BCFC-96565D735D4A}` level 5 alone (~2.5k events/min).
  `ACPI Driver Trace {DAB01D4D-…}` emitted nothing at all here.

## Measured verdict: an explicit display-on request does NOT relight the panel

Probe: `scripts/display-state-watch.cs`. It registers `GUID_CONSOLE_DISPLAY_STATE`
(`6fe69556-704a-47a0-8f24-c28d936fda47`) on a hidden top-level window, logs every
ON/DIM/OFF transition, and on `OFF` waits 3 s then holds
`SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED)` for 25 s. It never turns
anything off, so it cannot strand the machine dark.

Result on GA403WR:

```
22:02:28  DISPLAY STATE -> ON
22:05:13  DISPLAY STATE -> DIM(2)
22:05:28  DISPLAY STATE -> OFF            (+ Kernel-Power 506, same second)
22:05:31  [#1] requested ES_DISPLAY_REQUIRED     powercfg /requests: DISPLAY: [PROCESS] …\DispWatch.exe
22:05:56  [#1] released                          ← 25 s held, no state change
22:05:59  DISPLAY STATE -> ON             (507 at the same instant: Reason = Power Button)
```

The OS **accepted** the request (it appears under `DISPLAY:` in `powercfg /requests`) and the
panel still did not come back — only the button did. Combined with input being delivered and
no GPE raised, the fault sits in display power-on, not in input or wake routing.

**Confound to clear before believing it:** the session was locked (`LogonUI` starts in the
same second as the blank). While locked, the secure desktop owns display power and a
background process's display request may legitimately be ignored. Repeat with
lock-on-display-off disabled before calling the panel/GPU path broken.

## Symptom triage that outranks days of wake-arming analysis

Ask what the *hardware* does on a keypress while the panel is dark:

| Symptom | Meaning |
|---|---|
| Caps Lock LED doesn't toggle | consistent with input discarded **above** the OS (Win32k suppression / locked session — the LED is host-driven) |
| Keyboard backlight doesn't light | the **EC / keyboard controller never saw the key**. Backlight is EC-driven and lights on keypress regardless of session lock, or even of Windows. **A lock screen cannot cause this.** |
| Neither display, LED nor backlight respond | platform/EC is stuck — not a lock-screen policy problem |

That single user-visible observation is worth more than `wake_armed`/`_PRW` forensics, because
it separates "OS discarded my input" from "the keyboard controller never delivered it".

## Known precedent with the identical symptom trio → Modern Standby resume stack

LG Gram / Windows 11 (windowssolved.com, "LG Gram Fails to Wake From Sleep"): Caps Lock and
Num Lock unresponsive, keyboard backlight off, only the power button works. Diagnosed as a
**broken Modern Standby resume stack** caused by a vendor utility conflicting with S0 Low
Power Idle. Their fix sequence is the template worth copying:

1. Update/repair the vendor utility.
2. BIOS → **"Low Power S0 Idle Capability" → Disabled** → save + reboot.
3. Back to **Enabled** → save + reboot. (Forces the platform to re-initialise the S0ix stack.)
4. Restore the default power plan: `powercfg -restoredefaultschemes`.
5. Fast Startup enabled.

ASUS exposes the same lever: ASUS FAQ 1035447 documents a BIOS **Sleep Mode** setting
(Modern Standby / Legacy S3). Toggle *through* it and back — do **not** leave the machine on
S3 if the user says S3 is unsupported/risky.

Before running this: **undo your own experimental changes** (services you disabled, power-plan
edits, driver downgrades). Diagnosing on a machine you have bent produces uninterpretable
results.

## "It's the EC firmware" is not an explanation

Firmware is a constant — and on some models the BIOS ships none at all. If behaviour changed
while firmware stayed byte-identical, what changed is the **state programmed into it**: the
wake-enable bits are re-established every boot by the BIOS EC init, by the vendor WMI driver
(`AsusWmiAcpi` `DEVS`/`DSTS`), or by the OS arming path.

So "it worked before with the same firmware" means either (a) something stopped writing that
state, or (b) the EC layer was never the operative one — which was true here, because the
system never slept, so wake routing was never exercised. Never promote "it's EC firmware" to a
cause without showing which writer changed.

## After any probe incident: attribute the events before concluding

If a probe coincides with unexpected power transitions, get the user's account and attribute
**every** 506/507 to user vs probe before theorising. Here three consecutive exits read
`Power Button`; the user confirmed all three presses, so the blocking broadcast had changed
nothing. Without that attribution the probe looked like it had broken the machine.

