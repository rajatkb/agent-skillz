# Modern Standby / screen-off wake forensics (powercfg playbook)

Use when: "screen does not come back on input", "only the power button wakes it",
"mouse registers but display stays dark", "input suppression", or any
sleep/wake regression where the user is sure it "started after an update".

Goal: separate **what actually happened** (measured) from **what the event log
labels** (announced). These diverge constantly — do not skip step 1.

---

## 0. Forensics hygiene (learned the hard way, user-enforced)

- **One variable at a time.** Every change must be reverted before the next test,
  and the reverted value verified by re-reading it. Two unproven setting flips in
  a row destroy the ability to attribute anything.
- **Never flip a setting to "see if it helps"** before the layer is proven.
  Correlation in logs is not causation (see §7 — the input-suppression trap).
- **State the stock value and the revert command before changing anything.**
- **Hard user constraints on this fleet:** do NOT enable/force S3, do NOT set
  `PlatformAoAcOverride`, do NOT disable Modern Standby via `CsEnabled`. The G14
  platform only exposes S0 Low Power Idle; forcing S3 is unsupported and can
  break USB-C/display links.
- Reboot is required for power-policy registry controls (`EnableInputSuppression`,
  `PlatformAoAcOverride`) but NOT for `powercfg -deviceenablewake`.
- After each failed experiment: revert, verify, then say plainly what was
  falsified. Users lose trust faster from silent drift than from a negative result.
- **Evidence vs cleanup**: keep the artifact that proves the finding (the `.etl`), delete
  only your own large *derived* files (multi-hundred-MB `.csv`). Bulk `rm` of several
  Temp files trips the security scanner and blocks — if a delete is refused, do not retry
  it or rephrase it; leave the file and say it is there.
- **A driver rollback is NOT a package uninstall — it does not falsify a driver-package
  hypothesis.** On GA403WR the ASUS SCI `3.1.72.0 → 3.1.70.0` INF rollback was accepted as
  "falsified", but the package installs ~100 user-mode files (`AsusECDLL\AsusEC_X64.dll`,
  `AsusAppService`, `ASUSOptimization`, `ASUSSoftwareManager`) that an INF rollback never
  touches — the hypothesis had to be reopened. Enumerate the installed payload in the
  DriverStore *before* calling a rollback a negative result; the full test is uninstall +
  `pnputil /delete-driver … /uninstall` + reboot. Details:
  `references/firmware-package-forensics.md` §0–§1.

### 0.1 Communication shape (user-enforced on this fleet)

A user with a broken machine wants **one action and one measurement**, not a menu.

- Give a single numbered block: what they do (exact keystrokes/order), what you log,
  and what each possible result will mean. Ask "which of these three?" and you get
  *"dude what are you up to"*.
- Lead with the measurement, then the conclusion, then what it rules out. Never lead
  with mechanism theory.
- **Keep a change ledger** and be ready to paste it unrequested: setting → current
  value → stock/baseline value → revert command → who changed it. "Trace the changes
  you did, it may need undoing" arrives the moment the machine gets worse, and a
  verified before/after audit is the only thing that settles it.
- Capture a **baseline snapshot before the first change** (`wake_armed`,
  `wake_programmable`, `MSPower_DeviceEnable`, `MSPower_DeviceWakeEnable`, the two
  `Enable*Suppression` values) — you cannot prove "nothing of mine is left" without it.
- When a new measurement contradicts something you asserted earlier, say so in one
  line and move on. Silently re-framing reads as guessing.
- **When asked "how did we conclude that?", answer with a three-column provenance table** —
  claim | where it came from | *observed fact / inference / hypothesis and never measured*.
  On GA403WR the honest answer to "how do you know the EC bits are absent?" was **"we don't —
  that was inference from the symptom"**; the mechanism (bits gate wake) was in the DSDT,
  the *values* were never read, and the recovery from saying that plainly was immediate.
  Expect the challenge ("I am not fully convinced of what you are saying") whenever a causal
  claim outruns its instrument — front-load the table instead of waiting for the pushback.
  Same rule as §18.1: a "root cause" is only a root cause when the metric that defines the
  bug changes.
- A correlated log signature is a **hypothesis**, never a diagnosis. Name the
  experiment that would falsify it before touching the machine; two "safe documented
  levers" applied without that step made this user's symptom worse twice.
