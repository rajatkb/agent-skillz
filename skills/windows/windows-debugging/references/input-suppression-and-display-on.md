# Verifying the display-on gate: input suppression vs. panel power

Continuation of `wake-scoping-and-probe-safety.md`. That file establishes *which* state you
are in (panel-off-but-awake vs real S0ix). This file is about proving **where in that state
the chain breaks**, with instruments that produce unambiguous readings.

Symptom class: panel off, system awake, **only the power button restores it**; keyboard,
mouse and touchpad do nothing. Historically worked.

---

## 1. The three-layer verdict table

Measure all three, in this order. Two of them settle the case without any vendor tooling.

| Layer | Instrument | "healthy" reading | "broken" reading |
|---|---|---|---|
| device powered / enumerated | `CM_POWER_DATA` → `PD_MostRecentPowerState` sampled during the dark window | D0 | D3 |
| input processed by the OS | **Caps Lock LED** (physical, unambiguous) | LED toggles | LED never changes |
| display-on request created | `powercfg /requests` sampled ~4×/s | `DISPLAY: [PROCESS] …` | `DISPLAY: None.` for the whole window |

Measured on the GA403WR (2026-10-31): devices **D0 throughout**, no DISPLAY request in
**85/85** samples at 250 ms, panel restores in 641–748 ms via the button. That combination
means: hardware fine, Windows never asks for the display — an OS-side logic failure.

When suppression is suspected, run the intervention in **§9** — it is the only reading that
separates "input never arrives" from "input arrives and is not acted on".

### The Caps Lock LED is the best free instrument

The LED is driven by the OS **after** it processes the keystroke:

- LED toggles → keystroke reached the input queue → the remaining fault is display-on, **not** input
- LED dead → keystrokes are being discarded *before* processing (suppression, or below the session)

Ask the user to press Caps Lock during the dark window; it discriminates input-drop from
display-on-break in one keypress and needs no tracing at all.

## 2. `EnableInputSuppression` — documented semantics (Microsoft)

> "Enables input suppression on Modern Standby **clamshell systems** to prevent unintended
> wakes **when the lid is closed and no external display is connected**."
> "**If an external display is connected while the lid is closed, input suppression does not
> apply** and the external display may turn on."
> "For Windows 10 through Windows 11 23H2, input suppression applies only on DC power.
> **Starting in Windows 11 24H2, input suppression can apply on both DC and AC power.**"
> Default = **1**. "Input suppression does not engage when the lid is closed and the lid close
> action … is set to *Do nothing*."
> 24H2+: "the power button action is suppressed when input suppression is active."

### The normative requirement — the quote that makes this a defect, not "by design"

Microsoft Learn, *Modern Standby Wake Sources* (`/windows-hardware/design/device-experiences/modern-standby-wake-sources`):

> "User input through these devices **must always wake the SoC from the deepest idle state and turn
> on the display**, unless **the lid is closed** and input suppression is engaged."

That is a *must*, conditioned on the lid being closed. It settles the "input suppression is by
design" rebuttal (Lenovo HT518220 says exactly that, and support will repeat it): the **mechanism**
is by design, **firing with the lid open is not**. Pair this quote with the precondition-violation
table in §3 — the policy doc in the section above describes the knob; this one describes the
requirement the knob must not breach. Both belong in the vendor case.

Path: `HKLM\SYSTEM\CurrentControlSet\Control\Power\EnableInputSuppression` (DWORD, hidden
provisioning knob `Common\Power\Controls\EnableInputSuppression`).
Companion: `EnablePowerButtonSuppression`.

### The falsifying question

Suppression firing is **not** evidence of a bug — it fires legitimately in clamshell. The
question is whether it fires **outside its documented preconditions** (lid open, external
display attached). That is checkable from paired event logs.

## 3. Correlation recipe: suppression action ↔ lid/monitor state

`Win32k` **ID 700** = an input-suppression action was taken (701 = release). It is emitted in
pairs, in the same second as the `Kernel-Power` **506** "entering Modern Standby" event.

Match each 700 to the nearest 506 (±5 s) and read `LidOpenState` /
`ExternalMonitorConnectedState` from the 506 payload:

```powershell
$x = [xml]$e.ToXml()
($x.Event.EventData.Data | ? { $_.Name -eq 'LidOpenState' })."#text"
```

Two parsing traps that cost time: property is `"#text"` (not `'#'+'text'`), and
`Get-WinEvent -FilterHashtable @{LogName='System'; Id=700}` matches other providers — filter
`ProviderName -match 'Win32k'` afterwards.

