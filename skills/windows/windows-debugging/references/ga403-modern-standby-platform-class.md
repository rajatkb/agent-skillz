# GA403 / RTX 50-series laptop — Modern Standby *platform class* (Oct 2026)

Why this file exists: a full single-variable elimination sequence on a GA403WR turned up **negative on every
software lever**. The remaining explanation is platform-level (S0ix + dGPU power sequencing, i.e. BIOS/EC +
GPU driver), and vendor threads document it as a known class. This file holds the sources and the machine
evidence so a future session does not re-derive them or, worse, re-propose S3.

## Machine fingerprint

- ASUS ROG Zephyrus **GA403WR**, Ryzen AI 9 HX 370, RTX 5070 Ti Laptop, **BIOS GA403WR.309** (17 Sep 2025).
- Internal OLED 2880×1800@120 on the **AMD 890M** iGPU; external BenQ 1080p on the **dGPU via HDMI**.
- `powercfg /a`: `Standby (S0 Low Power Idle)` only. S3 reports *"The system firmware does not support this
  standby state. This standby state is disabled when S0 low power idle is supported. The current Device Guard
  configuration has disabled this standby state."* → **S0ix-only box, no legacy fallback.**

## Before/after evidence (the part that makes it a regression, not a preference)

| Metric | Before 27 Oct 04:46 | After |
|---|---|---|
| sleepstudy exit reasons | 20 sessions Oct 20–26: `Input Mouse` ×18, `Input Touchpad` ×2, `Input Keyboard` ×1, **0 Power Button** | every session `Power Button` |
| `Win32k 700` per day | 20 / 4 / 20 / 8 / 4 (12, 20 Sep; 11, 17, 18 Oct) — all on hibernate-style transitions | **90** on 27 Oct, first at `04:46:51.891` |
| session state | — | `SleepEntered=false`, `DripsResidencyInUs=0`, `ScreenOffDuration == ActiveResidency` (panel dark, **machine fully active**) |
| `MonitorPowerOnTime` | — | 0.62–1.1 s → display path healthy *when the OS decides to wake* |
| display driver resets (4101/4102) | none | none |

Cutover coincides with a single reboot: ASUS SCI `asussci2` 3.1.70.0 → **3.1.72.0** staged 04:45:22, six ASUS
services flipped to auto 04:45:23, OS packages (26H2 + KB5121794) Installed 04:46:51.

## Eliminated by experiment (do not re-run these)

| Lever | Test | Result |
|---|---|---|
| Windows 26H2 | enablement package uninstalled → 25H2 / 26200.9711, `C:\Windows.old` absent | still broken |
| ASUS SCI driver | rolled back 3.1.72.0 → 3.1.70.0 (`oem76.inf` → `oem68.inf`), reboot | still broken |
| G-Helper (EC writes, clamshell mode) | quit entirely | still broken |
| HID "allow the computer to turn off this device" | `MSPower_DeviceEnable=False` on 4 input devices + reboot | still broken (reverted) |
| `EnableInputSuppression` | `0` + reboot | `Win32k 700` went to zero for the boot, session **still** exited `Power Button`, and the first-seconds wake got **worse** → reverted to `1` |
| External monitor as trigger | monitor unplugged, restart, failure at the login screen with no session at all | still broken → monitor is a *localiser*, not the cause |

Interpretation rule: after five or six clean negatives, the fault is **below** every configurable layer. Stop
proposing registry values.

## Vendor corroboration (2026)

1. **NVIDIA GeForce Forums — "Report: Widespread, Reproducible Crash on RTX 50-Series Laptop GPUs During MUX
   Switch"** — <https://www.nvidia.com/en-us/geforce/forums/geforce-laptops/6/586993/report-widespread-reproducible-crash-on-rtx-50-ser/>
   Crashes hang around **Connected Standby and MUX/power-state transitions**; faulting module `nvlddmkm.sys`;
   bugchecks `0x113 VIDEO_DXGKRNL_FATAL_ERROR` and `0x133 DPC_WATCHDOG_VIOLATION`. Only user-found mitigation:
   force legacy S3 via the **`PlatformAoAcOverride`** key — quoted as *"prevents the crash but is not a solution,
   breaks instant-resume functionality, and is not supported on all BIOS configurations."* The thread formally
   asks ASUS for *"a BIOS update for the GA403 (G14) and GU605 (G16) 2025 platforms that correctly implements
   S3 sleep support as a fallback"*. Cross-links:
   - ROG forum **1143854** — "Recurring BSOD 0x00000113 VIDEO_DXGKRNL_FATAL_ERROR — ROG Zephyrus G14 **GA403WR**"
   - GU605CW "Modern Standby freeze/crash"; G614FR "crash on wake from sleep (Event 41 / BugCheck 0x113)"
2. **ROG forum 1043536** — "2024 G14 Trouble waking/turning on screen after sleep": *"when I open the lid or press
   the power button to wake it, the keyboard will light up a few times but the screen doesn't turn on."*
3. **NVIDIA open-gpu-kernel-modules issue #1415** (2026-10-04) — GA403WW on **BIOS 310**: the dGPU *"randomly
   drops off the PCIe bus"* in Hybrid mode (`pciehp: Link Down / Card not present`, later Xid 79); only a full
   power-off recovers. Same platform, same class of dGPU link fragility.
4. **ntd252/windows-sleep-fix-g14** — GA403WR-specific `Kernel-PnP 219 \Driver\WUDFRd failed to load` on
   `HID\VID_0B05&PID_19B6&Col03`; the power-management fix did **not** restore wake here.

## ⚠️ Hard constraint — S3 is off-limits on this machine

