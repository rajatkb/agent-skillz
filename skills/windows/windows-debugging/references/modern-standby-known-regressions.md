# Modern Standby wake regressions — known causes, how to test each

Companion to `input-suppression-and-display-on.md`. That file proves *where* the chain breaks;
this file is the "is this a known Windows bug, and which one?" checklist. Read both before
proposing any rebuild or RMA on a "screen off, only power button wakes it" complaint.

Symptom class: panel off (still awake, or in real S0ix), keyboard/mouse/touchpad produce
nothing — sometimes not even a Caps Lock LED change — and only the power button or lid restores
the display. Worked previously. No hardware fault measurable.

---

## 1. Input suppression engaging outside its documented preconditions (25H2 era) — CONFIRMED KNOWN

Microsoft's spec (`EnableInputSuppression`) says suppression must **not** engage when:

1. an external display is connected, or
2. the lid-close action is set to *Do nothing* for the active power source,
3. (pre-24H2) the system is on AC.

24H2+ additionally suppresses the **power button** while suppression is active, and extends
suppression to AC power.

**Reported case, Microsoft Q&A (March 2026, ASUS ProArt Studiobook 16):**

> "After the 25H2 update, external bluetooth keyboard and mouse activity no longer wake the
> device… It worked correctly prior to the update."
> "Beginning with 25H2, it appears that **input suppression is engaging when it shouldn't,
> despite multiple displays being attached** … lid close action is set to *Do nothing*. There
> have been no BIOS changes, only the upgrade to 25H2."

A Microsoft moderator confirmed the device met both spec conditions where suppression must not
engage, then offered only workarounds (`powercfg -h off`, longer timeouts, use the power
button) — **no fix, thread unresolved**. URL:
`learn.microsoft.com/en-us/answers/questions/5819636/after-the-25h2-update-external-bluetooth-keyboard`

**How to test on any machine**

```powershell
# 1. Is suppression firing at all, and when? (700=engage, 701=release)
Get-WinEvent -FilterHashtable @{LogName='System'; Id=700} |
  Where-Object ProviderName -match 'Win32k' | Sort-Object TimeCreated

# 2. Correlate each 700 with the 506 payload (see input-suppression-and-display-on.md §3)
#    lid=true + extMon=true  =>  documented precondition violated
```

A machine where 700 fires *only* with `lid=false, extMon=false` is behaving correctly — that is
legitimate clamshell suppression and is **not** a bug. The regression signature is 700 firing on
every display timeout with the lid open and a monitor attached.

**Workarounds to offer (in this order)**

1. `HKLM\SYSTEM\CurrentControlSet\Control\Power\EnableInputSuppression = 0` + reboot — the
   documented switch; ask the user to press **Caps Lock** in the dark window as the readout (LED
   toggles ⇒ input restored).
2. Lid-close action = *Do nothing* (per spec, disengages suppression):
   `powercfg /setacvalueindex SCHEME_CURRENT 4f971e89-eebd-4455-a8de-9e59040e7347 5ca83367-6e45-459f-a27b-476b1d01c936 0`
   (same for `/setdcvalueindex`, then `/setactive SCHEME_CURRENT`).
3. Keep the panel awake (`powercfg /change monitor-timeout-ac 0`) — crude, usable.
4. Feedback Hub → "Power and battery", citing the Q&A thread and your 700↔506 timestamps.

**Do not RMA on this.** If the three-layer table shows devices D0, HID traffic alive and panel
power-on in <1 s via the button, the hardware is exonerated.

### Corroborating reports (same `INPUT_SUPPRESS_REQUEST` event, same vendor family)

| Source | Hardware | Detail |
|---|---|---|
| MS Q&A 2157477 (Feb 2025) | ASUS FX707VI | *"RDP fails after the interval provided for the screen to turn off… input is inhibited by the power management service"*; setting the screen-off timer to 1 min reproduces it immediately. Microsoft later **acknowledged this as a bug** in the RDP scenario and fixed it in a preview release |
| ROG Forum 1158797 | ASUS TUF F16 FX608JHR | quotes the identical `Win32k 700` / `701` pair as the only correlated events |
| MS Q&A 5819636 (Mar 2026) | ASUS ProArt 16 | suppression engaging with external displays + lid action *Do nothing*, unresolved |

**The TUF thread is the important one for planning:** that user tried, in order — **clean Windows
install**, ASUS drivers by serial, a second clean install + MyASUS drivers, BIOS update, Driver
Booster — and the 700/701 pair persisted through all of it. Treat "clean install proves it's
hardware" as false for this class, and **demote the in-place repair / Reset this PC** accordingly:
reinstalling Windows does not clear it. Spend the effort on the vendor case instead.

### Third-party "clamshell" toggles — read their source before blaming them

Tools that advertise a clamshell mode look like prime suspects and usually are not. G-Helper's
(`app/Helpers/ClamshellModeControl.cs`) does exactly one thing:

```csharp
PowerNative.SetLidAction(0, true);   // lid-close action := 0 ("Do nothing") while AC + ext display
```

No EC writes, no ACPI calls, no clamshell flag — and the fault persisted with the app fully
closed. Reading the source took two minutes and removed a whole hypothesis; do that instead of
disabling the tool. `raw.githubusercontent.com/seerge/g-helper/main/<path>` gets the file when the
docs site is behind a bot check.

## 2. Austerity mode (24H2+) — different mechanism, easy to confuse

> "Starting with Windows 11 24H2, **if excessive battery drain is detected in Modern Standby,
> most wake sources are disabled and only the power button or opening the lid will wake the
> device**." — Microsoft Q&A 5833568