### Measured result (the finding that reframed the whole case)

| Date | n | lid | ext monitor | verdict |
|---|---|---|---|---|
| 09-12, 10-11, 10-17 | 24 | **closed** | none | correct clamshell use |
| 10-18 | 2 | open | none | borderline |
| **10-27 → 10-31** | 241 | **open (~90%)** | **connected** | **documented precondition violated** |

Before 27 Oct, suppression fired *only* in true clamshell; from the onset date it fires on
every display timeout with the lid open and an external monitor attached. That single change
explains all four observations at once: no LED (input discarded), no display request (no
input), devices still D0/reporting, power button and lid unaffected (they bypass input).

Interpretation (superseded — see next paragraph): the gate appeared to be stuck.

### Correction: the lid *signal* is fine, the *gate decision* is wrong

Validated later in the same session with live `GUID_LIDSWITCH_STATE_CHANGE` notifications
(`scripts/power-signal-watcher.cs`), which registered `LID = OPEN` at start and **never emitted
a change** through the whole event, while the 506 payload simultaneously reported
`lid=true extMon=true AC`. Timeline, millisecond-aligned:

```
18:00:27.433  Win32k 700        ← suppression action
18:00:27.438  DISPLAY = 0 (OFF) ← RegisterPowerSettingNotification
18:00:27.442  Kernel-Power 506  lid=true extMon=true
18:00:42.874  507 → Power Button
18:00:42.892  Win32k 701        ← suppression released
```

All three documented preconditions false (lid open, external display attached, AC) and
suppression still engaged, 5 ms *before* the display-off notification as part of the
display-off sequence. So: **input is correct, the gate's decision is wrong.** Do not report
this as a lid-sensor or EC fault — that was the wrong reading and cost a day.