User, verbatim: *"Dont do that I know s3 sleep state is not supported on this device and it can break other
things. Its risky !"* — so **never propose `PlatformAoAcOverride=0` or any S3-enablement path here**, even
though it is the community workaround and even though `powercfg /a` shows S3 unavailable anyway. Record it as
out of scope and move on.

## Feature-flag state on this machine (measured 2026-11-23, build 26300.9974)

Named via the staging catalogs + the `key = h(id)` transform (see `windows-feature-staging-ids.md`).
This is the layer that sits **below** every registry value in the elimination table above, so
"stop proposing registry values" does not cover it — the state can change with **no registry write at all**.

| Feature | raw ID | registry key | state on this PC |
|---|---|---|---|
| `Feature_AggressiveInputSuppression` | 43507710 | 4258386061 | **no override → build default** |
| `Feature_PowerButtonSuppression` | 20297339 | 4144141450 | **no override → build default** |
| `Feature_PEP` | 62753472 | 2172355727 | **1 = explicitly disabled** |
| `Feature_Sx_PEP_Notification_Synchronization` | *(not in any catalog)* | — | ntoskrnl private descriptor; **not overridable by ID** |
| `Feature_NXTPowerTransitionWatcherModernStandbyExitInitiatedFix` | 61183994 | 4114723983 | 2 = enabled |
| `Feature_Containment_DisallowWakesOnDevicesThatNeverSleep` | 61231257 | 852472463 | 1 = disabled |
| `Feature_DisableRecalcOverMonitorSleep` | 61798161 | 595698318 | 1 = disabled |

Reading: the two suppression flags have **no entry**, so their effective state is whatever the 26H2
build declares by default — the only mechanism that can change behaviour on 27 Oct while leaving the
registry, the binaries and the drivers byte-identical. Public per-build dumps show that default was
**0 (off)** in `26100.1` and `26200.5001`; whether 26H2 flipped it to 1 is the open question, and it
is settled by *adding* an explicit disable (priority 0, `EnabledState=1`) and re-running the WNF
probe — not by diffing the registry, which cannot show a default change.

Do not confuse `Feature_PEP` with `Feature_Sx_PEP_Notification_Synchronization`: different flags,
only the first has a catalog entry, and prefix matching on `pep` picks the wrong one.

## Remaining ladder (cheapest → invasive)

1. **Mitigate — the dead state is only entered on display timeout.** `powercfg /change monitor-timeout-ac 0`
   (never) and `powercfg /change monitor-timeout-dc 15`. Reversible with the same command. No risk to hardware.
2. **Firmware** — BIOS **310** for GA403WR (installed: 309). Vendor was explicitly asked for an S3-fallback BIOS,
   and 310 is already shipping on sibling GA403 variants (GA403WW = 310, 2025-11-21). User decision; not on battery.
3. **Escalate** — ASUS support case citing ROG **1143854** + the NVIDIA MUX/S0 thread, plus the sleepstudy
   before/after table above ("21 clean `Input Mouse` exits through 26 Oct; 10-for-10 `Power Button` from
   04:46:51; zero DRIPS residency throughout").
4. Nothing else. No further Windows-side experiments on this machine.

## Access notes for these sources

- **ASUS ROG forum + Reddit**: Cloudflare ("Just a moment") on direct curl; **Wayback needs JS** so the
  `id_`/raw variants also fail; search-engine snippets of the thread carry enough to cite.
- **NVIDIA forums**: JS-only shell for curl. Use `browser_navigate` + `browser_console`
  (`document.body.innerText`, then slice around `indexOf('GA403')`) — that is how the quotes above were extracted.
- **Authoritative doc/Q&A search**: `https://learn.microsoft.com/api/search?search=<terms>&locale=en-us` .
  **Issues**: `https://api.github.com/search/issues?q=repo:<owner>/<repo>+<terms>`.

## Machine-readable phase evidence (`powercfg /systempowerreport`, Oct 2026)

`powercfg /systemsleepdiagnostics` is deprecated and writes nothing — it tells you to run
`powercfg /systempowerreport`. On this machine that report's blocker tree for **every** screen-off session was:

```text
"No CS Phase"   ActiveTimePercent 99   ActivityLevel 3
  ├─ System Idle            99%
  ├─ Power Requests          0%   (MoUsoCoreWorke / USO Worker at 0%)
  └─ PDC Transition Worker   0%
```

i.e. **99% of the session is spent with no Connected Standby phase** — the box is idle-but-fully-active, never
transitioning. That is the quotable one-liner for a vendor case, and it is consistent with the sleepstudy fields
(`SleepEntered=false`, `DripsResidencyInUs=0`, `ScreenOffDuration == ActiveResidency`).

Parsing note: the embedded JSON is malformed for `json.loads` (bracket-matching dies mid-file) — regex
`"Name":"No CS Phase"` and the per-session `"Blockers":[ … ]` roots instead.

**Falsified indicator — the keyboard-backlight sleep blink.** A missing blink was reported by the user and read as
"the EC never completes the entry handshake". They then checked and the blink is **normal**, so that inference is
dead: on this machine the blink is not a proxy for Connected-Standby entry. Do not put it in a report as a
finding; at most ask, then rely on the power report.

## Cleanup pitfall (from the same session)

A killed `tracerpt` keeps the output `.evtx` open — the file kept growing to **5.3 GB** after the job was
killed and `rm` silently failed on the lock. `Get-Process tracerpt | Stop-Process -Force`, wait ~2 s, then
delete. Multi-profile WPR filemode is a 60-second-question trap (see Step 5c in SKILL.md).