- **Never leave an unattended probe running while the user is at the keyboard.** They see
  the panel blank/unblank and ask "what are you doing". Announce exactly what will happen,
  for how long, and what it will look like from their side — and stop the automation the
  moment they speak. An injected-input probe that fires while the user is also clicking
  produces an unattributable result anyway (`woke=True` could be either side's input).

---

## 1. Read the session record properly (Kernel-Power 506/507 EventData)

`Get-WinEvent` message text is not enough — the EventData fields carry the truth.

```powershell
$e = Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';Id=507} -MaxEvents 1
([xml]$e.ToXml()).Event.EventData.Data | ForEach-Object { $_.Name + ' = ' + $_.'#text' }
$e.Message      # friendly exit reason ("Reason: Power Button.")
```

Field interpretation (507 = exit):

| Field | Meaning |
|---|---|
| `Reason` (numeric) | wake source bitmask; **the friendly string is only in `Message`** (`Power Button`, `Input Mouse`, `Lid`, `Kernel API`…) |
| `SleepEntered` | whether the sleep phase actually happened |
| `SleepDurationInUs` | 0 ⇒ never asleep |
| `DripsResidencyInUs`, `FirstDripsEntryInUs`, `DripsTransitions` | 0 ⇒ never reached low-power idle |
| `ScreenOffDurationInUs` | how long the panel was dark |
| `MonitorPowerOnTime` | panel re-power latency (600–1100 ms is healthy) |
| `LidOpenState`, `ExternalMonitorConnectedState` | for clamshell/suppression logic |
| `IsCsSessionInProgressOnExit` | false ⇒ no Connected Standby session was running |
| `InputSuppressionActionCount`, `PowerButtonSuppressionActionCount` | suppression actually applied |

**Critical:** on many laptops `SleepEntered=false` + `DRIPS=0` + `No CS Phase 99%`
is the **normal steady state** — panel off, SoC awake. Verify against an era the
user says worked (see §2) before calling it a fault. In the GA403WR case these
values were identical before and after the regression; only the *exit reason*
changed. Reporting "it never sleeps" as the bug wasted hours.

## 2. Build the before/after table (the only reliable oracle)

```powershell
powercfg /sleepstudy /output C:\Users\<u>\AppData\Local\Temp\ss.html /duration 14   # elevated
```
Parse with `scripts/parse_sleepstudy.py` (handles the embedded JSON; naive bracket
matching fails because `[`/`]` appear inside strings).

Output shape to present to the user:

```
DATE RANGE            exit reasons (counts)
Oct 13-26   Input Mouse 24 | Input Touchpad 2 | Input Keyboard 1 | Power Button 0
Oct 27      Power Button 30 | Input Mouse 1
```
A single day flipping from "all input" to "all power button" is the regression
fingerprint, and it dates the cutover to the minute via the 506/507 timestamps.

Also useful: `Get-WinEvent ... Id=506 | group by day` to prove entry frequency is
unchanged (entry is usually NOT the thing that broke).

## 3. Map wake sources before blaming Windows

Three different "wake" concepts — do not conflate:

```powershell
powercfg -devicequery wake_armed         # currently ALLOWED to wake
powercfg -devicequery wake_programmable  # capable of being armed
Get-CimInstance -Namespace root/wmi -ClassName MSPower_DeviceWakeEnable  # per-device wake permission
Get-CimInstance -Namespace root/wmi -ClassName MSPower_DeviceEnable      # per-device SLEEP permission
```

- `MSPower_DeviceEnable` = "Allow the computer to turn off this device to save
  power" (a *sleep* policy). Flipping it does nothing for wake failures — that was
  one wasted experiment.
- A device **absent from `wake_programmable` can never wake the machine**, no
  matter what the user clicks. Say so explicitly instead of testing it forever.
- `powercfg` disambiguates duplicate names as `HID-compliant mouse (003)`; that is
  usually **not** the external mouse. Map it via `MSPower_DeviceWakeEnable`
  InstanceName (e.g. `HID\ASCE1206&Col01` = the touchpad's mouse collection).
  Pre-change "Input Mouse" exits may all be the touchpad.

## 4. Blockers: `powercfg /systempowerreport`, not `/systemsleepdiagnostics`

`/systemsleepdiagnostics` is **deprecated** and prints a "use /systempowerreport"
notice while writing nothing. Use:

```powershell
powercfg /systempowerreport /output C:\Users\<u>\AppData\Local\Temp\spr.html
```
Then grep the embedded JSON for `"Name":"No CS Phase"` — it is a blocker tree:
`No CS Phase → {Power Requests → <process>, System Idle, PDC Transition Worker}`.

Microsoft's own definition of the phase:
> the device waits for the sleep timeout to elapse **and power requests to expire**…
> It has **not yet begun quiescing** activities.

So "No CS Phase" = "never started the transition", pointing at power requests,
timer resolution, or a host controller that will not suspend — **not** at the
display driver.

## 5. Power requests / energy report

```powershell
powercfg /requests                 # live: DISPLAY:, SYSTEM:, AWAYMODE: holders
powercfg /energy /duration 60 /output ...\en.html
```
`/energy` errors that matter here:
- `USB Suspend: USB Device not Entering Selective Suspend` (names Device ID + host
  controller; AMD xHCI is `PCI\VEN_1022&DEV_151F`)
- `Platform Timer Resolution: Outstanding Timer Request` (names the process — a
  1 ms timer requestor, often a browser or VPN client, blocks deep idle)
Caveat: the report itself says these "will not prevent the system from sleeping" —
they still explain failed *deep* entry, so weigh them, don't over-claim.

## 6. Lid / clamshell / input suppression

```powershell
Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Win32k';Id=700,701}
```
- `700` = `Power Manager has requested suppression of all input (INPUT_SUPPRESS_REQUEST=1)`
- `701` = same, cleared.
Compare event counts per day: a jump from a handful (legit hibernate/clamshell) to
one pair per screen-off means suppression is being asserted on ordinary idle
timeouts, which Microsoft docs forbid with the lid open and no external display.

Registry knobs (reboot to apply):
`HKLM\SYSTEM\CurrentControlSet\Control\Power\EnableInputSuppression`
(`1` = Windows default), `EnablePowerButtonSuppression`, undocumented
`IgnoreLidStateForInputSuppression`.

## 7. The trap: suppression was a symptom, not the cause

Disabling `EnableInputSuppression` stopped every Win32k 700 event (90/day → 0) and
the user's click started reaching the OS (audible ding) — **but the standby still
exited only on Power Button, and the fast-wake path got worse**. Conclusion to
carry forward: `Win32k 700` presence is *evidence about the gate*, never proof it
is the cause. Revert such changes if the exit reason does not change.

## 8. ETW: size the trace before you start

- `wpr -start Power -start DesktopComposition -start GPU -filemode` for ~4 min
  produced a **4 GB ETL**; `tracerpt → EVTX` ran >20 min and was still growing at
  5.3 GB, and `tracerpt` stayed alive holding the file handle after the wrapper was
  killed (kill `tracerpt` explicitly to release it).
- Prefer: (a) the powercfg reports above, (b) the ETW-free input-arrival sampler in
  §12 (it answers the layer question in ~1 s of user effort), (c) only if you truly
  need provider detail, a narrow `logman` session.
- **`logman create trace ... -p "{A}" -p "{B}"` is REJECTED**: `Argument 'p' has
  been defined too many times.` / `Data Collector Set was not found.` Use one `-p`
  per command, or supply a provider list file with `-pf <file>`. A "capture" that
  silently never started wastes an entire user test cycle — always verify with
  `logman query <name>` and check the `.etl` exists before telling the user to act.
- `wpr -status` is the way to confirm a capture actually started; a second
  `-start` while recording fails with "The profiles are already running."
- A live probe beats a fat trace for "which layer is broken": hold
  `SetThreadExecutionState(ES_DISPLAY_REQUIRED)`, then broadcast
  `WM_SYSCOMMAND/SC_MONITORPOWER -1`, then `mouse_event` nudge — each tests a
  different layer. Script it via `-EncodedCommand` (§9) so it can run unattended.

## 9. Driving Windows from WSL without quoting hell

Build the script in `execute_code` and base64 it — no bash/PowerShell escaping:

```python
import base64
ps = r'''
$out='C:\Users\<u>\AppData\Local\Temp\probe.txt'
... write results to $out ...
'''
enc = base64.b64encode(ps.encode('utf-16-le')).decode()   # UTF-16LE REQUIRED
open('/tmp/enc.txt','w').write(enc)
```
```bash
ENC=$(cat /tmp/enc.txt)
powershell.exe -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait \
  -ArgumentList '-NoProfile','-EncodedCommand','$ENC'"
```
Then read the result through `/mnt/c/...`. Use `Out-File -Encoding utf8`
(the BOM strip is in MEMORY). `Start-Process -Verb RunAs` always needs the user to
click UAC — say so in the same message, or the "probe" silently never runs.

Pitfalls hit for real: `GetTickCount` is **not** a PowerShell builtin (use
`[Environment]::TickCount`); a script that throws inside the first loop iteration
dies silently, so log a line per step and write from line one.

WSL sees NTFS mtimes in **UTC** — `find /mnt/c/... -newermt` windows must be
offset from local time (a 04:45 IST install shows as 23:15 the previous day).

## 10. Reading vendor forums when they fight back

- ROG forum + Reddit are Cloudflare/Anubis-walled (403, "Just a moment", JS
  challenge). Don't conclude "no reports exist".
- Wayback pattern that works: `https://archive.org/wayback/available?url=<url>`
  → then fetch `https://web.archive.org/web/<timestamp>id_/<url>` and strip tags.
  Use `https://` (plain `http://` trips the security scanner).
- NVIDIA GeForce forums need a real browser: `browser_navigate`, then extract
  `document.body.innerText` (the accessibility snapshot is often empty).
- GitHub is the reliable channel for driver/vendor bugs:
  `api.github.com/repos/<org>/<repo>/issues/<n>` and
  `api.github.com/search/issues?q=repo:seerge/g-helper+modern+standby`.
- For G-Helper specifics: its only standby option is "Disable networking in Modern
  Standby"; the EC write it logs on every display-off
  (`19B6|63: 5A-BA-C5-C4`) is an **Aura backlight** command, not a sleep request —
  it does not put the machine to sleep.

## 11. Worked example — GA403WR, 27 Oct 2026 cutover

Symptom: panel off → mouse/keyboard/touchpad/lid do nothing; power button restores
the display in ~650 ms.

Falsified by experiment (each reverted): 26H2 feature pack, ASUS SCI
`asussci2 3.1.72.0` → 3.1.70.0, G-Helper quit, `MSPower_DeviceEnable` flipped,
`EnableInputSuppression=0`, arming touchpad+keyboard via
`powercfg -deviceenablewake`.

Established: entry into Modern Standby unchanged (14/day before, 35 on the
cutover day); `SleepEntered=false`/`DRIPS=0` in **both** eras; display driver never
resets; the only armed wake source is the touchpad's mouse collection; external
mice are not wake-capable at all.

Open (the correct next question): does the **touchpad** alone wake it? Yes ⇒
configuration expectation was wrong (mice were never wake sources). No ⇒ the single
armed device is not delivering its wake, i.e. a genuine wake-path regression.

Vendor context worth citing in an ASUS case: ROG thread 1143854 (GA403WR 0x113),
ROG 1103867 (GA403WW black screen; ASUS staff script = uninstall GPU in Device
Manager, reboot, install ASUS-shipped driver), NVIDIA MUX/Connected-Standby thread
(users mitigate with S3 fallback — **excluded here**), and Q&A evidence that a
host controller which will not suspend blocks deep low power.

---

## 12. The decisive fork — does input reach Windows at all?

Everything in §1–§11 describes the wake *machinery*. One measurement splits the
problem in two, needs no ETW, and takes the user ~1 second of effort per click:
**sample the system's last-input clock once a second and interleave it with the
506/507 events by timestamp.**

Run `scripts/idle_input_sampler.ps1` (hidden, elevated, detached; writes
`%TEMP%\idle.log` with `HH:mm:ss idle=Ns | DISPLAY: … SYSTEM: …`). Ask the user for
one pass: hands off until the panel times out → 10 s → click/keys/touchpad → power
button. Then read the log:

| Log shape | Conclusion | Next step |
|---|---|---|
| `idle=` **resets to 0** repeatedly while the panel stays dark | input **is** arriving; the **display power-on path** refuses to light the panel | graphics driver / panel power (AMD iGPU, PSR/Vari-Bright) |
| `idle=` **keeps climbing** straight through the clicks | input never reaches the OS | HID/wake-routing at firmware/EC level |

Worked result on GA403WR: `idle=180→186` (timeout), then `idle=0` ten times across
the next 14 s, with `506` at 18:18:29 and `507 … Power Button` at 18:18:50 — i.e.
the user typed and clicked for 14 s into a machine that heard every event and never
lit the panel. That single interleave retired four long-standing theories (wake
routing, HID, input suppression, "deep sleep") and moved the target to the display
stack.

Practical notes:
- Get `GetLastInputInfo` behind a **C# helper that returns seconds** (`Add-Type`),
  not PowerShell struct marshalling — nested-struct instantiation
  (`New-Object Foo+LI`) is the part that quietly breaks; a `static int Seconds()`
  method avoids it entirely. `[Environment]::TickCount` (not `GetTickCount`).
- Sample every ~950 ms in a `for` loop, one line per tick, `Out-File -Append`
  immediately — if the process dies you still keep the evidence.
- The panel timeout is `VIDEOIDLE` (3 min default); the log shows the panel going
  dark as `idle` crossing 180. If `idle` never exceeds ~10 s, the screen never went
  dark and the test did not run — say so instead of interpreting noise. (A machine
  that resets `idle` every few seconds with nobody touching it is itself a finding.)
- Keep `powercfg /requests` in the same line: when every category reads `None.`
  through the dark window, "an app is blocking sleep" is dead and should be stated
  as falsified.

## 13. Ordering the remaining candidates after the fork lands on \"display\"

1. **AMD iGPU driver** (internal panel owner on hybrid G14s). Compare the installed
   version/date (`Get-CimInstance Win32_VideoController`) against ASUS's GA403WR
   support page package; a 12–16 month old driver is common on these units.
   ASUS's own documented sequence: Device Manager → Display adapters → uninstall
   the adapter (no driver-delete checkbox) → reboot → install the **ASUS-shipped**
   driver, not the AMD generic.
   **Tested on GA403WR 28 Oct 2026: reinstalling the ASUS-package AMD driver changed
   nothing** — the panel still needed the power button afterwards. Keep it as a
   candidate, but do not lead with it: ~20 min plus a reboot of user patience, already
   spent once. Same for PCIe ASPM → Off on AC (no effect on GA403WR).
2. **Panel Self Refresh / Vari-Bright** in AMD Software → Display — the classic
   "OS thinks the display is on, panel stays black" failure pair.
3. Firmware only after 1–2: EC power drain first (shutdown → unplug charger +
   monitor → hold power 40 s → boot; clears EC state that survives reboots, and
   can reset an EC-stored battery charge limit), then BIOS.
4. Escalation evidence to ASUS: the before/after exit-reason table (§2), the
   `idle`-resets-during-dark-window log (§12), `SleepEntered=false`/`DRIPS=0` in
   both eras, and the falsified-hypothesis list — this is a compact, hard-to-refute
   case, and it reads far better than a narrative of what was tried.

## 14. Attributing input per device — and the secure-desktop blind spot

When the idle sampler says "input arrives" but the user reports "the Caps Lock LED
never changed", both can be true: input may be landing on the **lock screen / secure
desktop**. The session-wide last-input clock updates, but low-level hooks in a normal
user process are never called for the secure desktop.

Instrument: `SetWindowsHookEx(WH_KEYBOARD_LL=13)` + `(WH_MOUSE_LL=14)` in a C#
helper, run hidden and detached, logging `HH:mm:ss.fff KEYBOARD vk=0xNN msg=256/257`
and `MOUSE msg=512/513/514`. Needs `Application.Run()` as the message loop and
`-ReferencedAssemblies System.Windows.Forms,System.Drawing`. Ready-made:
`scripts/input_hook_logger.ps1`.

Sanity-check it before trusting it: inject `[System.Windows.Forms.SendKeys]::SendWait('a')`
from another process — LL hooks capture injected input too (`KEYBOARD vk=0x41`).
If that never appears, the hooks never installed and the log proves nothing.

Read the three worlds (sample `(Get-Process LogonUI).Count` **alongside** idle — without
it the hook log and the idle log look contradictory):

| During the dark window | Meaning | Next step |
|---|---|---|
| hooks see events, `logonui=0` | input lands in an unlocked session, display still dark | display power-on path (§13.1–13.2) |
| hooks silent, `idle` resets, `logonui=1` | input is going to the lock/secure desktop | the wake failure is on the lock-screen path — test with "require sign-in on wake = never" |
| hooks silent, `idle` flat | input never arrives at all | firmware/EC wake routing |

Key codes seen in practice: `0x41`=A, `0x14`=Caps Lock, `0x08`=Backspace, `0x0D`=Enter.
Mouse: `512`=WM_MOUSEMOVE, `513`/`514`=left button down/up.

Pitfalls hit for real:
- Verify the log is **advancing** a few seconds after launch before telling the user
  to act; a hidden elevated powershell can die early and leave a 19-line file that
  looks like "no input".
- Ask for a control observation: does the Caps Lock LED work while the screen is ON?
  Without it, "LED didn't change" is uninterpretable.
- A dark window with zero hook events is **not** proof that input failed — the user may
  simply not have touched anything. Either confirm they ran the sequence, or interleave
  with the §12 idle counter (which cannot be faked by silence).
- **Lock-screen timing is itself evidence.** On this fleet `LogonUI` appears in the same
  second `idle` crosses `VIDEOIDLE` (observed `idle=180 → logonui=0`, `idle=181 →
  logonui=1`), i.e. the session locks as Modern Standby is entered, and the user sees a
  lock screen with no PIN on recovery. Rule out the obvious causes before going further:
  `HKCU\Control Panel\Desktop` can read `ScreenSaveActive=1` with an **empty**
  `SCRNSAVE.EXE` (not a screensaver lock), `…\Policies\System\InactivityTimeoutSecs` is
  unset, `HKLM\SYSTEM\CurrentControlSet\Control\Power\ConsoleLockDisplayOffTimeout` is
  unset (default 60 s). Security `4800/4801` lock events are normally absent because that
  audit subcategory is off by default — process presence of `LogonUI` is the usable signal.

## 15. Device-removal forensics — Kernel-PnP 1010 "surprise removed"

When a device leaves the bus during blank/standby it explains **two** symptoms at once:
input cannot wake the machine (the device is literally no longer present), and the user
reports hearing the Windows device-disconnect chime while away from the machine. It is
also the cheapest way to *date* a regression, using the §2 per-day grouping trick.

Channels that exist and are enabled by default:

| Log | Use |
|---|---|
| `Microsoft-Windows-Kernel-PnP/Device Management` | **event 1010 = surprise removal** (the workhorse) |
| `Microsoft-Windows-Kernel-PnP/Configuration` | device configuration/arrival |
| `Microsoft-Windows-UserPnp/DeviceInstall` | install service start/stop |
| `Microsoft-Windows-Storage-ClassPnP/Operational` | storage arrivals |
| `Microsoft-Windows-USB-USBHUB3/Operational` | **often does not exist** — don't build a plan on it |

Filtering the **System** log for `connect|arriv|remov|plugged` returns nothing for
ordinary devices — that dead end looks like "no device events" and misleads. Go straight
to the PnP channel. `scripts/deviceremoval_report.ps1` does the query, per-day grouping
and audio-endpoint name resolution in one shot.

```powershell
Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-Kernel-PnP/Device Management'; StartTime=(Get-Date).AddDays(-7)} |
  Where-Object { $_.Message -match 'surprise removed' } |
  ForEach-Object { $_.TimeCreated.ToString('MM-dd HH:mm:ss') + '  ' + (($_.Message -replace '\s+',' ').Substring(0,150)) }
```

Resolving `SWD\MMDEVAPI\{guid}` to the real hardware (audio endpoints are how a *video*
link teardown becomes visible):

```powershell
$p = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render\{guid}\Properties"
(get-ItemProperty $p).'{a45c254e-df1c-4efd-8020-67d146a850e0},2'   # FriendlyName  e.g. "BenQ GW2780"
(get-ItemProperty $p).'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'   # DeviceDesc    e.g. "NVIDIA High Definition Audio"
```

Interpretation:

- **Audio endpoint removed at *every* blank** ⇒ the GPU's display output link is being
  torn down, not merely blanked. On the GA403WR this went from 1–5 removals/day to
  **42 and 37** on the two days after the cutover, while the monitor stayed plugged in.
  With the dGPU output gone there is nothing for input to re-power; the EC power button
  rebuilds it (~650 ms) — matching "only the power button works".
- **`USB\VID_xxxx&PID_yyyy` surprise-removed with `Count of devices removed: 13`** ⇒ an
  entire composite (keyboard + mouse + children) left the bus during standby. Those
  devices cannot deliver wake input while absent, and the removal itself plays the chime
  the user hears.
- A removal timestamped shortly *before* the power-button press is usually USB power
  being cut during standby, **not** the user unplugging something. Check the 506/507
  window first, then answer "what was plugged/unplugged" with the instance IDs and the
  resolved friendly names — never guess.

Sanity note: unrelated virtual devices also emit 1010 (`SWD\SGDEVAPI\…`,
`SWD\MMDEVAPI\…` for a device that is genuinely gone). Weigh a removal by *which* real
device it maps to and by whether the count changes across the regression date.

### 15.1 Before blaming anything: rule out a shutdown, then sample presence

**A removal *cluster* is usually a reboot, not a fault.** On GA403WR a burst at
`21:31:34` (many `BTHLEDevice\…`, `SWD\MSRRAS`, `SWD\MSDAS`, MMDEVAPI) turned out to be
shutdown teardown: `User32 1074` "winlogon.exe has initiated the restart" at `21:31:24`,
`Kernel-Power 109` reboot transition at `21:31:39`, `Kernel-General 12` start at
`21:32:25`. Always pull those three IDs for the same window before reporting a fault —
otherwise you hand the user a scary device-removal list that means nothing.

**Presence sampling beats reasoning about policy.** Every 2 s, count the nodes of each
real device family and interleave with the 506/507 state, then read the dark rows:

```powershell
$devs = Get-PnpDevice -PresentOnly
$tp  = @($devs | Where-Object { $_.InstanceId -like '*ASCE1206*' }).Count      # touchpad
$kbd = @($devs | Where-Object { $_.InstanceId -like '*VID_0B05&PID_19B6*' }).Count
$usb = @($devs | Where-Object { $_.InstanceId -like '*VID_258A&PID_002A*' }).Count
$hid = @($devs | Where-Object { $_.Class -eq 'HIDClass' }).Count
$xhc = @($devs | Where-Object { $_.InstanceId -like 'PCI\VEN_1022&DEV_151*' }).Count
"$t dark=$dark touchpad=$tp asusKbd=$kbd wired=$usb hidCount=$hid xhci=$xhc" | Out-File -Append ...
```

Results that matter (GA403WR, 28 Oct 2026):

- **Short standby (~57 s): every node steady** (`touchpad=4 asusKbd=11 wired=13 hidCount=25
  xhci=5` before, during and after; zero 1010 events). Peripherals keep power in normal
  Modern Standby — so "USB is being cut" is **not** the short-window explanation, and
  window-level device power-down should be stated as falsified for that case.
- **Long standby (4 h): devices genuinely leave.** Same composite `surprise removed` at
  ~35 min and ~2 h, the BLE mouse collections at ~3.5 h — the chimes the user hears, and
  proof that nothing *can* wake it after that long. Two layers, not one: panel path fails
  from t+2 s (devices present), device absence fails everything after ~35 min.
- Model expectation to quote: on G14s USB **staying** powered in sleep is normal —
  r/ZephyrusG14 owners repeatedly failed to make ports power down, and ASUS FAQ 1042220
  is about the opposite problem. So an occurred surprise-removal mid-standby is abnormal
  and worth an ASUS case on its own.
- The fixes for the long-window half (untick "Allow the computer to turn off this device"
  on the 4 root hubs + both xHCI controllers; disable USB selective suspend) target the
  removals only — they will not touch the short-window panel failure. Say that up front so
  a partial result is not misread as the whole fix.

## 16. "It works if I click straight away, but not after a delay" — the time threshold

Ask this **early**, in the first three exchanges: *does it ever work?* A user saying
"right after the screen goes off the mouse wakes it, but if I wait too long nothing
does" reframes the whole problem — a **transition** happens some seconds into the dark
period and kills wake. Everything upstream (HID, arming, suppression, policy) is then
proven healthy at t+2 s by the user's own observation, and the investigation collapses
from "the wake path is broken" to "find the transition and what triggers it".

Measure it instead of guessing (`scripts/wake_threshold_probe.ps1`):

1. Wait for a **fresh** `506` newer than script start (panel just went off).
2. Every N seconds: `mouse_event` nudge → sleep 2 s → read newest `507`; if
   `507 > 506` the display came back.
3. Log `t=NNs woke=True/False`, plus `GetLastInputInfo` idle for context.

Design pitfall that cost a cycle: **a successful wake ends the dark period**, so one run
yields exactly one data point. Do not `break` on first success and call the number a
threshold — either re-arm the user for another episode per delay, or pass a delay
schedule (10 → 30 → 60 → 120 → 300 s) and let each episode consume one entry. The
boundary is what matters, and it is only meaningful if you crossed it.

Candidate transitions to check at that boundary, cheapest first:

| Candidate | How to confirm |
|---|---|
| Aura keyboard-backlight timeout (EC, often 30–60 s) | cosmetic by itself — the standby **entry** is at `VIDEOIDLE`, not at backlight-off (verified: `idle=180 → 506` in the same second, backlight goes later). Only suspect it if the wake boundary matches it exactly. |
| USB selective suspend / port power-down | PnP 1010 surprise removals (§15); `powercfg /energy` "not entering selective suspend" |
| Lock-screen handoff | sample `(Get-Process LogonUI).Count` per second (§14) — on this fleet it flips 0→1 at the panel-off second |
| GPU output link teardown | `SWD\MMDEVAPI` removals at each blank, resolved to the monitor (§15) |
| PCIe ASPM L1 | see below |

### 16.1 The settings that can actually power down USB/PCIe (and what they do not do)

Enumerate all four before blaming one, and read the *current* value of each:

```powershell
powercfg /q SCHEME_CURRENT 2a737441-1930-4402-8d77-b2bebba308a3 48e6b7a6-50f5-4782-a5d4-53bb8f07e226  # USB selective suspend
powercfg /q SCHEME_CURRENT 501a4d13-42af-4429-9fd1-a8218c268e20 ee12f906-d277-404b-b6da-e5fa1a576df5  # PCIe ASPM (SUB_PCIEXPRESS)
Get-CimInstance -Namespace root/wmi -ClassName MSPower_DeviceEnable   # "Allow the computer to turn off this device"
```

- `USB selective suspend` = `1` Enabled is the **normal default**; it idles a device but
  keeps it enumerated. It does **not** explain a surprise removal.
- `Allow the computer to turn off this device` is `True` by default on every USB root hub
  **and** on the xHCI controllers (`PCI\VEN_1022&DEV_151A/151B/151F` on AMD). This is the
  one that can cut VBUS.
- Per-device USB policy: `EnhancedPowerManagementEnabled=1` + `AllowIdleIrpInD3=1` under
  `HKLM\SYSTEM\CurrentControlSet\Enum\USB\…\Device Parameters`.
- **PCIe ASPM = "Maximum power savings" on AC is not normal** — most OEM plans use
  Moderate. It governs the link states of the xHCI controllers *and* the dGPU.
- Settings GUI gotcha: changing "Link State Power Management" there wrote **AC only**
  (`0x0` = Off) while **DC stayed `0x2` = Maximum**. Always read both indexes back and
  finish with `powercfg /setactive SCHEME_CURRENT`.
- Result on GA403WR: ASPM Off on AC did **not** fix the wake failure — record that so it
  is not retried.

### 16.2 Add-Type pitfall that silently kills the probe

A `public static extern` P/Invoke whose parameter uses a **non-public** struct fails to
compile with `Inconsistent accessibility: parameter type '…LI' is less accessible than
method '…GetLastInputInfo(ref …LI)'`, and the script then keeps running with a missing
type (every call throws). Declare the struct `public struct LI`. Verify the helper with a
one-line call and log `csharp ok` before asking the user to do anything.

---

## 17. Inventory the firmware wake path before blaming Windows

When the user asks "what is the hardware path and what software sits on it", this is
the answer. Shape is generic for ASUS ROG; instance IDs below are GA403WR.

| Device instance | Role | Driver / INF |
|---|---|---|
| `ACPI\PNP0C09` | **Embedded controller** — owns power button + platform wake mask | `machine.inf` / `Acpi.sys` |
| `ACPI\ASUS2018` | **ASUS System Control Interface v3** (ATK WMI/ACPI bridge) | `oem76.inf`, v3.1.72.0 |
| `ACPI\PNP0C14\ATK` | WMI-for-ACPI node the AML exposes | `wmiacpi.inf` |
| `ACPI\ASUS9001` | Armoury Crate control interface | `oem85.inf` |
| `ACPI\ASCE1206` | **I2C HID touchpad** | `hidi2c.sys` |
| `ACPI\AMDI0010` ×4 | AMD I2C controllers carrying the touchpad | `amdi2c.sys` (`oem69`) |
| `ACPI\AMDI0030` | **AMD GPIO** — the wake lines | `amdgpio2.sys` (`oem73`) |
| `PCI\VEN_1022&DEV_151F` | xHCI (USB keyboard/mouse) | `USBXHCI.SYS` |
| `ACPI\PNP0C0C / PNP0C0D / PNP0C0E` | Power button / Lid / Sleep button | `machine.inf` |

```powershell
Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -match '^ACPI\\' } |
  ForEach-Object { $v=Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion'
                   $i=Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_DriverInfPath'
                   '{0,-42} {1,-40} v={2} inf={3}' -f $_.FriendlyName,$_.InstanceId,$v.Data,$i.Data }
Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -match 'Acpi|Asus|pci|USBXHCI|hid|i2c|gpio' } |
  Select-Object Name,State,StartMode,PathName
```

- **ASUS SCI reinstalls itself — and something keeps upgrading it.** A `asussci2 3.1.72.0 →
  3.1.70.0` rollback was undone by the later BIOS flash / Windows Update (back on `oem76.inf`
  v3.1.72.0), and mid-investigation the active package silently advanced again to **3.1.73.0**
  (`oem122.inf`, `DriverVer 10/19/2026`) — invalidating every earlier version reading and every
  "rollback" derived from it. The mover is **Windows Update shipping the Store app
  `B9ECED6F.ASUSPCAssistant`**, whose setup re-runs the SCI installer (companion file
  §10.5.1); the secondary mover is `AsusLiveUpdate` inside service
  `ASUSSoftwareManager`. Never assume a rollback persisted: re-read version **and** InfPath
  immediately before each test, and disable that service first or the A/B is void
  (companion file §10.5–§10.6).
- `AsusSAIO` normally shows `Stopped/Manual`; that is not a fault.
- Ready-made: `scripts/wakepath_inventory.ps1` (devices + drivers + CM_POWER_DATA + wake
  queries in one run).

### 17.1 CM_POWER_DATA — the firmware's own wake claim, decoded

`DEVPKEY_Device_PowerData` returns a 56-byte `CM_POWER_DATA`: offset 0 size, 4 most
recent device power state, 8 capabilities bitmask, 24–51 `PowerStateMapping[7]`,
**52 `DeepestSystemWake`**. Capability bits: `0x1 D0`, `0x2 D1`, `0x4 D2`, `0x8 D3`,
`0x10 WkD0`, `0x20 WkD1`, `0x40 WkD2`, `0x80 WkD3`, `0x100 warm-eject`.
`SYSTEM_POWER_STATE`: `1` = Working (S0), `5` = Hibernate.

Decoded results on GA403WR:

| Device | caps | Deepest system wake |
|---|---|---|
| Touchpad I2C HID + `HID\ASCE1206&Col01/02` | `0x89` = D0, D3, **WkD3** | Hibernate |
| ASUS keyboard `USB\VID_0B05&PID_19B6` (+ HID kbd) | `0x7F` = D0–D3, **WkD0/D1/D2** | Working (S0) |
| Wired kb/mouse `USB\VID_258A&PID_002A` | **no power data at all** | — |
| ACPI Lid / Power Button / Sleep Button / EC / ASUS SCI | `0x09` = D0, D3 | Unspecified |

How to read it — and its limit:

- **No power data ⇒ the device can never be a wake source**, no matter what the user
  ticks. That is the definitive answer for external mice on this fleet; state it instead
  of testing again.
- Devices *do* declare wake (touchpad from D3, keyboard from D0–D2) while still not
  waking — so a healthy CM_POWER_DATA is not evidence the wake works.
- **The table cannot convict firmware**: the Power Button and Lid report
  `Unspecified` and obviously work. `CM_POWER_DATA` describes *device* power-state
  capability, not the EC's ACPI wake mask. Say so; do not use it as proof.
- Supporting "nothing ever woke by device": `powercfg /lastwake` →
  `Wake History Count - 0`, and `powercfg -devicequery wake_from_S3_supported` listing
  only audio endpoints.

### 17.2 BIOS flash is a falsification, not a fix — record it

GA403WR **309 (17-09-2025) → 312 (22-09-2026)** plus a post-flash EC drain: the *first*
standby on the new firmware still exited `Power Button` (19.8 s dark, `SleepEntered=false`).
A flash also **resets power-plan tweaks** — after it, PCIe ASPM was back to
`Maximum (2/2)` and USB selective suspend back to `Enabled (1/1)`. Re-read every setting
you had changed after any BIOS update, and do not offer a second flash as a fix.

## 18. When every layer is falsified: how to close the case

Falsified by experiment on GA403WR (each reverted, each re-read to confirm): 26H2 feature
pack, ASUS SCI 3.1.72.0→1.70.0, G-Helper quit, `MSPower_DeviceEnable`, `EnableInputSuppression=0`,
wake arming (ACPI **and** every HID collection), AMD iGPU driver reinstall via ASUS package,
PCIe ASPM Off on AC, USB/port power settings, EC drain (×2, incl. post-flash), BIOS 309→312,
external monitor + HDMI audio-endpoint teardown.

What remains is not a setting: **EC/ACPI wake routing or panel power sequencing** — i.e.
firmware/hardware class. Say it plainly instead of offering another tweak.

Evidence package to hand ASUS (compact, hard to refute):

1. before/after exit-reason table (§2) — the regression fingerprint;
2. the `idle`-resets-during-dark-window log (§12) or hooks/presence logs (§14–15);
3. `SleepEntered=false` / `DRIPS=0` in **both** eras (not a sleep-state failure);
4. peripherals present during short standby (§15.1) + real removals during long standby;
5. the falsified list above — it stops the first-line script being re-run at you.

ASUS channel realities:

- ROG forum 1080824 (same "screen never turns on after sleep", ASUS staff reply) shows their
  script: **run the built-in MyASUS hardware diagnostic first**, then monitor for
  recurrence. Do that before opening the case — it is the record they require.
- Cite: 1143854 (GA403WR 0x113), 1103867 (ASUS staff: uninstall GPU in Device Manager →
  reboot → install ASUS-shipped driver), 1167041 (G615LP ACPI GPE `L6b/L6e` storm — BIOS 340,
  40 s EC reset, and disabling wake-on Wi-Fi/USB4 all failed, i.e. precedent that these
  platform wake faults survive firmware updates).
- **Not inspectable from user mode:** DSDT/SSDT `_PRW` and the EC wake methods. Needs a
  kernel debugger (`bcdedit /debug on` + WinDbg) or Linux `acpidump`. Offer it as the next
  read-only step and label it as the artifact an ASUS engineer cannot wave off.
- **Ran it — see §19.** The ACPI GPE trace is what finally closed this case; do it before
  escalating, because its result is decisive in either direction.
- Still legitimately untried: the USB/port-power fixes, which only address the long-standby
  device-vanish half.

### 18.1 Premature "found it" is the most expensive mistake in this playbook

On GA403WR four separate findings were announced as the cause and then falsified:
`Win32k 700` input suppression, unarmed wake devices, the HDMI/MMDEVAPI teardown, and PCIe
ASPM. Each cost a test cycle plus user trust, and prompted "you did not give any clear
information" / "what are you up to".

Rule: call something a **root cause** only when the metric that defines the bug changes
(here: `507` exit reason becomes `Input Mouse`). Until then it is a hypothesis — and say
which result would falsify it *before* touching the machine.

---

## 19. The ACPI GPE trace — how this case actually closed (do this before escalating)

Question it answers: **does the platform raise a wake event when the user touches an input
device?** If a GPE fires, the hardware path works and the ACPI mask is dropping it. If
nothing fires, the EC wake routing is dead. Either answer is decisive, and it needs ~60 s
of dark window.

### 19.1 Start the capture (provider FILE, not multiple `-p`)

`logman` rejects repeated `-p` (§8). Write a provider list and use `-pf`:

```
{C514638F-7723-485B-BCFC-96565D735D4A} 0xFFFFFFFFFFFFFFFF 5   # Microsoft-Windows-Kernel-Acpi
{331C3B3A-2005-44C2-AC5E-77220C37D6B4} 0xFFFFFFFFFFFFFFFF 4   # Microsoft-Windows-Kernel-Power
{DAB01D4D-2D48-477D-B1C3-DAAD0CE6F06B} 0xFFFFFFFFFFFFFFFF 5   # ACPI Driver Trace Provider
```

```powershell
[System.IO.File]::WriteAllLines($prov, $lines, (New-Object System.Text.ASCIIEncoding))  # ASCII, no BOM
logman create trace acpit -pf $prov -o "$dir\wakeacpi.etl" -f bin -max 200 -bs 64 -ct perf
logman start  acpit
logman query  acpit        # MUST say Status: Running — a silent failure costs a user cycle
```

Cap with `-max 200` MB. Two providers at these levels for ~2 min ⇒ ~70 MB ETL, which
`tracerpt` converts in well under a minute. Ready-made: `scripts/acpi_gpe_trace.ps1`.

### 19.2 Convert and put it on a clock

```powershell
tracerpt "$dir\wakeacpi_000001.etl" -o "$dir\wake.csv" -of CSV -y
```

`tracerpt` CSV layout (unquoted, comma-space separated):
field 0 provider name, 2 event ID, **16 `Clock-Time` = FILETIME integer** (100 ns ticks
since 1601-01-01 UTC), 17 `Kernel(ms)`, 19 user data.

```python
EPOCH = datetime(1601,1,1,tzinfo=timezone.utc)
t = (EPOCH + timedelta(microseconds=int(field16)/10)).astimezone(LOCAL_TZ)
```

Then histogram the window **per second, split by provider** — that is what makes the burst
structure visible:

```
sec      total  acpi  power
03:00:40  18810   120 18690   ← standby entry
03:00:46    111 ACPI events   ← unattributed burst — do NOT read this as input (§19.6)
03:00:59  13140   157 12983   ← power button
03:01:01 153369   39 153330   ← wake processing (Kernel-Power explodes, ACPI flat)
```

Pitfall: **Kernel-Power is noise** (hundreds/sec idle, 150 k/s during a wake). Never read
"event volume" as signal — filter to `Kernel-Acpi` and then to specific event IDs.

### 19.3 Name the event IDs before interpreting

```powershell
(Get-WinEvent -ListProvider 'Microsoft-Windows-Kernel-Acpi').Events |
  Select-Object Id, Description | Format-List
```

| ID | Meaning (verbatim from the manifest) |
|---|---|
| **2** | **"Unexpected GPE event was fired on GPE bits that should be disabled."** |
| 7 | "ACPI method %2 evaluation has %3" (method executions — the 1 Hz `_BST` battery poll shows up here) |
| 24 / 25 | button notification received / button IRP completed (**the power-button IRQ**) |
| 4 | thermal trip-point change |
| 1 | memory range marked reserved |

### 19.4 The decisive result on GA403WR (29 Oct 2026)

**7** `ID 2` events in the whole 2-minute trace — and all 7 inside the standby window:

```
03:00:40.470  ×2   ← Modern Standby entry
03:00:44.521       ← dark window  (+3.9 s)
03:00:46.547       ← dark window  (+2.0 s)
03:00:58.088       ← dark window  (+11.5 s)
03:01:01.411       ← after power-button wake
03:01:03.437       ← after power-button wake
```

**These three middle events were originally announced as "the user's inputs" — that was
falsified in the same session (§19.6). Do not repeat it.** The raw facts are only:

- 3 GPE firings inside a 19 s dark window during which the user made ~8 input actions
  (`ID 24/25` button IRQs at `58.3` for the physical press vs `507` logged at `59.29`).
- **3 ≠ 8**, and a GPE payload is a **GPE bit number**, not a device and not an input count.
- So the trace proves *the platform fires GPEs on masked bits around standby entry/exit* and
  *no wake was delivered*. It does **not** attribute those GPEs to input, and it does not
  count input.

What it does establish, together with §12/§14/§15: no device wake of any kind is delivered
between entry and the button press. **Locating** the break (device → controller → ACPI)
requires the `_PRW` inventory in §20 and a USB-bus trace — not GPE counting.

### 19.5 How to report it

Pair the trace with: the before/after exit-reason table (§2), `wake_armed` showing the device
armed, peripherals present during the dark window (§15.1), `powercfg /lastwake` →
`Wake History Count - 0`, and `SleepEntered=false`/`DRIPS=0` in both eras. Then the one
sentence an ASUS engineer can act on:

> "No wake from any input device after Modern Standby entry; only the EC power button works
> (~650 ms). The firmware's `_PRW` inventory contains four entries, all PCIe ports (SD reader,
> USB4 router, WWAN, dGPU) — none for the xHCI bridges `GPPA`/`GPPC` or the `I2CA` touchpad.
> Device power data still reports wake capability for the touchpad and keyboard, and the DSDT
> declares 16 `_S0W` entries, so the S0ix device-wake declarations exist but no device wake is
> ever delivered. Requesting a firmware/EC fix or RMA."

Keep the `.etl` (it is the evidence); the multi-hundred-MB `.csv` can be deleted after the
histogram is produced.

### 19.6 Retraction — what ID 2 actually was on GA403WR (read this before interpreting GPEs)

The user pushed back with the right question: *"I clicked ~8 times — how many events did you
see?"* Answer: **3**, and a GPE payload is a **bit number**, not a device. Reading the tables
(§20) then identified the bits:

| `<UserData>` | GPE bit | Owner per `_PRW` inventory |
|---|---|---|
| `0x2` | 2 | `\_SB.PCI0.GPP4` → `GPP4.SDCR` = **SD card reader** |
| `0x0` | 0 | undeclared / EC-side |

So the "unexpected GPE on disabled bits" events were the **SD-card-reader PCIe port** asserting
PME on a masked bit — nothing to do with the mouse, keyboard or touchpad. Two lessons:

- **Never map an event count to a human action count.** If the numbers don't match exactly,
  the attribution is wrong; say so in one line and move on (user trust depends on it).
- **USB/input traffic does not produce one GPE per event.** USB goes through the xHCI
  controller's interrupts; an I2C touchpad goes through GPIO/I2C. GPEs are platform lines.
  GPE counting is the wrong instrument for "did my click arrive" — that is §12 (idle clock),
  §14 (hooks, with the secure-desktop caveat) or a USB-bus trace.
- Corollary: a `Kernel-Acpi` ID 2 burst at standby entry/exit is **common benign firmware
  noise** (EC/thermal/AC assertions on bits Windows doesn't care about). It is a hypothesis
  generator, never a diagnosis.

## 20. Dump and read the ACPI tables (the `_PRW` inventory)

The user's question — *"if the ACPI table decides whether the bit should be raised, why not
read the table?"* — is correct, and it needs no kernel debugger. Windows caches every table
under the registry.

### 20.1 Extract

```
HKLM\HARDWARE\ACPI\<SIG>\<OEMID>\<OEMTABLEID>\<REVISION>   values named by 8-hex offset:
                                                          00000000, 00000040, …
```

- Top-level signatures to expect: `DSDT`, `FADT`, `RSDT`, `FACS`, `SSDT`, and **`SSD1`…`SSDR`**
  (each is one SSDT; GA403WR has **30 tables** total). A filter anchored on `^SSDT$` silently
  misses most of them — walk **every** top-level key.
- Each table is split into values named `00000000`, `00000040`, … — concatenate them in
  sorted-name order to rebuild the table. Names are hex offsets, so plain string sort works
  for tables under ~4 GB, and are the reason `Get-ItemProperty -Name Data` finds nothing.
- Ready-made: `scripts/acpi_table_dump.ps1` (elevated, writes `%TEMP%\acpi\*.bin`).

### 20.2 Read — the tables ship their own ASL source

AMD SSDTs (and often the vendor DSDT) embed the original ASL as ASCII comments, so string
extraction beats implementing an AML parser:

```python
strings = re.findall(rb'[\x20-\x7e]{10,}', open(f,'rb').read())
#  PLA-ASL-\_SB.PCI0.GPP4._PRW Return GPRW (0x2, 0x4)
#  OEM-ASL-\_GPE._E10
#  OEM-ASL-PCIe Address (0x%X)._DSW (%d %d %d)
```

`GPRW(<bit>, <state>)` is the wake declaration: first arg = **GPE bit number**, second = wake
capability state. Build the inventory with one regex over every table:

```python
re.finditer(r'([\\\w\.]{6,})\._PRW[^\n]{0,80}?GPRW\s*\(([^)]{0,40})\)', text)
```

For device-level wake (no GPE) look for `_DSW`, `_PS0`, `_PS3`, `_PRW`, and `_CID PNP0C50`
(touchpad). Enumerate children of a bridge via the `\_SB.PCI0.GPPx.<child>` path strings that
AMD's UPEP/GPIO tables list (`GPP4.SDCR`, `GPPC.XHC0`, `GPP9.PEGP`, …).

### 20.3 Result on GA403WR (BIOS 312) — the whole firmware has four wake sources

```
\_SB.PCI0.GPP4._PRW → GPRW(0x2,0x4)   GPP4.SDCR   SD card reader
\_SB.PCI0.GPP6._PRW → GPRW(0xF,0x4)   GPP6.RUSB   USB4 router
\_SB.PCI0.GPP7._PRW → GPRW(0xD,0x4)   GPP7.WWAN   WWAN slot
\_SB.PCI0.GPP9._PRW → GPRW(0x8,0x4)   GPP9.PEGP   NVIDIA dGPU
```

**No `_PRW` for** `GPPC.XHC0/XHC3/XHC4`, `GPPA.XHC1`, their bridges `GPPC`/`GPPA`,
`\_SB.I2CA.TPD1` (the `ASCE1206` touchpad), the ASUS keyboard, or the EC. The touchpad has
only `_DSW`/`_PS0`/`_PS3`/`_DSM`. Only one GPE handler exists in the DSDT (`_LCD`, GPE 0xCD);
PCIe PME handlers live in `SSDI/AMD/GPP_PME` (`\_GPE._E10`, `ETP0…ETP10`).

### 20.4 How to use the inventory

- **No `_PRW` for a device or its parent bridge ⇒ it has no declared wake route *for S1–S4*.**
  That is **NOT** the same as "cannot wake from Modern Standby" — read §20.5 before you say it
  out loud. The Device Manager "allow this device to wake" checkbox sets a *device* policy and
  needs a declared route above it; on this fleet the S0 route is `_S0W`/`_DSW`, not `_PRW`.
- `CM_POWER_DATA` (§17.1) can still say "touchpad can wake from D3" — that is capability, not
  a declared platform route. Do not use it as evidence either way.
- If the input devices have no declared wake, the pre-regression behaviour was **EC-provided**,
  so the defect class is EC firmware/hardware (BIOS flash + EC drain are the only levers, and
  on GA403WR both were negative) → ASUS RMA with this table as the artifact.
- Reading order that avoids the §19.6 mistake: **`_PRW` inventory → then GPE trace → then USB
  bus trace**. Never interpret a GPE ID before you know which device owns that bit.

### 20.5 `_PRW` is only half the picture — S0ix wake is `_S0W` + `_DSW`

ACPI 6.4 §7.3 says a device declares wake ability via **`_PRW` *or* `_PSW`**, but `_PRW`
describes wake from **S1–S4**. Modern Standby is **S0**, and there the platform uses
**`_S0W`** (deepest device state from which it can wake the SoC while in S0) plus **`_DSW`**
(arm wake per system state). An `_PRW`-only inventory can therefore look empty for input while
S0 wake is fully declared — exactly the trap that produced a wrong conclusion here.

Sweep **every** wake object before concluding anything:

```python
for sig in ('_PRW','_PSW','_S0W','_DSW','_S1W','_S2W','_S3W','_S4W'):
    print(sig, len(re.findall(sig.encode(), table_bytes)))
```

GA403WR / BIOS 312 result: `_PSW`=**0** everywhere; DSDT `_S0W`=**16**, `_DSW`=1; `SSDJ` `_PRW`=19
`_S0W`=19 `_DSW`=18; `SSDK` `_PRW`=2 `_S0W`=11 `_DSW`=12; `SSDQ` `_PRW`=8 `_S0W`=4. So S0 wake
declarations are **broad**, and "the firmware declares no wake source for input" is **not**
supportable from the `_PRW` list alone.

### 20.6 Do NOT hand-roll an AML parser to attribute objects to devices

Attempted here: scan for the Device opcode (`0x5B 0x82 <PkgLength> <NameSeg4>`) and assign each
`_S0W`/`_DSW` to the nearest preceding Device. It produced garbage — 33 "devices" in a 66 KB
DSDT, `TPD1` never found, and `_DSW` attributed to `FAN_` although the touchpad device sits
~100 bytes earlier. PkgLength has 1–4 byte encodings and objects nest inside `Scope`/`If`, so
the nearest-preceding heuristic is simply wrong.

Use a real disassembler (`iasl -d DSDT.bin`, ACPICA). In order of preference:

1. `sudo apt install acpica-tools` — needs the user's password, so **ask first**; `sudo -n`
   failing is not a blocker to report as "impossible".
2. ACPICA's prebuilt **Windows** `iasl.exe`, run on the dumped `.bin` — **ask before fetching
   anything**. If a download is blocked, stop and wait; do not retry or rephrase it.
3. Building from source needs `bison`+`flex` (`command -v bison flex` first) — usually absent;
   don't plan a build around it.

Until you have disassembled, report "owner of these `_S0W` entries unverified" rather than
inferring ownership. The §15.1 presence data already proves the devices exist; only the
*declaration* is unproven. **Resolved — see §20.7.**

### 20.7 Resolved: the `iasl` recipe, and what the DSDT actually declares (GA403WR, BIOS 312)

```bash
sudo apt install acpica-tools            # one-time; needs the user's password — ASK first
iasl -v | head -3                        # verify: "ASL+ Optimizing Compiler/Disassembler"
cd <dir holding the dumped *.bin>
iasl -d DSDT__<OEM>__<TABLE>.bin         # single table → exit 0, 490 KB .dsl, <1 s
```

- **`iasl -da *.bin` (disassemble-all / cross-reference mode) FAILS on AMD table sets:**
  `Firmware Error (ACPI): Failure creating named object [\_SB.AGRB], AE_ALREADY_EXISTS` →
  `Could not parse external ACPI tables`. The AMD SSDTs redeclare namespace objects
  (`\_SB.PCI0._DEP`, `\_SB.AGRB`, …). Disassemble **one table at a time**; read the AMD SSDTs
  via their embedded ASL-comment strings (§20.2).
- Don't plan a build from source: ACPICA needs `bison`+`flex`, normally absent. Prebuilt
  Windows `iasl.exe` is the no-sudo alternative — but **ask before fetching anything**; if a
  download is refused, stop and wait rather than rephrasing it.
- Once you have the `.dsl`, walk `Device (X) { … }` blocks with brace matching in Python
  (trivial on decompiled text — this is the thing that was impossible on raw AML, §20.6).

Result on GA403WR — every device that declares a wake-related object:

| Device | Objects | Note |
|---|---|---|
| `TPD1` (touchpad, `_HID` ASCE1206 / `_CID` PNP0C50) | `_DSW`, `_PS0`, `_PS3`, `_DSM` — **no `_PRW`, no `_S0W`** | `_DSW` is an **empty stub** |
| `I2CA`…`I2CD`, `I3CA`…`I3CD` | `_S0W` + `_PS0`/`_PS3` | the S0 gate, below |
| `FUR0`…`FUR4`, `GPP5`, `BTH0` | `_S0W` | irrelevant to input |
| `XHC0`, `XHC1`, `XHC3`, `XHC4` | **only `Name (_ADR, …)`** | zero wake objects of any kind |

`TPD1` in detail — the interrupt line *is* wake-capable, the arm method is a no-op:

```
Name (_CID, "PNP0C50")
_CRS : GpioInt (Level, ActiveLow, ExclusiveAndWake, PullUp, 0x0000, "\\_SB.GPIO", …)
Method (_DSW, 3, NotSerialized) { If (Arg0) { } Else { } }     ← does nothing at all
```

The S0 wake gate lives on the **I2C controller**, not the touchpad:

```
Method (_S0W, 0, NotSerialized) {
    If ((IC0D && IC0E)) { Return (0x04) }    // 0x04 = D3 ⇒ can wake the SoC from S0
    Else                { Return (Zero) }    //          ⇒ cannot wake
}
```

And here is the payload — where those enable bits come from:

```
IndexField (ECMI, ECMD, ByteAcc, NoLock, Preserve) { Offset (0x08), FRTB, 32 }
OperationRegion (FRTP, SystemMemory, FRTB, 0x0100)
Field (FRTP, AnyAcc, NoLock, Preserve) {
    …, IC0E, IC1E, IC2E, IC3E, IC4E, …, XHCE, …, IC0D, IC1D, IC2D, IC3D, IC4D, …
}
```

**The EC supplies the base address (`FRTB`, fetched through the ECMI/ECMD index field) of a
256-byte firmware runtime table, and the per-controller wake-enable bits — `IC0D`/`IC0E` for
I2C0 … `XHCE` for xHCI — live inside it. Across 490 KB of ASL those bits appear only as
reads; nothing in the DSDT ever writes them.**

How to say it (this is the conclusion the whole playbook was walking toward):

- "May the touchpad / may USB wake the SoC from S0?" is decided by bits the **EC firmware**
  populates. No Windows setting, driver or registry value can set them. `powercfg
  -deviceenablewake` and the Device Manager checkbox only set OS policy *above* an empty
  `_DSW`, which is why every arming experiment in §18 was negative.
- `XHC0/1/3/4` declare nothing at all ⇒ on this platform USB wake is entirely EC-side.
- The **runtime values** of `IC0E`/`IC0D`/`XHCE` are not obtainable from user mode (that needs
  reading physical memory at `FRTB`). So report "these bits gate it", never "the bits are
  clear" — that distinction is the difference between a hypothesis and a fabrication.
- One-sentence ASUS case statement:
  > Touchpad S0-wake is gated by `IC0D && IC0E` in the EC-published `FRTP` table (base `FRTB`
  > via ECMI/ECMD index 0x08); `TPD1._DSW` is an empty stub and `XHC0/XHC1/XHC3/XHC4` declare
  > no wake objects. After BIOS 309→312 + a 40 s EC drain, no device wake is ever delivered
  > (`Wake History Count - 0`); only the EC power button wakes (~650 ms). Request: refresh the
  > EC firmware and confirm the FRTP wake-enable bits are populated.

## 21. The reflash hypothesis — ASUS EC (ITE) firmware is separate from the BIOS

When the user proposes "this is firmware, a reflash will fix it", the honest answer is:
**yes, but the lever is the EC, not the BIOS.**

- ASUS ROG forum (G614PR, 2026): *"EC resets and BIOS downgrades can't fix this: the keyboard
  firmware is **separate from the BIOS**, and only a successful reflash of the **ITE chip**
  brings it back."* The embedded controller is its own ITE chip; a BIOS flash does not
  necessarily rewrite it.
- Repair write-up (ROG G513RC): *"Cross-flashed or mismatched BIOS and EC firmware producing
  **incorrect ACPI tables**"* → *"ACPI power-state bug triggered by idle, sleep, or Modern
  Standby transitions."* That is precisely this playbook's failure class.
- Counter-precedent: ROG 1167041 (G615LP) — BIOS 340, a 40 s EC drain and disabling
  wake-on-Wi-Fi/USB4 all failed to clear an ACPI GPE storm. A flash is plausible, not certain.
- Action: after any BIOS flash, **verify whether the EC version actually changed** (ASUS
  WMI/ATK interface or MyASUS firmware page). Unchanged EC ⇒ the reflash argument is still
  live and it is a service-centre action, not something `EZ Flash` performs.
- **Grade these sources out loud when you cite them** — this user asks "point me to that
  article" and checks. Both links above were retrieved as **search snippets only**: the ROG
  forum is Cloudflare-walled, and the G513RC write-up is a UK third-party repair shop whose
  trigger is a **board replacement / cross-flash**, on a different model, with a BSOD symptom.
  So it supports the *class* ("mismatched BIOS/EC ⇒ wrong ACPI tables ⇒ power-state bug on
  idle/sleep/Modern Standby"), **not** this machine. Label each as: quotation vs inference,
  official vs third-party, same-model vs analogous.
- **The primary evidence is §20.7, not the blogs.** It is re-derivable with `iasl` from the
  tables already dumped, so cite the disassembly first and the vendor links as context. When
  a claim rests on a snippet you could not read in full, say so in the same sentence.

---

## 22. Once the case is "it's firmware" — companion file

The playbook above ends at the EC/ACPI boundary. Everything past it — what a vendor
package actually installs, whether a BIOS flash really landed (ESRT), what a BIOS image
says about the EC (`PcdECFwVersion`, `$JIG$`/`IT8987`), and the ranked ladder for
restoring an EC (MyASUS component update → re-run flash → downgrade-then-upgrade → ITE
JIG service) — lives in **`references/firmware-package-forensics.md`**.

Run `scripts/firmware_package_inventory.ps1 -Filter asussci2` for the one-shot view
(ESRT firmware versions + component-firmware channel health + DriverStore payload with
hashes + devices in error).

Two answers that reference now carries and this file does not:

- **§5.1 — does the BIOS package contain an EC firmware payload at all?** Volume-by-volume
  non-`0xFF` density + entropy + string count, plus a whole-image high-entropy scan. On
  GA403WR the answer was **no** (0 candidates; the only EC artefact is a 48-byte
  `$JIG$ … IT8987` identity record), which means the flash never had an EC stage — so
  "BIOS flash didn't help" cannot falsify an EC hypothesis, and no ordering of BIOS-vs-driver
  could have changed the EC.
- **§5.2 — "should I have flashed BIOS before the driver package?"** Firmware → chipset →
  vendor software in principle, but Windows Update pushes vendor software and never BIOS, and
  ordering only matters if the BIOS actually carries the EC payload.

**When the live hypothesis is "a vendor package update did this", go to that file's §10** —
it has the version-history log that dates the change (`…\ProgramData\ASUS\EC_Logs\EC_Update.txt`),
the trick that an upgrade leaves the *previous* package staged in the DriverStore so both
binary versions can be diffed without downloading anything, and the strings+imports
double-diff that exposed a new signed challenge–response EC protocol
(`"Challenge response signature invalid"`). On GA403WR that log pinned an EC-DLL
`2.0.0.1 → 2.0.0.4` change **83 s before the first wake failure** — the only dated cause in
the whole investigation.

Two limits to carry over verbatim: the FRTP wake-enable bits (`IC0D`/`IC0E`/`XHCE`) and
the *running* EC version are **not readable from user mode** — report "these bits gate
wake", never "the bits are clear", and mark the EC stage *unverified* rather than assumed.

---

## 23. Date the regression before blaming the tables (vendor image vs running tables)

A wake failure that began *before* the BIOS flash cannot have been caused by that BIOS's
tables. **Establish each layer's last-change time against symptom onset** before
attributing cause. On GA403WR this single comparison retracted an entire "ACPI tables / EC
wake bits" theory that had been built over several hours.

Technique — the running tables are cached (§20.1); the same tables ship inside the vendor
image, so you can diff them without any UEFI parser:

1. Dump running tables → `%TEMP%\acpi\*.bin` (`scripts/acpi_table_dump.ps1`). Ready-made
   comparison: `scripts/acpi_table_image_diff.py <tables_dir> <bios_image>` prints the
   identical / near / differs breakdown plus a verdict paragraph.
2. Unpack the vendor package (`<MODEL>AS<ver>.zip` → one raw image) and locate tables by
   scanning the **whole image** for the signature, then validating the ACPI header
   (length at `+4`, checksum must sum to 0 mod 256):

```python
for m in re.finditer(rb'(DSDT|SSDT|FACP)', img):
    i = m.start(); ln = int.from_bytes(img[i+4:i+8], 'little')
    t = img[i:i+ln]
    if 60 < ln < 400000 and sum(t) & 0xFF == 0: tables.append(t)
```

3. Match by `(signature, OEM table id, length)` and count differing bytes.

GA403WR / BIOS 312 result — the running tables **are** the vendor's own:

```
image DSDT 66,275 B   vs   running DSDT 66,275 B   →  66 bytes differ (0.1 %)
82 SSDTs in the image; matched pairs differ by 2–369 bytes
```

Reading rule: a small diff (≪1 % of length, concentrated in the header) means *the same
table, runtime-patched by firmware* (checksums, revision fields). Do not call it "changed"
— that produces a false regression story.

**Then put it on the timeline:**

```
27 Oct 04:46:51   first permanent wake failure
28 Oct 20:44      BIOS 312 flashed                     ← a day LATER
```

The tables were therefore identical while wake worked *and* while it was broken ⇒ **the
tables are not the regression.** Everything in §20.7 (empty `TPD1._DSW`, `XHC0/1/3/4` with
no wake objects, the `IC0D && IC0E` gate) remains true and explains *why every Windows-side
arming attempt was a no-op* — but it was always true, so it cannot be the cause.

Consequence to carry forward: what changed 90 s before the first failure was the ASUS SCI
`3.1.72.0` package, and per `firmware-package-forensics.md` §0 an INF rollback never removed
it — so that is the live hypothesis and a **full uninstall** is the clean experiment.

### 23.1 `CM_POWER_DATA` cannot test the `_S0W` gate — do not try twice

Attempted and it does not discriminate. The reason generalises:

| Device | reported | what it actually reflects |
|---|---|---|
| `ACPI\AMDI0010` ×4 (I2C controllers) | `caps=[D0 D3]`, `deepestWake=Unspecified` | they have **no `_PRW`**, so the field is empty *regardless of `_S0W`* |
| xHCI `PCI\VEN_1022&DEV_151A/B/E/F` | `caps=[D0 D3 WkD3]`, `deepestWake=S3` | **PCI PME capability from config space** |
| touchpad `ACPI\ASCE1206` | `WkD3`, `deepestWake=Hibernate` | **not** evidence that `IC0D && IC0E` are set |

The tell: a device reporting `S3` wake on a platform whose only supported state is S0 Low
Power Idle (`powercfg /a` lists no S1/S2/S3). Those values are assembled from PCI/HID
capability data, not from the ACPI wake declarations — so neither "the gate is open" nor
"the gate is closed" can be argued from them. Only a kernel-mode read of `FRTP` at the
EC-supplied `FRTB` settles it (§7 of the companion file).

---

## 24. Falsifying a suspect user-mode vendor component (the last mile of §22)

When the dated change is a vendor *package* and a user-mode DLL is the only suspect left, three
cheap checks kill or confirm it — do them in this order, before proposing any driver surgery.

1. **EC-function probe (user does it, 2 keypresses).** Press **Fn+F7** (keyboard backlight) and
   **Fn+F5** (fan mode). Those traverse vendor service → EC. If they respond, EC communication is
   alive and "the EC stack is rejecting every command" is dead.
2. **Module presence (proves whether the DLL is even executing).**
   ```powershell
   Get-Process | ForEach-Object { $p=$_; try { $p.Modules | Where-Object { $_.ModuleName -match 'AsusEC' } } catch {} } |
     ForEach-Object { $_.FileName }     # elevated; empty ⇒ DLL not loaded anywhere
   ```
3. **Service disable + retest.** `Set-Service <vendorSvc> -StartupType Disabled` for every service
   in the package, reboot, then reproduce the symptom.

GA403WR result (30 Oct 2026, after the EC-DLL hypothesis had become "the" lead): backlight and fan
worked, `AsusEC_X64.dll` was loaded by **no process**, all six ASUS services were
`Stopped/Disabled` — and standby still exited `Power Button` (20:12:45). The user-mode package is
therefore not the ongoing mechanism. Record this: it retired the leading hypothesis in ~10 minutes
of user time and stopped a driver downgrade that would have been wasted.

Caveats to state with the result:

- A service disabled *now* does not prove it was not causal at onset — EC/registry state written at
  `T0` can persist. Say "cannot be the **ongoing** mechanism", not "was never the cause".
- Backlight may travel over **HID `SetFeature`** rather than the EC DLL, so check 1 is evidence
  about the **EC**, not specifically about the DLL.
- After 1–3, what remains running on that path is the **kernel** driver (`ATKWMIACPIIO` /
  `AsusWmiAcpi.sys`, `System` start, survives service disable) plus firmware. That is the next
  hypothesis, and it is testable only by uninstall/rollback of the whole package — not by
  disabling services.

### 24.1 Correction to §22 / companion §10 — the "signed EC protocol" framing

`AsusEC_X64.dll` 2.0.0.4 does add `BCryptSignHash`/`BCryptVerifySignature` and
`"Challenge response signature invalid"`, but the strings that define the flow are:

```
[Ext3rdCmd][IOCTL] EC_DLL_NOT_AUTHENTICATED
[Ext3rdCmd][IOCTL] EC_DRV_CHALLENGE_FAILED / EC_DRV_CHALLENGE_SIGN_FAILED
Rejected IOCTL 0x%03X: caller not authenticated (challenge not completed)
[Ext3rdCmd][HID] ERROR : Open HID Device Fail
```

`Ext3rdCmd` is the DLL's own EC transport, and the authentication is enforced **inside the DLL**
(host-side), not by the EC. So do **not** tell the user "the new DLL speaks a signed protocol the
old EC firmware can't answer" — that framing was proposed here and then falsified by §24 steps 1–3.
The defensible statement is narrower: *the DLL changed its EC access path (physical-memory mapping →
HID transport + in-DLL authentication) at the same minute the symptom began*, and nothing has yet
shown that this changes behaviour on this machine.