Superficially identical symptom (button/lid only). Distinguish it on data:

| | Input suppression bug | Austerity mode |
|---|---|---|
| Trigger | display timeout, every time | standby power budget exceeded |
| Event-log tell | `Win32k 700` at display-off | `507/506 … Reason: Austerity Battery Drain Budget Exceeded` / `Restricted Standby Battery Drain Budget Exceeded` |
| Per-session flag | not represented | sleepstudy JSON `"Key":"Info.AusterityMode","Value":1` |
| Recovery | disable the setting | stop the drain (often ends in hibernate/shutdown) |

Check the per-session flag before blaming austerity — in the 27–31 Oct case the sessions that
failed had `Info.AusterityMode = 0`, and the austerity events were on unrelated battery sessions.

```python
# sleepstudy HTML: per-session austerity flag + exit reason
import re
s = open('spr.html', encoding='utf-8', errors='ignore').read()
for m in re.finditer(r'"Key":"Info.AusterityMode","Value":(\d)', s):
    seg = s[max(0, m.start()-300000):m.start()]
    ts = re.findall(r'"EntryTimestampLocal":"([^"]+)"', seg)[-1]
    ex = re.findall(r'"ExitReason":"([^"]*)"', seg)[-1]
    print(ts, ex, "austerity=" + m.group(1))
```

## 3. Validate the lid signal before blaming the lid path

`GUID_LIDSWITCH_STATE_CHANGE` (`ba3e0f4d-b817-4094-a2d1-d56379e6a0f3`) via
`RegisterPowerSettingNotification` gives the **live** lid state Windows receives; 0=closed,
1=open. Also register:

| GUID | Meaning |
|---|---|
| `6fe69556-704a-47a0-8f24-c28d936fda47` | console display state (0=off, 1=on, 2=dim) |
| `5d3e9a59-e9d5-4b00-a6bd-ff34ff516548` | AC/DC power source |
| `2b84c20e-ad23-4ddf-93db-05ffbd7efca5` | session display status |

**A static "no change" reading proves nothing — you must physically move the lid.** The log is
only meaningful across a real transition. Measured on the GA403WR (2026-11-01), close/open once:

```
23:21:03.677  LID = 1 (OPEN)     ← registration snapshot
23:21:17.618  LID = 0 (CLOSED)   ← user closed the lid
23:21:25.785  LID = 1 (OPEN)     ← user opened it
```

Sub-second delivery, correct polarity both ways ⇒ the lid path is **healthy**, and any
suppression while the lid is open is a **gate decision** bug — do not chase EC/ACPI lid
signalling. Ready-made probe: `scripts/power-signal-watcher.cs`.

Two ways this test goes wrong (both happened):

- An empty log was read as "signal healthy" when the user simply had **not moved the lid** — the
  watcher had only recorded its startup value. Never infer signal health from absence of events.
- The watcher was started and the "close the lid" instruction given in the *same* message; by the
  time the user acted the window had expired, producing an empty log and a justifiably annoyed
  user. Start the watcher, print its live state, **then** wait for the user to say they are ready
  before giving the go-ahead. Use a ≥10 min window and ask them to report when they acted.

## 4. "Which component changed?" — date the binaries, don't guess

Enablement packages (e.g. 26H2) flip **feature flags**; they do not replace system binaries. So
"uninstalled the feature update and the bug persisted" does *not* clear the update's side
effects, and a binary diff may legitimately show nothing.

```powershell
Get-ChildItem C:\Windows\System32\win32k*.sys, win32kfull.sys, win32u.dll, powrprof.dll, InputHost.dll -EA SilentlyContinue |
  Select-Object Name, @{n='Ver';e={$_.VersionInfo.FileVersion}},
                @{n='Modified';e={$_.LastWriteTime.ToString('yyyy-MM-dd HH:mm')}} |
  Format-Table -Auto
```

Measured example: `win32k*.sys` were `10.0.26100.9818`, dated **30 Oct** (preview LCU) — i.e.
*not* touched on the 27 Oct regression day, which ruled out a Win32k binary change and pointed at
a flag/servicing-side change instead. Always state the binary version+date in the report; it
pre-empts "just reinstall the driver" advice.

## 5. Report skeleton that survives vendor pushback

```
OS build / UBR:            26200.9711 → 26300.9711 (enablement, 27 Oct 04:46:51)
Onset:                     first failure 04:46:51.891
Before:                    24 × Input Mouse, 2 × Touchpad, 1 × Keyboard standby exits
After:                     97+ × Power Button, 0 × input
Device layer:              D0 throughout dark window (GPIO/I2C-HID/touchpad/kbd/xHCI)
Input processing:          Caps Lock LED never toggles  →  input discarded pre-session
Display requests:          DISPLAY: None. on 85/85 samples @250 ms
Panel:                     restores in 641–748 ms via power button
Suppression actions:       Win32k 700 at every display-off, lid=true extMon=true AC
                           (spec: must not engage) — matches MS Q&A 5819636
Ruled out:                 26H2 build, BIOS, PD firmware, GPU driver, SCI package versions,
                           EC drain, ASPM, USB selective suspend, wake_armed, Event 219/WUDFRd
                           (present since 6 Sep while wake worked), austerity mode (=0)
```

Mention hypotheses separately from measurements. In this session three plausible theories were
withdrawn after measurement (signed EC protocol, GPIO D3, stuck lid signal); saying so explicitly
is what kept the conclusion credible.