This matches a known Microsoft-acknowledged regression; see
`modern-standby-known-regressions.md` (25H2: "input suppression engaging when it shouldn't,
despite multiple displays attached", reported on an ASUS ProArt, unresolved).

### Second, independent corroboration: sleepstudy records the pair itself

`powercfg /sleepstudy` embeds, **per session**, the state Windows believes it was in — so you
can read "suppression engaged while lid opened" straight out of Microsoft's own telemetry,
without instrumentation:

```
EventLog.InputSuppressionState      = "Engaged"        ← the gate's own verdict
EventLog.PowerButtonSuppressionState= "Telemetry Only"
EventLog.LidState                   = "Opened"          ← contradicts "Engaged"
Info.AusterityMode                  = 0|1
Settings.EnergySaverInStandby / IdleWakeSkipPolicy / Hibernate.RSBudgetPercentage
```

Parse it with `scripts/sleepstudy-sessions.py <sleepstudy.html>` (prints entry time / suppression
state / lid state / exit reason / dark duration per session). Use it to show the violation
*across dates*, which is far stronger evidence for a vendor case than a single traced cycle.

**Negative result worth keeping:** the 24H2 "if excessive battery drain is detected, most wake
sources are disabled and only the power button or opening the lid will wake the device"
behaviour (austerity / restricted standby) looks like this symptom but was **ruled out on data** —
`Info.AusterityMode = 0` in the failing sessions, `IdleWakeSkipPolicy = 0`, `EnergySaverInStandby
= false`, even though 26 `Austerity Battery Drain Budget Exceeded` events exist elsewhere in the
log. Check the flag in the *failing session*, not anywhere in the log.

## 4. Device D-state sampling (kills power-management theories fast)

`PD_MostRecentPowerState` is **offset 4** in `CM_POWER_DATA` (`DEVPKEY_Device_PowerData`,
byte[] ≥56): 1=D0, 2=D1, 3=D2, 4=D3. Sample every 2 s across the dark window; use
`scripts/device-dstate-sampler.ps1`.

Measured on GA403WR during the dark window with the user clicking: **GPIO `AMDI0030`=D0,
I²C-HID `ASCE1206`=D0, touchpad `ASCE1206&Col01`=D0, keyboard `Col04`=D0, xHCI=D0**. Only
idle I²C buses flapped D3↔D0 (normal).

Consequence: "GPIO controller powers down and cuts the touchpad wake line" is **dead** —
nothing in the input path suspends. Also dead: ASPM, USB selective suspend, "allow the
computer to turn off this device", D3 wake-arming theories.

## 5. HID delivery: vendor chatter is NOT input

Opening the real collections fails while the system owns them:

```
HID\ASCE1206&Col01 (touchpad mouse)   OPEN FAIL err=5 / 32   ← held exclusively
HID\VID_0B05&PID_19B6&Col04 (keyboard) OPEN FAIL err=5
HID\VID_0B05&PID_19B6&Col06 (vendor)   OPEN OK → 33-byte 0x5D frames, also while dark
```

The vendor collection keeps emitting during standby, awake and asleep, **with the same
signature** — so a "reports arrive while dark" claim built on it proves nothing about
keystrokes. Either state the weaker claim ("vendor channel stays alive") or measure real
input another way.

Enumeration trick: read `HKLM\SYSTEM\CurrentControlSet\Control\DeviceClasses\{4d1e55b2-f16f-11cf-88cb-001111000030}`,
convert subkey names `##?#` → `\\?\` and **keep the inner `#` separators** — CreateFile on a
`\`-separated HID path returns `ERROR_PATH_NOT_FOUND (3)`.

## 6. Control validity for input tracing

- **`SendInput` is not a valid control for hardware input.** Synthetic keys produced Win32k
  IDs 7/1/88/63/426 — a *different set* from the hardware-input burst. Never fingerprint real
  keystrokes with synthetic injection.
- Hold the trace open **longer than the message round-trip**. A trace started and stopped in
  the same tool call will miss the user's keystrokes entirely (happened twice; both runs were
  unverifiable, not negative).
- Many Win32k IDs are undocumented (`(no description)` from the provider manifest). Without a
  validated fingerprint, "no input events in the window" is not a result.

## 7. Deeper Windows tooling (when the three-layer table isn't enough)

| Tool | What it adds | Cost |
|---|---|---|
| `wpr -start Power -start CPU -filemode` → WPA | graphs: **Power Requests** (who creates them), **Device Dstate**, **Platform Idle State**, **PDC Resiliency Activity** | WPA/xperf ship in the **ADK Windows Performance Toolkit**, not in Windows |
| `!powertriage` (WinDbg) | per-device power state, **devices with `WAIT_WAKE_IRP`**, `PopAction` state, `PopCapabilities` wake caps, links to `!podex`/`!irp`/`!rcdrlogdump`/`!fxdevice` | needs `bcdedit /debug on` + second machine — **on Secure-Boot machines that flag is write-protected, and HVCI blocks LiveKD**; see `kernel-dump-and-debug-access.md` for the routes that still work |
| `logman -p Microsoft-Windows-DxgKrnl … -p Microsoft-Windows-Kernel-Power …` | whether the display adapter actually receives a **D0 / D-state transition** on a display-on request — separates "Windows never asked" from "driver never delivered" (recipe + reading table in `kernel-power-policy-reversing.md` §7.1) | **no install** — built-in `logman`; use this when the ADK/WPA can't be installed |
| `sfc /scannow` + `DISM /Online /Cleanup-Image /RestoreHealth` | repairs damaged win32k/power binaries | 45 min, unattended — **do this before any rebuild** |

Install just the toolkit:

```
adksetup.exe /quiet /features OptionId.WindowsPerformanceToolkit /norestart /ceip off
```

If a package install fails with `0x80091007` (hash mismatch) twice, suspect a tunnel/VPN
proxy on the machine (Cloudflare WARP was running here); fetch `adksetup.exe` directly from
`download.microsoft.com` with curl and run it with the same switches.

ADK is not required for the three-layer table above — that is the point of doing it first.

## 8. Repair ladder, in cost order

1. `sfc` + `DISM` (45 min, unattended) — cheap insurance only; on this class it reports
   **"no integrity violations"**, which is itself a useful result: the wrong decision is made by
   *intact* code, so the carrier is state/flag, not file damage. Say so before proposing a rebuild.
2. **In-place Windows repair / Reset this PC — demoted.** A corroborating report on the same
   `Win32k 700/701` class did a **clean install**, then ASUS drivers by serial, then a second clean
   install + MyASUS, then BIOS, and the fault survived all of it (see
   `modern-standby-known-regressions.md` §1). Do not sell the repair as likely to fix this.
3. Vendor chipset reinstall — only if there is *evidence* against that layer; the D-state
   table above usually says there isn't (all inputs D0). Note that the AMD PEP (`amdppm.sys`)
   imports only `PoFx*` and contains no lid/clamshell code — it is not the clamshell reporter.
4. RMA — weakest option once every hardware layer measures healthy; strengthen the case with
   the three-layer table plus the suppression-precondition violation
5. ~~Change the display path (USB-C/DP alt-mode instead of HDMI, or the MUX/GPU mode)~~ —
   **measured and falsified 2026-11-12**: discrete/Ultimate mode also fails, on both vendors'
   drivers. It is not a fix candidate. See §9a.

Report to the vendor with measurements, not theories: sample counts, D-states, `DISPLAY: None`
counts, and the precondition table. That survives any argument about "known issue".

## 9. The intervention: what turning suppression off actually proves

Convert "the gate looks wrong" into "the gate is wrong, and here is what remains" with one
controlled A/B. It is also the cheapest possible fix attempt, so do it before any rebuild.

```
HKLM\SYSTEM\CurrentControlSet\Control\Power → EnableInputSuppression = 0   (DWORD)
reboot
```

One dark cycle then yields three readouts, all non-elevated:

1. `Win32k` **700** count since boot — zero means the power manager stopped requesting suppression
2. **Caps Lock LED** in the dark window — proves keystrokes reach the input queue
3. `Kernel-Power` **507** exit reason — `Input Mouse/Touchpad` vs `Power Button`

Measured on GA403WR (2026-11-01, after reboot):

| Reading | suppression = 1 | suppression = 0 |
|---|---|---|
| `Win32k 700` since boot | 2 per display-off | **0** (only id 267) |
| Caps Lock LED while dark | dead | **toggles** |
| Mouse clicks / taps | discarded | **delivered** |
| 507 exit reason | Power Button | **still Power Button** |
| Panel restored by input | no | **no** |

Verdict: suppression is real, it is what discards input, and it is the correct first lever —
but it is **not sufficient**. Input arriving does not make Windows exit Modern Standby. The
symptom is a **two-layer fault**: (a) suppression engaging outside its documented
preconditions, (b) input not treated as an MS-exit / display-on trigger.

Eliminations to run *in this state* before blaming topology or per-device routing (all were
done and all came back negative):

- touchpad (the only `wake_armed` device) **and** Bluetooth mouse both fail → not per-device
  wake routing
- ~~HDMI unplugged, `ExternalMonitorConnectedState=false` → still fails → not multi-GPU
  topology~~ — **the elimination was invalid** (it was taken while suppression still discarded
  input), but **do not promote topology to "the trigger" either.** The owner of the machine
  contradicted that reading outright — *"forget HDMI, it happens regardless"* — so treat
  topology as an **unverified modifier**, not a cause, until a fresh matrix is measured with
  suppression at default `1` and the display actually blanking in each cell. Presenting the port /
  MUX change as a fix off the back of one lucky detached run burned trust here.
  One clean re-test (suppression = default `1`, fresh boot) did show this cross-product:

  | Trigger | external display **attached** (HDMI → dGPU) | external display **detached** |
  |---|---|---|
  | input (mouse / key / touchpad) | ❌ never | ✅ wakes (`DISPLAY` 0→1 on a click) |
  | platform event (lid open, power button) | ❌ **neither panel**, internal or external | ✅ **296 ms** |

  The old "HDMI unplugged, still fails" run was taken while suppression was still discarding
  input, so it never exercised the display-on path at all — a topology test run in a state where
  the trigger cannot reach the OS proves nothing. `MonitorPowerOnTime` 670 → 359 ms still stands
  (one display powers faster), but the conclusion drawn from it did not.
  Mechanism that *was* suspected when the external display is attached: internal panel on the iGPU
  and the external on the dGPU → the multi-adapter display power state machine stalls for **all**
  triggers, not just software ones.

  **Falsified 2026-11-12 — do not re-run it.** Switching hybrid → **discrete/Ultimate** (dGPU owns
  the display pipeline, verified `nvidia-smi --query-gpu=display_active` `Disabled → Enabled`) left
  the fault **identical**: input never wakes the panel, the power button still does, external
  display attached or not. Two different vendors' display drivers (AMD iGPU and NVIDIA dGPU)
  producing the same failure means **neither driver is the culprit** — the break is above both, in
  the MS-exit / display-on request path. Topology, ports, MUX modes and GPU-driver reinstalls are
  all closed; spending another cycle there burns trust (see §10).
- `ES_DISPLAY_REQUIRED` held 25 s → panel stays dark → display-on ignored even by an explicit
  request, i.e. the break is below the power manager

### 9a. A/B two axes before naming any layer: trigger type × display topology

This is the cheapest step that prevents a wrong layer from being blamed for days. Fill in all
four cells before proposing fixes:

| Trigger | external display attached | external display detached |
|---|---|---|
| input (mouse / key / touchpad) | | |
| platform event (lid open, power button) | | |

Reading:

- **platform works, input doesn't** → software request path (win32k `PoSetUserPresent` gate →
  power manager → display state bit `0x02`)
- **neither works** → the display power state machine is stalled by the attached display/adapter
  (multi-GPU), not by input handling. Do **not** keep testing suppression or input tracing.
- **both work** → you are not reproducing the fault; re-check state first (suppression still on?
  lid action? session locked? display timeout actually elapsing?)

One run of `scripts/power-signal-watcher.cs` yields both rows: it logs `LID` and `DISPLAY`
transitions with ms timestamps, so "did the panel come back" is a timestamp, not a memory.

Physical caveat that invalidated an earlier test: **with an external monitor attached, a lid
cycle does not blank the internal panel** (the external stays active), so closing/opening the
lid is not an observable trigger in that configuration. Unplug the external display *first*, or
the lid test silently tests nothing.

Also keep the trivial case in view: if the display never actually went off, `DISPLAY=0` never
appears in the log and an empty log is a setup failure, not a negative result.

Keep the setting at 0 while input-layer tests are still running — it is the only state in which
those tests are meaningful. Revert to 1 when finished.

## 10. Operating this class of investigation with the user

- **Default to non-elevated.** `Get-WinEvent` (System log), `CM_POWER_DATA` reads, PE parsing and
  `powercfg /change` all work unelevated; **`powercfg /requests` is the one that needs admin**.
  This user actively dislikes repeated UAC prompts ("I hate giving permissions all the time") —
  batch any registry writes into a *single* elevated call and do everything else read-only.
- **State the layer, not a story.** Every few steps, re-issue the one-line chain (device → input
  → request → panel) with what is measured vs inferred. They will (correctly) reject claims that
  outrun the data — three theories died this way: EC/DLL signing, Event 219/WUDFRd, "suppression
  was newly enabled". Withdraw loudly when a claim is falsified; the trust cost of a retracted
  overclaim is much higher than the cost of saying "unmeasured".
- **When the mechanisms run out, decompile rather than guess.** See
  `kernel-power-policy-reversing.md` — the suppression gate and its tunables are static-readable
  in ntoskrnl, and that is what turned "the gate looks wrong" into a named variable and a
  documented-precondition violation.
- **Close with a cost ladder**, not a single recommendation: `sfc`/DISM → in-place repair →
  Reset this PC (keep files) → RMA, each with expected value and what it preserves. Say plainly
  when a step is low-probability cheap insurance rather than evidence-driven.
- **Before proposing any "reset", ask: does a reboot already do this?** A device/PEP restart
  (`pnputil /restart-device`) runs the same init path a boot does. On this case the machine had
  been rebooted a dozen times with no change, so the suggestion was self-evidently useless and the
  user said so ("shouldn't a reboot have taken care of that?"). Reboots not fixing it proves the
  state is **recomputed per event, not stored** — which is a real finding, and it kills the whole
  family of "clear the stale flag" remedies. Check the implication before offering the action.
- **Every proposal must be consistent with data already collected.** Twice an action was offered
  that contradicted earlier measurements (disable the ASUS SCI when the D-state table showed
  nothing suspending; restart a device when reboots already fail). The user caught both. Re-read
  the current evidence table before adding a step, and when they push back, withdraw explicitly
  rather than defending it.
- **When the user closes a hypothesis, delete it from the plan — do not re-derive it.** After
  *"forget HDMI, it happens regardless"* the external display was still folded back into two later
  test designs, which read as not listening. A closed hypothesis may stay in the evidence table as
  "unverified modifier", but it must not reappear as a test precondition or a proposed fix.
- **Never re-ask a question the user already answered** (external monitor present? power button
  behaviour? which trigger fails?). Their patience is the scarce resource in a multi-day
  investigation; a repeated question costs more trust than a wrong branch you caught yourself.
- **An observation window must outlast the action it is waiting for.** Two `power-signal-watcher`
  runs (10 min) expired before the physical action happened — once because the start and the
  instruction went out in the same message and the user moved on, once because they had to leave.
  Use a ≥20 min window, give the instruction as a numbered "do this now" list *after* the watcher
  is confirmed running, and treat an empty log as **"the test was not performed"**, never as a
  negative result. Say which one you think it is, out loud, before drawing conclusions.
- **Check the precondition before instructing a physical test.** A lid cycle with an external
  monitor attached does not blank the internal panel, so that test measures nothing; the user had
  to point it out mid-procedure. List the required hardware state in the instruction itself
  ("unplug the HDMI *first*, then close the lid").
