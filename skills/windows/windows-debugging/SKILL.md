---
name: windows-debugging
description: Windows debugging knowledge base — esoteric bugs and proven fixes. Chapters — (1) RTSS overlay blocks D3D11 Present, (2) 25H2 DWM/MPO corruption (virtual displays), (3) VRAM under-report, GPU routing, (4) hidden settings (Xbox FSE), (5) USB-C display failure on ROG GA403, (6) wrong-GPU apps, (7) stale WSL drvfs, (8) Kernel-Power 41 forensics, (9) DLSS 0xC0000005, (10) wake-from-standby + Modern Standby forensics (power-button-only wake, input-suppression gate, sleepstudy, scoping+caps, kernel-dump access under Secure Boot/HVCI — references/+scripts/ per topic (kernel-dump access, build diffing, symbols, PEP attribution, feature-ID map, decision-field mining, wake-bug discipline, DriverStore dating, pep-presence-chain; scripts incl. feature-state-query.cs, wnf-state-probe.cs, feature-id-decode.py, wake-armed-audit.ps1, device-form gate). Load for stutter, DWM/MPO flicker, wrong VRAM, USB-C failures, wrong-GPU apps, dead /mnt/<drive>, shutdowns, power-button wake, handheld/DeviceForm misclassification.
---

# Windows Debugging

Umbrella skill for esoteric Windows bugs and their proven fixes. Each chapter is a self-contained playbook. Add new chapters as they're solved.

### How to report an investigation (user preference, Sept 2026)

**TL;DR first.** Open with a short "the problem in short" block — 3–5 lines: which layer conflicts with which, the single smoking-gun line quoted from a log, the one-line verdict — and only THEN the evidence, then the options. After receiving a full evidence report this user replied *"can you summarise the problem first?"*: the content was right, the ordering was wrong. Close with the proposed decisive next step and **wait** for go-ahead — these investigations stay read-only (file reads + web, no terminal/executables) until the user approves action.

Two more reporting rules, learned the hard way in the Modern Standby case (Oct 2026):

- **Define Windows jargon on first use.** That user interrupted mid-investigation with *"wait what does it mean by clamshell mode"*. Clamshell, Modern Standby/S0ix, DRIPS, wake-armed, `wake_programmable`, input suppression — one clause each in plain words the first time they appear, or the report reads as confident but unusable.
- **Never stack a fix ladder on an unproven cause.** That case produced a five-item Bluetooth fix ladder (`wake_armed`, BT driver, USB receiver, connectivity-in-standby…) which the next message killed — the touchpad failed too, so none of it could ever have been the answer. Until a cause is *shown*, deliver ONE decisive test plus the branches it selects between, and state confidence explicitly ("mechanism present, trigger unproven"). Also: when new evidence refutes your own theory, say so in one sentence at the top of the next report — the user tracks it, and burying the correction costs more trust than the wrong guess did.

Three more, from the same case:

- **Dump ALL providers in the failure window before theorising again.** Five rounds of power-provider-only queries missed `Win32k 700/701` — the flag that was the entire answer. The move that broke it open was `Get-WinEvent -FilterHashtable @{LogName='System'; StartTime=<fail_window_start>; EndTime=<fail_window_end>}` with **no provider filter**, on both a failure window and the suspected change window, then diffing the two. Do this early; it is cheap and it is where the mechanism lives.
- **"Dig deeper" means log layers, not bigger levers.** When the user answers an elimination sequence with *"we are missing something, dig deeper"*, they are rejecting the next hardware/firmware step, not the investigation. Reach for another evidence layer (unfiltered event dump, a different provider, `sleepstudy` JSON, vendor log, binary string diff) instead of proposing an EC drain, BIOS flash or clean install.
- **Every experimental change ships with its revert command, and gets reverted on request before you replan.** *"You can revert what u did and replan"* — keep the exact inverse of each change (e.g. `MSPower_DeviceEnable` back to `Enable=$true`, `EnableInputSuppression` back to `1`, driver rollback → previous INF) and execute it in one pass, confirming the restored state by re-reading it, before presenting the next plan.
- **"dude what u up to man!" / "what are you doing" = they lost the thread — give a status block, not more investigation.** Answer from known state, in one screen: (a) what is running on their machine *right now* and why, (b) every change made and who made it, (c) the single open question, (d) a numbered fork — finish the diagnosis / apply the mitigation now / stop and escalate — and ask them to pick. No new queries, no re-narrating the whole investigation, no "let me check one more thing".
- **"I did not give any clear information / I don't know what else you need to profile" = the report had no *what-I-need-from-you* section.** Every report in this class must close with: the mechanisms still alive (max two), the ONE observation that separates them, and the exact cost of getting it ("don't touch the machine for 4 min", "one UAC + a reboot"). If you cannot name the separating observation, you are collecting data, not diagnosing — say which of the two you are doing.

### Order of gates — cheapest first (added Dec 2026, the DeviceForm miss)

The GA403WR wake bug cost ~10 weeks of machine time and ended on a single `reg query`. The
order below is now the default for *any* "esoteric Windows behaviour changed" report — including
ones that look like they need kernel work:

| # | Gate | Question | Cost |
|---|---|---|---|
| 1 | **Tweak audit** | *What has been modified on this box?* Registry values written by tweak tools, their `.bak`/log files, orphaned scheduled tasks, feature-ID overrides | minutes |
| 2 | **Identity** | *What does Windows think this machine is?* `DeviceForm`, `powercfg /a`, OEM/`PlatformAoAcOverride` values | 10 s |
| 3 | **Capability** | *What is armed / offered?* `wake_armed`, `wake_programmable`, device power data | 1 min |
| 4 | **State** | *What actually happened?* Full unfiltered event dump for the failure window, `Kernel-Power 506/507`, `sleepstudy`, WNF probe | 30 min |
| 5 | **Mechanism** | *How does the code decide?* Disassembly, PDB symbols, feature catalogs | days |

Two rules that follow from it:

- **Decompilation answers "how does the mechanism work", never "what is different on this
  machine".** Both are needed; the miss was doing (5) exhaustively while never running (1)+(2).
  When a mechanism trace says "input suppressed", the next question is *why is suppression
  engaged* — and that answer can live in a registry DWORD written months earlier.
- **Search the skill by value, not by symptom.** `DeviceForm = 46` was already documented in
  Chapter 4 for hidden game settings; nobody grepped for the value when the wake symptom
  appeared. Before deep-diving, `grep -ri "<suspicious value>"` this whole skill tree.

---

## Chapter 1 — Video Present Stalls (overlay/frame-limiter hooks)

**Trigger:** periodic ~1s picture freeze while **audio continues**; embedded/libmpv players stutter but standalone players and HTML5 are smooth; logs show nothing at the freeze moments.

### The core distinction (learn this first)

**Frame drop** = frames lost between decoder and renderer → shows in logs (`Discontinuous source PTS jump` in mpv), `i`-overlay decode counter climbs. Cause is usually decode/network/CPU.

**Present stall** = the picture freezes on screen while playback continues internally → **audio continues, NO log events, no drops counted**. The fault is between the renderer and the display: the D3D11 `Present()`/flip call itself blocks. This is the sneaky class — logs look "clean" at the exact freeze moments.

Discriminating question for the user: **does audio keep playing during the freeze?**
- Audio continues + picture only → present stall (this chapter's territory)
- Everything stops → core/decode issue

### Step 1 — Isolate with the fork matrix

Test in order (each takes 2 min):
1. **Standalone player** (same binary! e.g. Harbor bundles mpv.exe): `mpv.exe --no-config "<url>"` → smooth?
2. **HTML5/browser player** of the same content → smooth?
3. Embedded player in the app → stutters?

Interpretation:
- Standalone smooth + embedded stutters → the app's integration or a hook on that process (check Step 2 BEFORE blaming the app!)
- HTML5 smooth + standalone smooth → the D3D11/present path of the native player is the only victim → **external hook or driver**, not the app's config

### Step 2 — CHECK OVERLAY/FRAME-LIMITER TOOLS FIRST (the silent killer)

RTSS (RivaTuner Statistics Server, ships with MSI Afterburner), MSI Center/Afterburner overlays, Discord overlay, GeForce Experience overlay — these **hook D3D11 Present()** to draw overlays/enforce frame limits. A hooked Present can block 100–550ms in a periodic pattern (their ~1s timer cadence).

Check:
```powershell
Get-Process | Where-Object { $_.ProcessName -match "rtss|afterburner|encoder" }
```
Test: kill RTSS (and EncoderServer) → play → stalls gone = confirmed. RTSS auto-starts at boot — explains "suddenly started after a reboot" with no user changes.

**Fix (per-app ignore rule):** RTSS reads per-app profiles from `C:\Program Files (x86)\RivaTuner Statistics Server\Profiles\<AppName>.exe.cfg` (note: `Profiles\Global` is the all-app config). Create `<App>.exe.cfg` with:
```
[Hooking]
EnableHooking		= 0
```
RTSS ships these templates for video players (mpv.exe.cfg, VLC.exe.cfg, mpc-hc64.exe.cfg — all `EnableHooking=0`). **Restart the app** after creating it — RTSS reads profiles at process launch. For in-process libmpv (e.g. Harbor.exe), the profile targets the HOST process.

### Step 3 — Measure the present path (mpv): `--dump-stats`

The decisive tool. Add to mpv's extra options (Harbor: Settings → MPV → Advanced):
```
--dump-stats=C:\Users\<user>\AppData\Local\Temp\mpvstats.txt
```
Then run `scripts/analyze_flips.py <mpvstats.txt>` from this skill. Healthy flips ~400µs; flips of 100–550ms = present stalls = the freezes. **During a stall, render/hwdec-map/audio events continue** — that isolates the fault to the Present call itself.

### Step 4 — Correlation discipline (avoid the traps)

- **Dense periodic events ≠ cause.** Harbor's CW-snapshot loop fires screenshot commands every 12.0s — looked guilty, but dump-stats showed 47 stalls vs 4 grabs in the window. Count events before blaming.
- **Test must actually apply.** Harbor rewrites settings.json and reinstalls wipe mpvExtraOptions — twice a "fix" was reported tested but never applied (hwdec=no, playerMpvEmbed). ALWAYS verify the setting in settings.json/log after the user changes it (`Set property: X -> 1` lines).
- **Reinstall/update wipes fixes** — re-check settings after any user reinstall.
- **Present stalls produce zero log lines** — never conclude "no problem" from a clean log when audio-continues freezes are reported.

### Pitfalls

- `d3d11-flip=yes` (Harbor default) blocks when the swapchain queue is full — but blit mode (`d3d11-flip=no`) stalled identically here, so flip-model is usually NOT the cause; don't burn time on it. (Also: flip model is required for HDR passthrough — don't leave it disabled.)
- Writing to `C:\Program Files (x86)\...` from WSL needs elevation. Pattern that works: stage file in `%TEMP%`, then
  `powershell.exe -Command 'Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile","-ExecutionPolicy","Bypass","-File","C:\...\script.ps1" -Wait'`
  — the UAC prompt MUST be approved by the user; if it exits with "operation canceled by the user", the prompt was dismissed.
- AMD driver version matters for present-path bugs (mpv #15597 fixed only by driver update) — check driver age when RTSS isn't present.

---

## Chapter 2 — Windows 11 25H2 DWM/MPO Corruption (after virtual display use)

**Trigger:** after using Apollo/Moonlight (or any virtual display driver — SudoVDA/IddSampleDriver), games flicker in FULLSCREEN as if alt-tabbing rapidly; a green line at the top of the screen; works fine windowed/borderless; works at non-native resolutions (e.g. 900p vs 1080p); affects BOTH GPUs (hybrid laptops); persists across reboots, driver reinstalls, GPU switching. Full writeup saved at `~/Work/apollo-moonlight-25h2-dwm-fix/README.md`.

### Root cause

Windows 11 **25H2 (build 26200)** has a known DWM **Multiplane Overlay (MPO)** bug: the MPO plane allocation table gets corrupted when the display topology changes — exactly what virtual-display drivers do when they connect/disconnect. After corruption, fullscreen games request planes from the broken table → misaligned planes (green line) + plane swapping (flickering).

Sources: Microsoft GitHub `Windows-Dev-Performance` issue #129 (24H2/25H2 display flicker & game crash); Microsoft Q&A 5749171 (flicker = DWM/MPO conflict); SmoothFPS MPO guide (OverlayMinFPS companion); NVIDIA driver 581.08 notes bug 5434811 (power-cycling monitor + NVIDIA App flicker).

### The fix (three registry keys, reboot required)

```powershell
reg add "HKLM\SOFTWARE\Microsoft\Windows\Dwm" /v "OverlayTestMode" /t REG_DWORD /d "0" /f
reg add "HKLM\SOFTWARE\Microsoft\Windows\Dwm" /v "OverlayMinFPS" /t REG_DWORD /d "0" /f
reg add "HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers" /v "DisableOverlays" /t REG_DWORD /d "1" /f
```

| Key | Before | After | Effect |
|-----|--------|-------|--------|
| `OverlayTestMode` | 5 (default) | 0 | **The critical one.** Disables MPO compatibility-testing mode → DWM falls back to software composition, bypassing the corrupted plane table |
| `OverlayMinFPS` | unset | 0 | Prevents 25H2's dynamic MPO plane reallocation on framerate changes (which re-triggers the corruption) |
| `DisableOverlays` | 1 (default) | 1 | Kernel-level overlay disable (already default; included for completeness) |

### Notes

- The corrupted state lives in **DWM's runtime memory** — no file/log to inspect or repair; the only cure is the registry workaround.
- **Leave the keys as-is.** Reverting `OverlayTestMode` to 5 brings the flicker back (corrupted plane table still in DWM state). Only try reverting on a Windows version that Microsoft claims fixed MPO (e.g. 26H1+).
- Trade-off is negligible extra GPU bandwidth for desktop composition — imperceptible on modern GPUs.

### What did NOT fix it (don't re-try)

Deleting GraphicsDrivers registry cache (Configuration/Connectivity/ScaleFactors); CRU EDID reset; uninstalling the virtual display driver; reverting FSO/GameDVR keys; switching dGPU-only mode; changing color format (RGB→YCbCr422); removing NVIDIA App/overlay; RTSS OSD off; latest NVIDIA driver; sfc /scannow.

---

## Chapter 3 — Games Report Less VRAM Than Physical / Game Runs on the Wrong GPU (hybrid laptops)

**Trigger:** a game's graphics-settings screen shows ~92–93% of the dGPU's physical VRAM (e.g. 11.1GB of 12GB; desktops identical: 4070 Super 12GB→11GB, 5080 16GB→11GB). User asks "why is ~800MB missing" or "is this setup-specific". Strong additional signal: the user reports the dGPU is *never* used by any application. Full case numbers + sources: `references/gpu-vram-reporting-hybrid.md`.

### Part 1 — The readout is "available budget", not physical (by design)

Games display the WDDM/DXGI memory **budget** (via `DXGI_ADAPTER_DESC` / `IDXGIAdapter3::QueryVideoMemoryInfo`), not the physical total. On a 12GB card the delta breaks down as:

- **61 MiB** — driver exposes 12227 MiB of 12288 physical (hardware/driver reservation; every card, every vendor)
- **~283 MiB** — NVIDIA driver idle reserve: nvidia-smi shows "free" 11944 of 12227 even with **0 processes**
- **~500 MiB** — WDDM budget headroom reserved for the driver's virtual-memory management (invisible to any process table)
- remainder = what the game reports as "available" (11366 MiB ≈ 11.1 GiB)

Nothing can reclaim these; the behavior is identical on desktops (NOT setup-specific); the game still allocates past the bar when playing. But do Part 2 before concluding — a wrong-GPU routing issue hides behind the same symptom.

### Part 2 — Verify the game is actually ON the dGPU (hybrid laptops)

On hybrid laptops where the iGPU drives the display, `nvidia-smi` shows **`Disp.A: Off`** on the dGPU. Games can then silently render on the iGPU (shared RAM) while their settings bar queries the dGPU's budget — the bar is cosmetic in that state. Detection while the game is open at a live settings screen:

| Signal | On dGPU | On iGPU (misrouted) |
|--------|---------|---------------------|
| Perf state | P0 | **P8 (idle)** |
| Power | tens of W | single-digit W |
| GPU-Util | >0% | **~0%** |
| Memory used | hundreds of MiB | ~0–70 MiB |
| Process memory column | value | **"N/A"** |

A game rendering a live 3D preview at P8/6W = it is NOT on the dGPU. Fix: Windows Settings → System → Display → Graphics → game exe → **High performance**; also NVIDIA App → program settings.

### Pitfalls

- **Community consensus can mask a routing problem.** "It shows available memory, the OS/driver holds the rest" is usually true — but when the user's empirical observation contradicts it ("nothing ever uses the dGPU"), investigate routing before settling on the readout explanation.
- **nvidia-smi "N/A" in the process memory column ≠ unknown.** Cross-check P-state, power, util: P8 + 0% + single-digit W = idle, full stop.
- **Driver reserves are invisible to process tables** — "nothing holds my VRAM" is fully consistent with driver-held reserves; don't send the user hunting for a culprit app.
- ForzaTech context: FH6 has a documented VRAM leak + FHD01 crashes, and Forza's "Estimated VRAM usage still wrong" report was never fixed — the readout won't change with game updates.

---

## Chapter 4 — Game Settings Hidden by Device Form-Factor Detection (Xbox FSE / handheld)

**Trigger:** a game's graphics menu is missing a setting that same-GPU desktop rigs have (e.g. "Extended" ray tracing absent in AC Black Flag Resynced on RTX 5080/5090-class hardware); user has the Xbox Full Screen Experience ("Xbox mode") enabled or is on a handheld (ROG Ally / Legion Go / MSI Claw). Driver updates, DDU clean installs and graphics presets do NOT fix it.

### Root cause

The game reads the Windows device form factor via WinRT `Windows.System.Profile.AnalyticsInfo.DeviceForm` — a thin wrapper over the ntdll export **`RtlGetDeviceFamilyInfoEnum`**. With Xbox FSE enabled, Windows reports form factor `0x2E` (46 = Handheld) even on a normal laptop/desktop. The engine (here: Anvil) applies a handheld graphics profile and **drops the feature tier**: Black Flag Resynced removes the "Extended" RT option (RT reflections) from the menu — confirmed on 5080/5090, 7900XTX, 7800X3D, fresh DDU installs, and driver 610.74. Ubisoft tracks it as bug **ACBFR-489** "[1.0.2] Extended Ray Tracing Option Missing On PC" — unfixed as of the 1.0.2-era threads.

### The fix (works WITH Xbox FSE enabled)

Spoof the form factor to Desktop (3) **for the game process only**. Working, MIT-licensed example: `mayathaim-hue/bfresynced-extended-rt-fix` (GitHub) = Nexus mod 58 "Extended Ray Tracing Unlocker — Handheld / Xbox Full Screen Fix".

- A proxy DLL next to the game exe that inline-hooks `RtlGetDeviceFamilyInfoEnum` (serves cached real values with the form forced to 3; no trampoline/disassembler) and forwards every export of the real system DLL it stands in for.
- Install: drop ONE DLL + `deviceform.ini` next to the exe:
  - `dxgi.dll` — default slot
  - `version.dll` — if a `dxgi.dll` mod already owns the slot (ReShade / OptiScaler / Special K). **These are two separately compiled variants** of the same source (`-DPROXY_DXGI` / `-DPROXY_VERSION`), each forwarding *its own* system DLL's exports (dxgi = the 10 DXGI entry points; version = the file-version query functions) — so use the matching build from the release zip (it ships both) rather than renaming the dxgi one, which breaks its export forwarding.
- **Careful when recommending the `version.dll` variant to free the slot for another mod (Sept 2026):** the **DLSS 5 Swapper refuses the install outright if ANY of a fixed proxy-name list is present in the exe dir** — `dxgi|winmm|version|dbghelp|dbgcore|d3d12|d3d11|d3d9|opengl32|wininet|winhttp|nvngx|nvapi64|OptiScaler` × `.dll|.ini|.asi` (its `checkConflicts()` in `src/core/optiscaler.js`, and it names the offending file in the error). Since this unlocker occupies one of those names in *either* variant, it has to be **parked** (moved, not deleted) for any swapper install/restore on that title — and while parked the game reads Handheld(46) again, so this chapter's symptom comes straight back. Full gate, source-file map and the park/restore playbook: `dlss-manager` → `references/dll-loader-slot-conflicts.md`.
- `deviceform.ini`: `ForceForm=3` (Desktop, default), `Log=1` (writes `deviceform.log` so you can verify the hook fired).
- No game-file / DRM / registry changes; everything reverts when the process exits.
- **AV caveat:** inline-hooking ntdll marks a page executable-writable → heuristic AV flags are common; the repo ships full source + `verify.sh` (rebuilds both DLLs and compares compiled code sections) so the release binary can be proven clean.

### Generalization

Whenever a game behaves differently on a "handheld-flagged" Windows (missing options, capped tiers, different default presets), suspect form-factor detection BEFORE GPU/driver theories — and the same proxy-DLL spoof pattern applies to any game that gates features on `AnalyticsInfo.DeviceForm`.

> **⚠ Cross-chapter: `DeviceForm = 46` also breaks sleep/wake.** The same classification enables `Feature_Servicing_GamingHandheldPowBtnFilter` (ID 61200493), whose kernel handler `PopPowerAggregatorHandleActiveIntent` rejects wake requests from everything except the physical power button — the "only the power button wakes my laptop" bug. If you found (or set) `DeviceForm = 46` for this chapter's reason, check Chapter 10 Step −1 and tell the user it is also the likely wake culprit. Full detail: `references/gaming-handheld-deviceform-misclassification.md`.

### User environment (Aug 2026)

- G14 GA403 runs **Xbox Full Screen Experience** → Windows reports Handheld(46) → expect other games to hide handheld-unfriendly options too.
- BFR (InsaneRamZes Deluxe repack) at `F:\Assassins.Creed.Black.Flag.Resynced.Deluxe.Edition-InsaneRamZes\` — `dxgi.dll` + `deviceform.ini` installed and working (Extended RT selectable with Xbox FSE on).

---

---

## Chapter 5 — USB-C Port Won't Drive External Display (G14 GA403 / hybrid ROG)

**Trigger:** external monitor works on one USB-C port but not the other on a hybrid ROG laptop (G14 GA403 / GA403W); or a previously-working USB-C DP output dies overnight (monitor undetectable, HDMI still works). Full case + source quotes: `references/g14-ga403-usb-c-display-routing.md`.

### Port-GPU wiring (GA403, 2024/2025) — the ports are NOT interchangeable

| Port | Type | Display output wired to |
|---|---|---|
| Left | USB4 40Gbps (DP alt, PD) | **AMD iGPU** (dGPU frames pass through under Optimus) |
| Right | USB-C 3.2 Gen 2 (DP alt, PD) | **NVIDIA dGPU** only |
| HDMI 2.1 | — | **NVIDIA dGPU** only |

No Thunderbolt on AMD — the left port is USB4, not TB; don't chase Thunderbolt drivers. Wiring differs per generation (2023 GA402 sources conflict) — verify per model year.

### Symptom → cause mapping (check GPU mode FIRST)

- **Right works, left dead** → (a) dGPU-only / Ultimate GPU mode: left is iGPU-wired → dead BY DESIGN (iGPU display engine off); or (b) in hybrid mode, the known iGPU→USB4 DP output bug below.
- **Left works, right dead** → Eco mode (dGPU off) → by design.
- GPU mode lives in G-Helper or Armoury Crate (Standard/Optimized = hybrid, Ultimate = dGPU only, Eco = iGPU only). 30-second check; explains most cases before any driver work.

### GPU-mode verification & the restart trap (read-only)

- G-Helper config: `C:\Users\<u>\AppData\Roaming\GHelper\config.json` → `gpu_mode`: **0=Eco, 1=Standard, 2=Ultimate** (enum from `AsusACPI.cs`). Config mtime vs G-Helper process start tells if a switch is pending a reboot.
- **Config ≠ hardware.** The MUX applies GPU mode only at boot. Tell-tale of a pending switch: config says Standard but `nvidia-smi display_active=Enabled` AND NVIDIA owns the internal panel resolution (AMD idle) → MUX still dGPU-direct → reboot required.
- On the GA403, USB-C/USB4 display output **only survives in Standard** — Eco AND Ultimate both break it (mode-switch triggered; recurred 3x in Aug 2026 on this machine). Fix for mode-switch cases: **Standard + full RESTART** (Start → Restart, NOT Shut down — fast startup skips the MUX re-init).
- Gotcha: G-Helper `optimized_usbc: 1` — USB-C PD (charging through the monitor) doesn't count as "plugged in" → silent Eco drop on battery → kills the display again.

### Known bug: "USB-C Display Port died" (GA403W)

The iGPU→USB-C DP output chain wedges from bad driver state; survives reboots, EC resets (40s power button), cable swaps, and driver reinstalls-over-top. Proven fix (ASUS forum, marked Solved):
1. **DDU** in Safe Mode → strip ALL AMD + NVIDIA display drivers
2. Reinstall **NVIDIA Studio driver from ASUS support site** (first)
3. Reinstall **AMD chipset drivers from ASUS** (after)
4. Deliberately **do NOT install AMD Adrenalin** display driver

A second user confirmed the same procedure restored their USB4 port AND dock Ethernet throughput (300Mbps → ~1Gbps).

### USB Billboard Device as a diagnostic

USB Billboard Device Class = USB-IF-defined USB 2.0 (full-speed) device on Type-C links that reports DisplayPort/Thunderbolt alt-mode status to the OS. Normal on monitors/docks using DP alt mode (e.g. MSI MAG321UP's USB-C input); harmless, in-box driver. It only "does something" when alt mode FAILS — that's when it carries the failure strings.

Diagnostic use — plug into the dead port, watch Device Manager:
- **"USB 2.0 Billboard" appears** → the partner's USB-C controller is alive — but this does NOT mean alt mode negotiated (see pin split below).
- **No billboard / no device at all** → not even USB enumeration → cable problem or the port's output disabled (GPU mode).

**Pin split (critical):** the Billboard runs on the **USB 2.0 (D+/D−) pins**; DisplayPort alt mode needs the **SuperSpeed pins**. USB 3.0 data and DP alt share those same SuperSpeed pairs → a **USB 3.0 speed test on the dead port** discriminates: full speed (~1 GB/s) = pins fine → driver/firmware state; USB-2.0-slow (~40 MB/s) = SuperSpeed pins damaged (connector wear). Also: search PnP by the monitor's USB-C *chip* vendor, not the monitor vendor — the MAG321UP's Billboard enumerates as VID 2109 (VIA Labs), not VID 1462 (MSI).

### Firmware class: Billboard alive but display never registers (EC/UCSI DP-alt refusal)

When the monitor's USB side stays up (Billboard `Present=True`) but it NEVER registers as a display (`Get-PnpDevice -Class Monitor` → `Present=False`, no new instance after a reboot) and there are **no display-driver resets** (Event 4101 absent from the Display provider), suspect the **EC/UCSI firmware refusing to activate DP Alt Mode** — documented in depth on identical AMD architecture (Ryzen 8845HS/780M + USB4, ITE UCSI controller): [SLIMBOOK EVO15-A8 analysis](https://gist.github.com/gnespolino/81abd597153fd19aa2a039f66b8359a3). The firmware detects the partner and its DP capability but `active` stays "no"; persists across reboots, cold boots, BIOS-defaults reset, driver reloads, suspend/resume — **no software reset clears it**; only a **firmware reflash** does, and it also **self-recovers after hours** (internal timeout — this is the "it fixed itself last time" mystery on recurring cases).

Levers, in order:
1. **Power-cycle the MONITOR** (unplug its power cord 30s, not just OSD standby) — repeated failed handshakes wedge the monitor-side USB-C controller; Billboard stays alive while DP stays dead.
2. **BIOS/EC update** — the firmware fix for this class. GA403WR: installed 309 (Sep 2025) → **310 released 2026-07-22** (+ PD_FW 0002). Fetch via ASUS API `GetPDBIOS?website=global&model=GA403WR` — note the model string must be the bare `GA403WR`; the full product name FAILs.
3. **DDU clean reinstall** (previous section) — the software hammer for the driver-state variant.

**MUX-vs-config check (read-only):** `nvidia-smi --query-gpu=display_active --format=csv,noheader` + `Get-CimInstance Win32_VideoController` resolutions. Standard applied = NVIDIA `Disabled` + AMD owns the internal panel; NVIDIA `Enabled` + owning the panel with AMD idle = MUX still dGPU-direct → reboot required for the mode switch to take.

With "Show hidden devices" on, previously-plugged USB-C devices (docks/adapters/eGPU) leave ghost Billboard entries — explains a Billboard with nothing physically plugged in.

### Research pitfall (this platform's forums)

ASUS ROG forum + Reddit block direct fetch (403 / Cloudflare "Just a moment"); r.jina.ai proxy also Cloudflare-walled. Working pattern: Wayback Machine (`https://web.archive.org/web/2025/<url>`) renders the captured page in the browser, then pull thread text via browser_console DOM query — ASUS forum (Khoros) posts live in `.lia-message-body-content` elements:
`Array.from(document.querySelectorAll('.lia-message-body-content')).map(e=>e.innerText).join('\n=====\n')`

---

## Chapter 6 — Apps That Ignore Windows GPU Preference (Epic Games Launcher)

**Trigger:** user wants a launcher/utility off the dGPU (battery/heat). Windows per-app GPU preference is set correctly — `GpuPreference=1` (iGPU) in `HKCU\Software\Microsoft\DirectX\UserGpuPreferences` with the app's FULL exe path, or Settings → System → Display → Graphics → Power saving — process fully closed and relaunched, yet the app still renders on the dGPU. Epic Games Launcher is the canonical case: it ignores the Windows preference by design (known since ~2020; Reddit r/XMG_gg user tested 47 modifications, none worked). Steam/GOG/Battle.net honor it; EGL doesn't.

### Root cause class

Apps that **enumerate DXGI adapters themselves and pick the discrete one** bypass the Windows `GpuPreference` hint — it only steers D3D's *default* adapter selection, it is not a hard pin. Launchers with CEF/Chromium or custom renderers are the usual offenders.

### Diagnosis (prove which GPU, which engine)

- `nvidia-smi` → process table + util. **Pitfall:** on Blackwell/610.x the process table can read "No running processes" while an app is still using engines — nvidia-smi's table is not exhaustive.
- The reliable tool is the GPU Engine perf counter:
  `Get-Counter '\GPU Engine(*)\Utilization Percentage'` — instance names carry `pid_<n>_luid_..._phys_<n>_eng_<n>_engtype_<3D|copy|...>`. Match by PID. **Pitfall:** `phys_N` is NOT an adapter discriminator — both GPUs report phys_0 on this platform; the LUID is the discriminator. To identify which adapter is busy, correlate counter activity with nvidia-smi util sampled at the same moment (matching util ≈ that adapter). In PowerShell, `$pid` is a reserved read-only variable — use a different name or every assignment errors and the filter silently no-ops.
- EGL names its adapters in `%LOCALAPPDATA%\EpicGamesLauncher\Saved\Logs\EpicGamesLauncher.log` → `Testing D3D11 adapter: N. Description: '...'` (GA403: 0=AMD Radeon 890M, 1=NVIDIA RTX 5070 Ti, 2=Microsoft Basic Render).

### The fix: `-ExplicitAdapterValue=0`

Hidden launch arg that forces adapter 0 (the iGPU — verify the index from the log above). It's a command-line arg only, read at process start:

1. Patch the launcher's shortcut (ProgramData path → needs elevation; pattern: WScript.Shell `CreateShortcut` → set `Arguments = '-ExplicitAdapterValue=0'` → Save; run via `Start-Process powershell -Verb RunAs -Wait` — user approves UAC).
2. Relaunch the app through the patched shortcut.
3. Verify: nvidia-smi drops to 0% util / empty process table while the app renders; engine counters show the app's 3D activity on the other adapter.

Notes & caveats:
- **Install path may be non-default** — verify the real exe paths before pinning anything (this machine: `C:\Program Files\Epic Games\`, launcher in `Portal\Binaries\Win64`, WebHelper in `Engine\Binaries\Win64`; NOT Program Files (x86)).
- **WebHelper follows GpuPreference** — keep the `GpuPreference=1` pins for the child processes; only the launcher process ignores it.
- Gracefully falls back to dGPU in dGPU-only mode (author's design). One plain-Optimus (non-Advanced) user reported a crash; the pre-2026 SDB compatibility-shim method is the fallback.
- Any launch path bypassing the patched shortcut (Flow.Launcher → exe directly, Playnite, launcher self-restart after update) loses the arg → dGPU again. Re-patch or add the arg to every entry point.
- Full worked case (Aug 2026, validated by user): also in `asus-rog-power-thermal` → `references/hybrid-gpu-app-pinning.md`.

Sources: elevenforum.com thread 43430 (Jan 2026, author hexaae — working method, ASUS ROG SCAR 18); Reddit r/XMG_gg (Aug 2020 — 47 failed mods); Reddit r/EpicGamesPC (Dec 2020).

## Chapter 7 — WSL drvfs Mount Goes Stale ("No such device" while the mount table lies)

**Trigger:** `/mnt/d` (or any drive) suddenly returns `No such device` for EVERY access, but `mount | grep drvfs` STILL lists `D:\ on /mnt/d type 9p ...`, and the drive is fine in Windows (`Test-Path D:\` = True). C: keeps working; D:/F: typically die together. Often preceded by a Windows-side drive hiccup (drive sleep, remount, chkdsk). Observed Aug 2026 mid-session while running dlss_manager.py against D:.

### Root cause

WSL's **9p transport channel for that drive letter died** (stale handle after the Windows drive state changed). The mount TABLE is not refreshed — it lies. This is NOT a "mount missing" problem; a plain `sudo mount` alone won't fix it either (the stale entry blocks it with "mount point already in use").

### Fix (needs root — agent usually lacks sudo unless `SUDO_PASSWORD` is set in ~/.hermes/.env)

```bash
sudo umount /mnt/d /mnt/f 2>/dev/null
sudo mount -t drvfs D: /mnt/d
sudo mount -t drvfs F: /mnt/f
```

Or restart WSL from Windows (`wsl --shutdown`, then reopen — heavier; kills the session). No sudo available → hand the user the one-liner; do not loop on retries.

### Pitfalls

- **Never trust `mount` output** — the entry existing proves nothing; test with an actual `ls /mnt/d`.
- `sudo mount -t drvfs D: /mnt/d` alone FAILS while the stale entry exists — **umount first**, then mount.
- "It's mounted" from the user ≠ WSL can see it — Windows-side visibility (Explorer, `Test-Path`) is independent of WSL's broken 9p handle. Verify with an `ls` before believing it.
- Partial-mount state: `ls /mnt/` shows `d?????????` entries for the dead drives — the stale-mount signature, not a permissions issue.
- The drive may need several user-side attempts / a reboot before it is really back — re-check with `ls` rather than assuming.

## Chapter 8 — Unexpected Shutdown / Kernel-Power 41 Forensics ("it just turned off")

**Trigger:** user reports the machine "completely shut down and then rebooted", usually mid-game, **with no BSOD**. Boots normally afterwards. Or: a general "why did my PC reboot?" / "check the crash logs" request.

**Read-only by default.** This is an *investigation* — file reads + event queries only. Report findings and wait for go-ahead before changing drivers/BIOS/power settings.

### Step 1 — Read the RAW Event 41 XML, never the rendered message

`Get-WinEvent -FilterHashtable @{LogName='System'; Id=41}` renders one useless sentence. The EventData **is** the diagnosis:

| Field | Meaning |
|---|---|
| `BugcheckCode 0` + params all `0x0` | **No bugcheck.** The OS was killed mid-flight — power removed, or a hard/full freeze. NOT a software crash. |
| `BugcheckCode != 0` | A real BSOD → get the code + dump path from `Microsoft-Windows-WER-SystemErrorReporting` **1001**. |
| `PowerButtonTimestamp 0` + `LongPowerButtonPressDetected false` | Windows never saw a power-button press. Consistent with instant power removal — **and** with a total freeze (a frozen OS can't log the press either). |
| `SleepInProgress` / `ConnectedStandbyInProgress` non-zero | Died during a sleep/standby transition → points at the **driver power-state** class, not power delivery. |
| `Checkpoint` / `CheckpointStatus` | Kernel progress marker. `0` = abrupt; `16` = reached a late phase (recurring `Checkpoint 16` + bugcheck 0 is the documented "unresolved random shutdown" class — ROG forum RMA threads). |
| `WHEABootErrorCount`, plus WHEA-Logger events | Hardware machine-check errors. |
| `LidState` / `LidReliability` | Lid-close related. |

### Step 2 — Run the whole evidence chain (all read-only)

Query set with exact commands: `references/crash-event-forensics.md`. Order:

1. **Timeline** — Event **41** (unclean) + **6008** + `Kernel-Boot 18` + `Kernel-General 12/13` (OS start/shutdown). Pairs 41↔6008 per boot.
2. **Bugcheck** — `WER-SystemErrorReporting` **1001** (gives code + dump path).
3. **Dumps** — `C:\Windows\Minidump\*`, `C:\Windows\MEMORY.DMP`, `C:\Windows\LiveKernelReports\**`, and `HKLM\SYSTEM\CurrentControlSet\Control\CrashControl` (`CrashDumpEnabled 3` = kernel minidump = correctly configured). Empty `LiveKernelReports` clears the GPU-engine-hang class (no LiveKernelEvent 0x141 / nvlddmkm Event 153 / Display 4101).
4. **WHEA-Logger** provider (System log).
5. **Power source** — `root\wmi BatteryStatus` (`PowerOnline`, `DischargeRate`) + Kernel-Power **105** power-source-change history + `BatteryStaticData`/`BatteryFullChargedCapacity` for wear.
6. **Thermals** — `Kernel-Processor-Power` (only Id 55 = capability enumeration = noise; Id 86 = throttling).
7. **Config state** — G-Helper `config.json` (`performance_mode` 0=Balanced/1=Turbo/2=Silent, `gpu_core_N` offsets, `fan_max_N`, `auto_apply_N`), display driver version+install date, BIOS/EC revision.

### Step 3 — Interpretation table

- `BugcheckCode 0` + **no dump** + **no WHEA** + instant + gaming load + on AC → **hardware-level power/thermal cut**, not software. Suspects, in order: AC adapter / DC-jack / barrel-connector transient browning out under Turbo+Dynamic-Boost spikes; EC/VRM protection trip; firmware. Levers: power-meter the adapter, reproduce at Balanced/stock clocks, BIOS/EC update.
- `BugcheckCode 0x9F` (DRIVER_POWER_STATE_FAILURE) → a **driver failed a power transition**. Different class from the above; check for repeated reboot bursts right after (observed: 4 reboot transitions in 6 minutes).
- `BugcheckCode 0x116` / `VIDEO_DXGKRNL_FATAL_ERROR` → GPU driver/instability class (check for a GPU core offset / OC).
- Recurring `BugcheckCode 0` across weeks → not a one-off; treat as a hardware/firmware pattern even before the cause is known.

### Pitfalls (these are the traps)

- **The reported shutdown time in 41/6008 is coarse — it can read several MINUTES early.** It comes from a periodically-refreshed last-alive timestamp, not the actual cut. Cross-check against a file whose mtime you trust (a game/app log) to pin the real moment. Worked example: 6008 said `4:42:12`, the game log's last flushed line was `04:47:22` → the cut was ~04:47, i.e. Windows' estimate was 5 min stale.
- **"No dump" is evidence, not absence of evidence.** With `CrashDumpEnabled 3` and no dump and no bugcheck code, the OS never reached the dump path = power removed or hard freeze. Do NOT tell the user "nothing happened".
- **But a real bugcheck can ALSO leave no dump** (observed: `0x9F` with correct dump config). So don't argue "no dump ⇒ no BSOD" — use `BugcheckCode` from 41/1001 instead.
- **Absence of WHEA events does NOT clear the hardware.** A power cut gives WHEA no chance to flush. It only rules out *reported* machine-check errors — phrase it exactly that way.
- **Don't conflate "no system events" with "machine was down".** Query ALL System+Application events (`LogName='System','Application'`) in the suspected downtime window: a real boot produces hundreds of Kernel-Boot/Kernel-General rows. Silence = no boot occurred.
- **WSL shows NTFS mtimes in UTC** (`+0000`). UE5 game logs write the `Log file open` header in **local** time and every `[YYYY.MM.DD-HH.MM.SS:ms]` bracket in **UTC** — so brackets agree with the WSL mtime and the header is local (+5:30 here). Use that to decode when a session really died. UE also rotates `App-backup-<UTC last-write>.log` files, so the *filename* itself is the previous session's death time.
- **Game logs legitimately lose their tail on a power cut** (buffered writes never flushed) — a log ending mid-load does not necessarily mean the game hung. Check whether the *OS* kept logging after that point; if it did, the buffer was lost, not the game.
- **Driving PowerShell from WSL bash — quoting rules:** (a) **never put a backtick inside `-Command`** — bash eats it (`unexpected EOF while looking for matching \``); use `($_.Message -replace '\s+',' ').Substring(0,[Math]::Min(140,len))` instead of splitting on a backtick-n; (b) escape `$` as `\$` and wrap the whole thing in double quotes; (c) `Select-Object` **aborts the entire pipeline** if you name the same property twice (`MinidumpDir`) — "the property already exists"; (d) `TimeCreated` renders as `dd-mm-yyyy HH:mm:ss` or `MM/DD/YYYY` depending on how it's interpolated — prefer the raw XML `SystemTime` (UTC) when precision matters; (e) **elevation:** `Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-Command','<cmd>'` does NOT return the child's stdout — redirect inside the child to `C:\Users\<u>\AppData\Local\Temp\out.txt` and read it back over `/mnt/c/...`; the UAC prompt must be approved by the user; (f) **nested quoting:** when the elevated command itself contains `$`, quotes or WMI paths, stop escaping and use `-EncodedCommand` with a base64 **UTF-16LE** script — this removes the whole quoting problem class (recipe: `references/win32k-input-suppression-resolution.md`).
- Use `Format-List`/`Format-Table -Wrap` with a truncated message column; the full `Select` output of a burst of 200 boot events is unreadable.

### Full worked case (Sept 2026, G14 GA403)

Two `BugcheckCode 0` instant-offs ~1 h apart during STALKER 2 sessions, no dump, no WHEA, on AC, battery healthy; plus a separate `0x9F` BSOD the day before and two more bugcheck-0 41s in August. Evidence chain, event dumps, and the source list: `references/crash-event-forensics.md`.

---

## Chapter 9 — DLSS Hard-Crash (0xC0000005) When a DX12→Vulkan Wrapper Is Installed

**Trigger:** user modded a game and reports that **enabling DLSS instantly crashes it with an access violation**, while FXAA/TAA/FSR work fine. Frequently misdiagnosed — this case arrived as "ScriptHookRDR doesn't work with NVIDIA DLLs".

### Root cause

DLSS = Streamline (`sl.dlss.dll`, `sl.interposer.dll`, `sl.common.dll`, `sl.reflex.dll`, …) + NGX (`nvngx_dlss.dll`, `nvngx_dlssg.dll`). NGX only initializes against a **real NVIDIA D3D12 device with the NVIDIA driver/NvAPI behind it**. A DX12→Vulkan "wrapper" mod (class example: Nexus RDR1 mod 153 `RDR_PORT_VULKAN(Proton Native)`, shipped as DXVK `dxgi.dll` + vkd3d-proton `d3d12.dll`/`d3d12core.dll` + `dxcompiler.dll` + `VKD3D_CONFIG`) translates the game's D3D12 calls — and DXVK's `dxgi.hideNvidiaGpu` (default **Auto**) hides the dGPU on hybrid laptops, reporting the iGPU instead. Toggling DLSS then hands NGX a Vulkan-emulated device plus an AMD adapter → invalid dereference → `EXCEPTION_ACCESS_VIOLATION (0xC0000005)`.

### Signature (all read-only, in the game root)

- `dxgi.dll` (DXVK) and/or `d3d12.dll` + `d3d12core.dll` (vkd3d-proton), extensionless `VKD3D_CONFIG`, sometimes `dxvk.conf`
- runtime artifacts: `dxgi.log` / `<exe>_dxgi.log` (DXVK banner, e.g. `DXVK: v2.5.2`), `vkd3d-proton.cache`, `vkd3d-proton.cache.write`
- the tell: `DXGI: Hiding actual GPU, reporting vendor ID 0x1002, device ID <id>` — **0x1002 = AMD**; the device id is the iGPU (e.g. `73df` = Radeon 890M). No `dxvk.conf` is needed; Auto does this on any hybrid machine.
- quote this asymmetry in the report: shader-based upscalers (FXAA/TAA/FSR/XeSS) keep working because they have no driver coupling; DLSS cannot.

### Verdict + resolution

**Wrapper XOR DLSS.** Removing the wrapper DLLs (disable the mod in Vortex) restores native DX12 + DLSS; keeping the wrapper means FSR/XeSS or native+FXAA. No DLL swap bridges the two.

### Two independent faults — test them in order

The wrapper is the **dominant** variable: while it's installed, *all* DLSS fails. Remove it and re-test before blaming anything else — otherwise you "prove" an innocent suspect guilty (this chapter originally concluded the ScriptHook layer was innocent; the user's own isolation later showed it is guilty of a *second, different* fault, below).

`dinput8.dll` / `ScriptHookRDR.dll` hook the (possibly translated) swapchain, so they add risk. Their loader log says whether they're even doing work: `[DX12] Starting DX12 hook setup` followed by `[Scripts] No scripts registered` = installed but idle.

### Second fault: DLSS **Frame Generation + Reflex** die on any Present-hook layer

**Trigger (user-verified, RDR1 + ScriptHookRDR 1.5.2, Sept 2026):** wrapper gone, DLSS Super Resolution works fine, but enabling **Frame Generation** and/or **Low Latency (Reflex)** instantly crashes with the same `0xC0000005`. Disable the ScriptHook → FG works; re-enable it → FG crashes again.

Why it's a *different* fault: DLSS-SR only asks NGX for a scaled image, but **DLSS-FG intercepts `IDXGISwapChain::Present`** — it ships as a Streamline plugin (`sl.dlss_g.dll` + `nvngx_dlssg.dll`) and owns the swapchain/queue-sync path ([NVIDIA dev forum](https://forums.developer.nvidia.com/t/using-dlssg-without-idxgiswapchain-present/247260)). Any second Present hook in-process — ScriptHook (`[DX12] Starting DX12 hook setup`), RTSS overlay, ReShade, Special K — becomes another chain on the same vtable; a cached "original" pointer called with foreign state = access violation. **Reflex is not a separate bug**: FG requires Reflex, so FG-ON + low-latency-ON fails as one code path, which is exactly why SR survives.

**Step 1 — name the faulting module** (dumps from `crashpad_handler.exe` in the game root; WER / Event Viewer → Application Error): `nvngx_dlssg.dll` / `sl.dlss_g.dll` = hook-chain ordering; `sl.reflex.dll` / `nvapi64.dll` = latency-marker path; `ScriptHook*.dll` = it's the one calling into a stale swapchain.

**Resolution ladder** (cheap → invasive):
1. Does the mod's DX12 hook exist *only* for its on-screen UI? Disable the overlay/notifications in its config and retest — cheapest possible real fix. RDR1 `ScriptHookConfig.ini` levers: `Show notifications`, `Show errors`, `TTY Console`, `Enable Debug Level`.
2. RTSS: **Detours** hooking mode + *Inject NVIDIA Reflex latency markers* **OFF** (OptiScaler's RDR2 wiki prescribes exactly this for overlay-vs-Reflex/FG crash classes).
3. Refresh the whole Streamline set (`sl.*` + `nvngx_dlssg.dll`) with backups — DLSSG/Reflex hook behaviour changed a lot across versions.
4. Swap the ScriptHook implementation (RDR1: RedHook, Nexus 192 — different internals: own SDK/memory patches).
5. **Driver-level frame generation instead of in-game FG** — NVIDIA Smooth Motion (RTX 40/50, DX11/DX12/Vulkan, NVIDIA App → Graphics → Driver Settings) or Lossless Scaling. Adds no in-process Present hook, so the mod stack stays intact.
6. Accept XOR + two launch profiles (mods = FG/Reflex off; frames = ScriptHook disabled in the mod manager).
7. Upstream: report to whoever owns the hook layer (RDR1: **kepmehz** — author of both ScriptHookRDR and the `kml.asi` loader, Nexus 291) and ask for a config flag to skip the DX12 hook, or proper vtable chaining. Writing our own re-chaining interop shim is the last resort.

Full case, quotes and sources: `references/dlss-fg-vs-injector-hooks.md`.

### Inspect the install before searching the web

For a "my modded install does X" report, local artifacts answer faster than forums: `.log` files in the game root (loader / DXVK / upscaler), config INIs, and the mod manager's own records (Vortex `vortex.deployment.<gameid>-<mod>.json` + `%APPDATA%\Vortex\<gameid>\mods\`). Read those first, then use the web to corroborate. **Before blaming an unsupported frame-gen multiplier for the crash, verify the override state read-only** — NVIDIA App `NvBackend\backend.log` + `ApplicationOntology\data\fingerprint.db` (procedure, exact strings and the binary-DRS blind spot: `dlss-management` section 6 → `references/nvidia-app-override-introspection.md`). "No multiplier configured" is itself a finding — it redirects you back to this chapter's Present-hook collision instead of sending the user to change a setting that was never on. **Nexus Mods and Steam Community pages are Cloudflare-walled** — direct fetch returns "Just a moment...", and `r.jina.ai` is walled too; search-engine snippets of the exact thread usually carry the full quote, which is enough to cite.

### Vortex symlink pitfall (applies to every modded-install inventory)

Files deployed by Vortex with `"deploymentMethod": "symlink_activator"` are **symlinks and can be absent from a plain directory listing** — here `dxgi.dll`, `d3d12.dll`, `d3d12core.dll`, `ScriptHookRDR.dll` and `dinput8.dll` all failed to appear while the real file `dxcompiler.dll` did. Source of truth: `<game root>/vortex.deployment.<gameid>-<mod>.json` (`relPath` per deployed file) plus the staging dir `%APPDATA%\Vortex\<gameid>\mods\<mod>\`. Confirm activation from runtime artifacts (log/cache files next to the exe) — never conclude "the mod isn't installed" from a file listing alone.

Full worked case (RDR1 + Reality Redemption 4.2, Sept 2026) with file inventory, log excerpts, resolution matrix and source URLs: `references/dx12-vulkan-wrapper-vs-dlss.md`.

---

## Chapter 10 — Wake-from-Standby Forensics (only the power button wakes; BT/USB HID dead after an update)

**Trigger:** "the screen goes off and clicking my Bluetooth mouse does nothing — I have to press the power button", usually starting right after a Windows feature update (26H2 etc.) — or the stronger form "the touchpad and keyboard don't do it either, only the power button". Or the generic "which devices can wake this PC / why doesn't X wake it". Modern laptops make this ambiguous because **screen-off, sleep, hibernate and Modern Standby all look identical to the user**. Full worked case + all raw outputs: `references/wake-from-standby-forensics.md`.

**Read-only by default.** Everything below is queries; nothing is changed without an explicit go-ahead.

### Step −1 — The 10-second check: is Windows lying about what this machine is?

Run this **before** Step 0 and before any suppression/PEP/WNF work:

```powershell
reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM" /v DeviceForm
# or: scripts/device-form-audit.ps1   (adds wake-armed + catalog checks, prints a verdict)
```

`DeviceForm = 0x2E (46)` means Windows classifies the device as a **gaming handheld**
(MS Learn DeviceForm: 46 = *"portable gaming device, battery powered with the main input
method being gamepad"*; 4 = **Notebook**). That classification enables
`Feature_Servicing_GamingHandheldPowBtnFilter` (**ID 61200493**), whose kernel handler
`PopPowerAggregatorHandleActiveIntent` rejects wake "active intents" from everything except
the physical power button — producing **this chapter's exact symptom with a healthy HID
stack and a textbook-correct suppression state machine**.

Not hypothetical: on the GA403WR (Dec 2026) this was the answer *after* weeks of
suppression/PEP/WNF decompilation — and **this skill's Chapter 4 already recorded
`DeviceForm = 46` on that same machine** for the game-settings symptom. Any DeviceForm /
handheld finding anywhere in this skill must be cross-checked against Chapter 10, and any
power-button-only wake report against Chapter 4. That cross-check is the miss this chapter
was written to prevent.

Full case, tool forensics, revert procedure and the FSE-toggle trade-off:
`references/gaming-handheld-deviceform-misclassification.md`.

### Step 0 — Ask which input classes fail FIRST (this gates the whole investigation)

One question decides which half of this chapter applies: **is it only the Bluetooth mouse, or does the touchpad / built-in keyboard also fail to bring the display back?**

- Only the BT device → per-device wake arm / BT stack (Steps 1–4 below).
- **Every input class dead, only the power button works → stop. It is not a device problem.** Go to Step 5 (Modern Standby session forensics + input suppression). Doing the `wake_armed` / Device Manager / BT-driver work first is wasted effort and produces confident-but-wrong conclusions — this exact mistake happened in the 26H2 case: a five-item BT fix ladder was presented, then the user revealed the touchpad also failed and the whole ladder was moot.
- Also ask **lid open or closed**: clamshell + external monitor is documented by-design suppression with no fix (Step 3, third row).

**Then build the complete change ledger before attributing anything.** Feature updates almost never arrive alone: in the 26H2 case the OS packages flipped to Installed at 04:46:51, **90 seconds after an ASUS ACPI/SCI driver bump** plus six OEM service start-type flips, and a tray EC tool had been writing to the power path all along. Three successive theories (BT wake arm → input suppression → "26H2 did it") were each built on the first visible variable, and all three were wrong. Enumerate everything in one read-only pass first:

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; Id=7045,7040; StartTime=<update day>}   # 7045 new service, 7040 start-type flip
Get-ChildItem 'C:\Windows\System32\DriverStore\FileRepository' -Directory | ? { $_.LastWriteTime -gt (Get-Date).Date }
(New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher().QueryHistory(0,20) | Select-Object Date,Title
Get-HotFix | Sort-Object InstalledOn -Descending | Select-Object -First 6 HotFixID,InstalledOn
```
Plus any tray EC-control tool's own log (Step 8). Put the ledger in the report as a timestamped table — it is the thing that prevents the theory thrash, and it is what makes "two variables changed in one reboot" visible before you commit to a culprit.

### Step 1 — The 6-command probe set (all read-only)

```powershell
powercfg /a                                   # which sleep states even exist
powercfg -devicequery wake_armed              # what is armed RIGHT NOW
powercfg -devicequery wake_programmable       # what Windows will even OFFER wake for
powercfg /q SCHEME_CURRENT SUB_VIDEO          # VIDEOIDLE  (display-off timeout)
powercfg /q SCHEME_CURRENT SUB_SLEEP          # STANDBYIDLE / HIBERNATEIDLE / RTCWAKE
Get-HotFix | Sort-Object InstalledOn -Desc | Select -First 6
```
Then the event side (raw XML, never the rendered message):
```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Power-Troubleshooter'} -MaxEvents 8 | ForEach-Object { $_.ToXml() }
Get-WinEvent -FilterHashtable @{LogName='System'; Id=42,107} -MaxEvents 20    # sleep enter / resume
Get-WinEvent -FilterHashtable @{LogName='Setup'} -MaxEvents 6                 # "Package KB… changed to Installed state"
```

### Step 2 — Read it in this order

1. **`wake_programmable` is the authoritative list.** It is the complete set of devices Windows will *offer* wake for. If the Bluetooth adapter / BLE HID node is absent from **both** `wake_armed` and `wake_programmable`, there is no BT wake path at all — the Device Manager **Power Management tab is missing on that device**, and no click will ever wake the machine. That is the smoking gun; don't chase drivers before confirming it.
2. **`/a` tells you which state the user is actually in.** Most modern laptops: `Standby (S0 Low Power Idle)` only — no S1/S2/S3, no Hybrid Sleep. On S0, wake is governed by the HID's wake arm + the BT controller staying powered, not by BIOS.
3. **Timeouts are hex seconds, and AC ≠ DC** — decode them before theorising. Worked example (G14 GA403, 26H2): `VIDEOIDLE` 0xb4 = 180 s both; `STANDBYIDLE` AC 0 (never) / DC 180 s; `HIBERNATEIDLE` AC 0 (never) / DC 0x708 = 1800 s. Consequence: **on AC there is no hibernate leg at all**, so a failure that reproduces plugged in cannot be a hibernate problem.
4. **Distinguish "never armed" from "hibernate" from "clamshell suppression"** (next section).
5. **Correlate onset with the feature update** — Setup log Event 2 `Package KB… was successfully changed to the Installed state` gives the exact install time (`Get-HotFix` only gives a date). Note 26H2 still reports inbox driver versions as `10.0.26100.x` (shared servicing branch), so a "26100" driver string is NOT evidence the update didn't land.

### Step 2b — Wake permission can be silently *lost*; diff `wake_armed` against history

A short `wake_armed` list is not automatically normal on a laptop. The fastest way to turn it into a finding is to compare it with the machine's own history:

1. Tally 507 exit reasons per day (command below). If `Input Touchpad` / `Input Keyboard` exits appear *before* the break date, those devices **were** wake-armed then.
2. Read `wake_armed` now. A device that (a) appears in that historical tally, (b) is **absent** from `wake_armed` today, and (c) is present in `wake_programmable` has **lost its wake permission** — still capable, just not allowed.

That combination is the fingerprint of **device re-enumeration**, which is what an OEM driver package install does: it recreates the HID nodes and resets **both** device power policies in one go — the sleep policy (*"Allow the computer to turn off this device to save power"*, `MSPower_DeviceEnable`) **and** the wake policy (*"Allow this device to wake the computer"*). They are separate settings; changing the sleep policy does nothing for wake, so the `MSPower_DeviceEnable` experiment in Step 9's ledger can neither confirm nor refute a lost wake arm.

Per-day exit tally (no elevation; `-split` avoids the rendered-message trap):

```powershell
Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';Id=507;StartTime=(Get-Date).AddDays(-14)} |
  ForEach-Object {
    $r = ($_.Message -split "`n" | Where-Object { $_ -match 'Reason' } | Select-Object -First 1)
    $_.TimeCreated.ToString('MM-dd') + '  ' + ($r -replace '.*Reason:\s*','').Trim()
  } | Group-Object | Sort-Object Name | Format-Table Count,Name -Auto
```

Re-arm lever (elevated, reversible; names must match `wake_programmable` output character-for-character — `powercfg` exposes no InstanceId mapping):

```cmd
powercfg -deviceenablewake "ASUS Precision Touchpad"
powercfg -deviceenablewake "Microsoft Input Configuration Device"
powercfg -devicedisablewake "<same name>"     :: revert
```

**Untested as of Oct 2026** — the GA403 run ended before the re-arm was tried, so treat it as a test, not a fix. Pass/fail is the Step 6 metric: after arming + one display timeout, the session must exit on `Input Touchpad` / `Input Keyboard`. Record it in the ledger either way. Caveats: BT/BLE HID nodes normally appear in **neither** list (no BT wake path exists to re-arm), and `HID-compliant mouse (003)` is a **global device index**, not a list position — check which node actually has a Power Management tab before claiming a specific mouse is armed.

### Step 3 — The three causes, and what separates them

| Cause | Tell | Fix |
|---|---|---|
| **Wake arm / wake capability gone** (feature update re-stages the HID + BT stack) | device missing from `wake_programmable`; no Power Management tab; `WakeSourceType=0` in the wake event | re-arm if the option exists; else driver refresh or USB path |
| **Hibernated, not asleep** | `HiberPagesWritten` > 0 + `HiberWriteDuration`/`HiberReadDuration` in Power-Troubleshooter Event 1; `HIBERNATEIDLE` DC non-zero | hibernate cannot be woken by any HID — power button only (documented ASUS/MS behaviour). Set `HIBERNATEIDLE` DC → 0 if unacceptable |
| **Clamshell input suppression** (25H2+, by design) | wakes with lid open, dead with lid closed + external monitor, *even when `wake_armed` lists the device* | none — Microsoft's own answer: use the power button or a USB input device. Don't burn time on drivers |
| **Handheld device-form misclassification** (Step −1) | `DeviceForm = 0x2E`; **every** input class dead including lid-open, on AC and DC; `wake_armed` can look normal; suppression levers (`EnableInputSuppression`, lid action, `IgnoreLidState…`) change nothing | `DeviceForm = 4` + reboot. Costs the Settings › Gaming "Full screen experience" toggle (gated on 46) — see the reference for the trade-off |

### Step 4 — Deeper per-device probes (when the lists are ambiguous)

```powershell
# power-management / wake flags per device
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable      | % { $_.InstanceName + '=' + $_.Enable }
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceWakeEnable  | % { $_.InstanceName + '=' + $_.Enable }
# driver-reported capability blob (CM_POWER_DATA)
Get-PnpDeviceProperty -InstanceId '<InstanceId>' -KeyName 'DEVPKEY_Device_PowerData'
```
`CM_POWER_DATA` layout (56 bytes, `PD_Size` 0x38): offset 0 size, 4 most-recent state, **8 `PD_Capabilities`**, 12/16/20 D1/D2/D3 latency, 24 `PD_PowerStateMapping[7]`, **52 `PD_DeepestSystemWake`**. Capability bits: `0x01` D0, `0x04` D2, `0x08` D3, `0x10` wake-from-D0, `0x40` wake-from-D2, `0x80` wake-from-D3. `PD_DeepestSystemWake`: 1 = Working (S0 only), 5 = Hibernate. In the 26H2 case the ASUS touchpad reported 0x89 / deepest 5 (armed, wakes from deep states) while every mouse node reported deepest 1 — the asymmetry that explains which device gets armed.

### Step 5 — ALL input dead? Read the Modern Standby session records (506/507), not 42/107

`Kernel-Power 42/107` only fire on hibernate / API-requested sleep — they say nothing about a screen-off standby session. **Modern Standby logs 506 (enter) / 507 (exit)** with a rich EventData block, and that block is the diagnosis:

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=506,507; StartTime=(Get-Date).Date} |
  Sort-Object TimeCreated | ForEach-Object {
    $x=[xml]$_.ToXml(); $d=@{}; $x.Event.EventData.Data | ForEach-Object { $d[$_.Name]=$_.'#text' }
    $_.Id.ToString() + ' ' + $_.TimeCreated.ToString('HH:mm:ss') + ' reason=' + $d.Reason +
      ' sleepEntered=' + $d.SleepEntered + ' screenOff=' + $d.ScreenOffDurationInUs +
      ' drips=' + $d.DripsResidencyInUs + ' inSupp=' + $d.InputSuppressionActionCount +
      ' pwrBtnSupp=' + $d.PowerButtonSuppressionActionCount + ' monOn=' + $d.MonitorPowerOnTime }
```

| Field | Meaning |
|---|---|
| `SleepEntered=false` + `DripsResidencyInUs=0` + `ScreenOffDurationInUs == ActiveResidencyInUs` | **screen off but fully ACTIVE** — no DRIPS, no sleep. This is why the user's "it doesn't sleep, it's just the screen" is usually correct; believe it, and stop theorising about hibernate |
| `InputSuppressionActionCount` / `PowerButtonSuppressionActionCount` > 0 | the power manager **saw and discarded** input (and/or the power-button action). This is the smoking gun for the "nothing wakes it but the power button" class |
| `MonitorPowerOnTime` (µs) | display-path latency at session exit. 0.66–1.1 s = the panel comes back fine once Windows *decides* to wake → **rules out GPU/DWM/panel-relight theories** without any driver work |
| `LidOpenState` / `ExternalMonitorConnectedState` | the documented input-suppression preconditions; capture them per session so you can show the doc conditions are or aren't met |

Then read the knob itself (read-only):

```powershell
Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' |
  Select-Object EnableInputSuppression,EnablePowerButtonSuppression,HibernateEnabledDefault
```

`EnableInputSuppression=1` (the default) plus suppression counters firing is the whole answer. MS docs (`windows-hardware/customize/power-settings/power-controls-enableinputsuppression`): `1` = enable (default), `0` = disable; intended for *clamshell with no external display*; since 24H2 it also evaluates on AC and suppresses the power-button action. **Observed (26H2, G14 GA403): suppression firing with lid OPEN and an external monitor connected — i.e. the documented preconditions were not met.** Treat the doc conditions as intent, not as a gate.

Fix (elevated + reboot, reversible; tell the user the trade-off — a jostled BT mouse in a bag will wake the machine again):

```cmd
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Power" /v EnableInputSuppression /t REG_DWORD /d 0 /f
reg add "HKLM\SYSTEM\CurrentControlSet\Control\Power" /v EnablePowerButtonSuppression /t REG_DWORD /d 0 /f
```
**Verify after reboot with the Win32k flag, not the counters** (Step 5b): 700 must stop appearing at idle screen-off **and** the sleepstudy exit reason must become `Input Mouse`.

**⚠️ Observed outcome (26H2, G14 GA403, Oct 2026): silencing the flag was NOT enough.** After `EnableInputSuppression=0` + reboot, `Win32k 700/701` dropped to **zero for the whole boot** (previously a pair at every screen-off, 90 in one day) — and the very next standby session still exited on **`Power Button`**. The user's report was the tell: the wired mouse now produced the Windows **"ding"** while the panel stayed dark, i.e. **input reached the OS and the display still didn't light**. So model this as **two stacked layers**: suppression (Step 5b) decides whether Win32k discards input; a *second* fault decides whether an input that does get delivered actually powers the panel. When the flag is silent and the panel is still dark, stop changing registry values and go to **Step 5c**. Keep the `EnableInputSuppression=0` change in place **only while it is being tested** — and treat a symptom change in the *wrong* direction as a result, not a partial win. In this case, after the reboot the user reported the fast wake path had got **worse**: a click in the first seconds after screen-off no longer woke the panel either (the wired mouse still chimed), i.e. the flip traded one failure mode for another. It was reverted to `1` on request and the temp artefacts removed. So `EnableInputSuppression=0` is a *diagnostic*, not a fix: revert it unless it demonstrably restores `Input Mouse` exits, and revert it the moment the user says the behaviour is worse.

**⚠️ Suppression counters are NOT authoritative — in either direction.** `InputSuppressionActionCount` / `PowerButtonSuppressionActionCount` in 507 track *suppression actions taken*, not whether suppression is engaged. In the 26H2 case they read **0 on every failing session** (including a 27-minute session in which the user typed and clicked repeatedly) *while Win32k was asserting `INPUT_SUPPRESS_REQUEST=1` for the entire screen-off*. A first reading of those zeros was used to declare input suppression "refuted", which cost several rounds of wrong conclusions. Never rule suppression in or out from the counters — go to **Step 5b** and read the Win32k flag.

### Step 5b — THE authoritative flag: Win32k 700 / 701 (`INPUT_SUPPRESS_REQUEST`)

The power manager's suppression decision is mirrored by **Win32k** — a different provider from `Microsoft-Windows-Kernel-Power`, so it is **invisible to any query filtered on the power provider**. That single fact hid the answer for five rounds in the 26H2 case (it was only found by dumping *all* System events in the failure window).

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Win32k'; Id=700,701} -MaxEvents 12 |
  Sort-Object TimeCreated |
  ForEach-Object { $_.TimeCreated.ToString('dd-MM HH:mm:ss.fff') + ' Id=' + $_.Id + ' | ' + $_.Message }
```

- **700** = `Power Manager has requested suppression of all input (INPUT_SUPPRESS_REQUEST=1)`
- **701** = `Power Manager has not requested suppression of all input (INPUT_SUPPRESS_REQUEST=0)`

While 700 is in force Win32k discards keyboard / mouse / touchpad **above** the device layer: device power settings, wake arming, `MSPower_Device*`, drivers and OS version are all irrelevant, and only the Power Manager's power-button path still works. That is exactly the shape of "every HID input dead, power button fine, nothing I revert changes it".

How to read it:

1. **Pair each 700 with the Kernel-Power 506 that follows within ~10 ms.** Worked example: `15:34:21.350 Win32k 700` → `15:34:21.361 Kernel-Power 506 (Idle Timeout)` → 47 s of dead input → `15:34:47.960 Kernel-Power 507 (Power Button)` → `15:34:47.974 Win32k 701`. Suppression is held for the *whole* screen-off period, not just at entry.
2. **Day-group the 700s and find the first occurrence to the millisecond — that is the cutover.** Then reconcile it against the change ledger (Step 0). 26H2 case: 4–20 events/day on Oct 11/12/17/18, all coinciding with hibernate transitions; **90 events on Oct 27, the first at `04:46:51.891`** — the same millisecond as the first Modern Standby entry after the update reboot, and the flip-window dump shows `Win32k 700 ×2` immediately preceding `Kernel-Power 566 (SessionUnlock)` + `506 (Idle Timeout)`.
3. **Separate normal from regression.** 700/701 *should* appear on real hibernate/sleep transitions. The regression signature is 700 firing on an ordinary 3-minute **display timeout** (`506 Reason: Idle Timeout`), repeatedly, plus a 10–20× jump in daily event count.
4. **The documented preconditions are not a gate.** MS says suppression is for clamshell (lid closed + no external display) and is disengaged when lid-close action is "Do nothing". In the failing 26H2 sessions `LidOpenState=true` **and** `ExternalMonitorConnectedState=true` every time — the conditions were demonstrably not met and suppression still engaged. So "the docs say it shouldn't apply" never refutes the flag; read the flag.

Fix lever and the two-part verification are in Step 5 (`EnableInputSuppression=0`). Require **both** signals after reboot: Win32k 700 no longer appears at idle screen-off (it may still appear on hibernate — expected), **and** the sleepstudy exit reason becomes `Input Mouse` instead of `Power Button`. One alone is not proof.

Full evidence trail, day-grouped counts, and the exact fix-window dump: `references/win32k-input-suppression-resolution.md`.

### Step 5c — Flag silent, panel still dark? Run the live display-wake probe (splits power-manager vs display-driver)

Once input demonstrably reaches the OS (ding / keystroke accepted) and the panel still doesn't light, the remaining fork is **three-way**, and no event log separates it. Fire three OS-level wake attempts yourself, spaced 8 s apart, and see which one lights the panel:

| Test | Call | Lights the panel ⇒ |
|---|---|---|
| **A** power-request path | `SetThreadExecutionState(ES_CONTINUOUS \| ES_DISPLAY_REQUIRED)` held ~6 s | the power manager's display-on path works → the fault is that real input never triggers it |
| **B** monitor-on broadcast | `SendMessage(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, -1)` | the display/GPU path works → fault is above it |
| **C** synthetic input | `mouse_event(MOUSEEVENTF_MOVE, 3, 3, …)` ×2 | the OS input→display path works → **real devices** aren't reaching it |

Run it unattended so the user doesn't have to time anything: wait until `GetLastInputInfo` reports ~185 s idle (panel genuinely dark), then A → B → C, logging a timestamp and the newest Kernel-Power **507** after each step (a new 507 = a session exit, with its exit reason attributable to that step). Ready-made: **`scripts/display_wake_probe.ps1`** — launch it elevated and leave the machine alone for ~4 min; it writes `%TEMP%\display_wake_probe.log`.

```bash
# from WSL: encode as UTF-16LE base64 to dodge quoting entirely (see Pitfalls → -EncodedCommand)
python3 -c "import base64;print(base64.b64encode(open('/home/<u>/.hermes/skills/windows/windows-debugging/scripts/display_wake_probe.ps1','rb').read().decode().encode('utf-16-le')).decode())" > /tmp/enc.txt
powershell.exe -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-EncodedCommand','$(cat /tmp/enc.txt)'"
```

Interpretation: **A lights it but C doesn't** → devices are not generating wake/delivery (device/EC/firmware class → Step 9). **Nothing lights it, including C** → the display-on path itself is dead at that moment (GPU/panel power sequencing) → iGPU/dGPU driver or firmware, and the panel really is *not* being powered, which contradicts the `MonitorPowerOnTime` evidence and means the two paths diverge — say so explicitly rather than picking a culprit.

**Do not escalate to a full WPR capture.** `wpr -start Power -start DesktopComposition -start GPU -filemode` produced a **4 GB ETL in ~4 minutes** on this machine; `tracerpt … -of EVTX` then ran >20 min and ballooned past 3.7 GB before being killed. Multi-profile WPR filemode is a trap for a 60-second question. If a trace is genuinely required, use `logman` with **two providers only** (`Microsoft-Windows-Kernel-Power` + `Microsoft-Windows-Win32k`, level 5) for ≤90 s, or prefer the probe above.

### Step 6 — `powercfg /sleepstudy`: the exit reason per session (the cleanest instrument in this chapter)

This is the one that settled the 26H2 case. It needs elevation and writes an HTML report whose embedded JSON lists **every Modern Standby session with the reason it ended** — `Input Mouse`, `Input Touchpad`, `Input Keyboard`, `Power Button`, `Transition To Sleep`, `AC/DC Display Burst`, `Unknown`. That turns "input feels dead" into a dated before/after fact.

```powershell
# elevated, from WSL (one UAC prompt; also grabs requests + energy in the same step)
powershell.exe -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-Command','powercfg /sleepstudy /output C:\Users\<u>\AppData\Local\Temp\ss.html; powercfg /requests | Out-File -Encoding utf8 C:\Users\<u>\AppData\Local\Temp\req.txt; powercfg /energy /output C:\Users\<u>\AppData\Local\Temp\en.html /duration 15'"
```

Then read it with `execute_code` (the file is ~4 MB; do NOT dump it into context): find `"ScenarioInstances":`, bracket-match the array, `json.loads`, and print `EntryTimestampLocal / ExitReason / EnterReason / Duration` for `Type == 1` rows (group by date to get the before/after table). Faster: run `scripts/sleepstudy_exit_reasons.py <ss.html>` from this skill — it prints the per-session table **and** a per-day exit-reason tally, and flags a clean cut-over date automatically. Recipe and the real output: `references/wake-from-standby-forensics.md` → "Round 3".

Interpretation:
- **Exits are `Input Mouse/Touchpad/Keyboard` before an update and `Power Button` for every session after it** → the OS stopped treating HID input as a wake source at that boundary = an OS-level regression on this platform. Not a setting, not a device, not a driver you can re-arm. Options are: re-register HID wake (toggle `powercfg -devicedisablewake/-deviceenablewake`, disable USB selective suspend), roll back the feature update (reversible, ~10-day window — but a rollback is a **bisect step, not a cure**; see the negative result in Step 7), or live with it + Feedback Hub with the before/after table.
- **Display-timeout standby entry is normal — don't concede a false baseline.** *"It wasn't entering S0 just because the display was off"* is usually untrue: this GA403 ran 9–15 entries/day (Oct 14–19) and every pre-break session exited on input — only the **exit reason** changed. Show two tables side by side before engaging with the premise: 506 count per day (`Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-Power';Id=506;StartTime=(Get-Date).AddDays(-14)} | % { $_.TimeCreated.ToString('yyyy-MM-dd') } | Group-Object | Sort-Object Name`) plus the Step 2b exit tally. "It always slept and stopped exiting on input" is a different investigation from "it started sleeping".
- **`powercfg /requests` all `None`** in the same step rules out a blocker holding the machine awake.
- **`powercfg /energy`** adds two useful side findings for free: which HID nodes never enter USB selective suspend, and `Power Policy: Sleep timeout is disabled (Plugged In)`.

### Step 7 — Corroborate publicly, then roll back if nothing matches (the certain restore)

Before telling the user to wait for a patch, spend five minutes proving nobody has already documented it — and get the rollback identity right in the same pass.

**Corroboration (works for brand-new feature updates):**
- **Version known-issues table** — `learn.microsoft.com/en-us/windows/release-health/status-windows-11-<version>` (DOM-scrape recipe in Pitfalls). "No entry about wake/display" is a citable finding.
- **Microsoft content search API** — `https://learn.microsoft.com/api/search?search=<terms>&locale=en-us&$top=15` returns docs *and* Q&A threads as JSON; this is how the authoritative `Modern Standby Wake Sources` page surfaced. Far better than a generic web search for this domain.
- **GitHub issues API** — `https://api.github.com/search/issues?q=repo:<owner>/<repo>+<version>` (unauthenticated is fine). For ASUS this means `seerge/g-helper` and `ntd252/windows-sleep-fix-g14`: same-model reports show up here days before anywhere else.
- **Reddit / elevenforum / ASUS ROG forum are bot-walled** (curl gets "Blocked" / Cloudflare "Just a moment"). Don't fight them — cite the search-engine snippet, or read the vendor FAQ / release-health page directly.
- Expect nothing: the 26H2 case was 6 days after GA and the only same-model hit was a *different* symptom (g-helper #6241, GA403WR freezes, fixed by disabling G-Helper's CPU temp limit — worth mentioning because a user running G-Helper should exit it fully as a free test before any rollback).

**Rollback identity — check this BEFORE quoting a scary rollback:**
Recent feature updates (25H2 / 26H2 on a 24H2 base) ship as an **enablement package**, not an in-place upgrade: same codebase, feature switch flipped. Rollback = uninstall + one reboot, no app reinstall, and re-enabling later is equally quick. Enumerate read-only, no elevation:

```powershell
Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\Packages' |
  Where-Object { $_.PSChildName -match 'Enablement|<build-number>|KB<nnnnnnn>' } |
  Select-Object -ExpandProperty PSChildName
```
26H2 example: `Microsoft-Windows-Ge-Client-Server-26300-Version-Enablement-Package~31bf3856ad364e35~amd64~~10.0.26100.9544` (+ `…-Payload-Package`), LCU `Package_for_KB5121794~31bf3856ad364e35~amd64~~26100.9544.1.2`.

Restore paths, in order — and **check `Test-Path C:\Windows.old` first**: if it's `False` the update was servicing-based, so *Settings → System → Recovery → "Go back"* will not exist at all and you should not send the user there. For an enablement package the real ladder is: **Settings → Windows Update → Update history → Uninstall updates** → the feature-update/KB entry → reboot; then `DISM /Online /Remove-Package /packagename:<Package_for_KB…>` if the entry is missing (DISM can refuse with `0x800f0825` for enablement packages); then **System Restore** — feature-update installs leave a restore point named **"Windows Modules Installer"** stamped at the install start (here 04:08 vs the 04:46 reboot), which predates the update and is a working fallback (`Win+R` → `rstrui`). Verify the package identity read-only with `dism /online /get-packageinfo /packagename:<name>` → `Release Type : Feature Pack`, `Install Client : UpdateAgentLCU`, `Restart Required : Possible`. Stop the re-offer with pause-updates, or the supported deferral `HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate` → `TargetReleaseVersion=1`, `TargetReleaseVersionInfo="25H2"` (+ `ProductVersion="Windows 11"`).

**⚠️ Before you blame the OS, check whether an OEM ACPI/EC driver changed in the SAME reboot.** In the 26H2 case a second variable landed four minutes before the OS packages flipped to Installed: **ASUS System Control Interface v3 `asussci2.inf` 3.1.70.0 → 3.1.72.0** (driver dated 14 Sep 2026), which installs `ATKWMIACPIIO` (`AsusWmiAcpi.sys` — the ASUS WMI/ACPI kernel bridge), the `AsusSAIO` service, and re-registers six ASUS services. An EC/ACPI bridge driver is at least as plausible a cause of lost input wake as the OS, and it is **far cheaper to test**:

1. Device Manager → **System devices** → *ASUS System Control Interface v3* → Properties → **Driver** → **Roll Back Driver** (the previous package is retained in `DriverStore\FileRepository`, so the button is live) → reboot.
2. Retest (screen timeout → one mouse click) and re-run sleepstudy.
3. Only if that fails, do the OS rollback. If it works, pin the driver (`Do not include drivers with Windows Updates`) so WU doesn't re-push it.

Detection, all read-only:
```powershell
Get-ChildItem 'C:\Windows\System32\DriverStore\FileRepository' -Directory | ? { $_.Name -match 'asus' } |
  % { $_.Name + '  ' + $_.LastWriteTime }          # pick INF dirs whose LastWriteTime == update day
Get-PnpDevice -Class System | ? { $_.FriendlyName -match 'ASUS' } | % {   # what is actually bound
  (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion','DEVPKEY_Device_DriverInfPath').Data -join ' / ' }
Get-WinEvent -FilterHashtable @{LogName='System'; Id=7045,7040; StartTime=<update day>}   # 7045 = service installed, 7040 = start-type flip
```
Fingerprint seen here: `asussci2 3.1.72.0` staged 04:45:22 → six ASUS services flipped disabled→auto 04:45:23 → `AsusSAIO` installed 04:46:49 → OS packages Installed 04:46:51 → services flipped back to disabled 04:47 (debloat re-applying). **Two variables in one reboot is exactly when a single-variable "the update did it" verdict is untrustworthy** — say so in the report rather than discovering it three rounds later.

Also worth enumerating before offering restore points (needs elevation, and a feature-update install always leaves one): `Get-ComputerRestorePoint | Select CreationTime,Description` — the **"Windows Modules Installer"** point stamped at install start is the clean fallback target for a servicing feature update, since `C:\Windows.old` won't exist.

**Pass/fail after rollback:** let the display time out once, re-run sleepstudy, and require the session to exit on `Input Mouse` again. Anything else and the update (or driver) wasn't the variable.

**Observed outcome (26H2 → 25H2, G14 GA403, Oct 2026): the rollback came back NEGATIVE.** The uninstall worked cleanly — `DisplayVersion 26H2/26300.9711` → `25H2/26200.9711`, the `26300` feature pack and `Package_for_KB5121794` gone from DISM — and input wake stayed dead. Report a negative rollback as a result, not a failure: it removes the OS from the ledger, and the remaining suspects are the OEM ACPI/SCI driver plus any EC-control tool. Never present "roll back the update" as the fix until the bisect confirms it.

### Step 8 — EC-control tray tools write to the power path (G-Helper et al.)

Any utility that talks to the ASUS EC — G-Helper, Armoury Crate, vendor "optimisation" services — is a first-class suspect in a wake regression, because it writes to exactly the subsystem that gates input wake. Its log is a free, read-only witness:

```bash
# %APPDATA%\GHelper\log.txt
grep -nEi "app launched|clamshell|lid|monitor power|sleep 19B6|wake" "$APPDATA/GHelper/log.txt" | tail -60
```

What the 26H2 case showed in that log:

| Log line | Meaning |
|---|---|
| `Sleep 19B6\|63: 5A-BA-C5-C4-00` immediately after every `Monitor Power Off` | the tool sends an **EC sleep opcode at each screen-off** — the only software still touching the power path every cycle |
| `Changed Lid Action to 0/1` + `Engaging/Disengaging Clamshell Mode` | it rewrites the Windows lid-close action, i.e. the exact input-suppression precondition (`toggle_clamshell_mode` in `config.json`) |
| `App launched: <model> :<version>` | version history — proves whether the tool itself changed (here `0.288.0.0` unchanged since before the break) |
| `SlashWakeUp: …` + `Monitor Power On` | the tool re-initialises on wake; presence here confirms it is alive and reacting |

Cheapest possible test, no reboot: **quit the tray tool fully (tray → Quit, not minimise), then one display timeout.** Then, if it is implicated, update it (same-model GitHub issue `seerge/g-helper#6241` fixed a 26H2 freeze by disabling G-Helper's CPU temp limit — these tools do break against new OS builds).

**OEM driver triage — diff the binaries before blaming the bump.** A driver version bump 90 s before an OS install is a plausible co-victim, but check whether any code actually changed: same `.sys` size + a string-set difference consisting only of build timestamps ⇒ a recompile, not a functional change ⇒ weak suspect, keep it as the second variable rather than the first.

```python
# WSL, over /mnt/c/Windows/System32/DriverStore/FileRepository/<pkg>/…
# extract printable ASCII + UTF-16 strings, diff the sets, filter for power/wake/HID terms
```

In this case `AsusWmiAcpi.sys` was byte-different in all three versions but identical in size and identical in strings apart from `20260819…` → `20260914…`: recompiled only. That downgraded the ASUS SCI 3.1.72.0 theory without needing a reboot — do this before spending one.

### Step 9 — When every software revert comes back NEGATIVE: display-topology clue, then non-revertable state

This is the road the 26H2 case went down *before* the real cause was found — and it is worth keeping, because it is what a well-run elimination sequence looks like when the actual mechanism is invisible to your filters. **Do Step 5b first**: three reverts were spent here while `Win32k 700` was firing at every screen-off, unseen because every query had been filtered to the power provider. The steps below remain the right way to eliminate variables, and they are what narrowed the field to "nothing revertable in software, and no hardware/firmware step was justified yet".

Three reverts, three negatives: feature update uninstalled (build 26300 → 26200), OEM ACPI/SCI driver rolled back 3.1.72.0 → 3.1.70.0 (`oem76.inf` → `oem68.inf`, verified via `DEVPKEY_Device_DriverInfPath`), tray EC tool quit entirely — and the next standby session after each one still exited on `Power Button`. Deliver that as a *result* (a table of eliminated variables + the test that eliminated each), not as an apology; the user is tracking it and a clean negative is what makes the next hypothesis credible.

**Ask when inside the screen-off period the input stops working.** The single most useful user observation of the whole case was: *"the wake issue starts only after the external monitor stops receiving signal — before that a mouse click wakes it."* That is not an input-handling symptom, it is a display power / topology symptom:

- Display timeout fires → both panels DPMS off; for the first seconds the external monitor is still synced, so HID wake works.
- The monitor then enters its own standby and drops sync/HPD → the display topology collapses.
- From then on the "turn display on" request from HID has no live output to land on, while the power button forces a full mode-set which rebuilds the topology.

So on a hybrid split (internal panel on the iGPU, external on the dGPU) a dead external leg can present as "no input wakes the laptop". Confirm the topology is currently intact, read-only:

```powershell
Get-PnpDevice -Class Monitor | % { $a=Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_LastArrivalDate','DEVPKEY_Device_LastRemovalDate' -EA SilentlyContinue
  $_.FriendlyName + ' :: ' + (($a | % { $_.KeyName.Split('.')[-1] + '=' + $_.Data }) -join '  ') }
& 'C:\Windows\System32\nvidia-smi.exe' --query-gpu=display_active,pstate,power.draw --format=csv,noheader
```
No `LastRemovalDate` entries + `display_active=Enabled` = nothing was unplugged, so the failure is inside the power-down/up handshake rather than a real disconnect.

Isolation test, 3 minutes and no settings: **unplug the external monitor, let only the internal panel time out, click the mouse.** Wakes reliably → external monitor / DPMS leg (next lever: monitor OSD "Auto Power Off = OFF"/DPMS so the link never drops). Still dead → internal/iGPU leg (then check the iGPU driver age — this machine's AMD driver was 16 months older than the OS build).

**Then move to state a reboot does not clear.** A Windows *restart* keeps the embedded controller powered and its RAM/registers latched, so anything the update's reboot left in the EC survives every OS revert, every driver rollback and every subsequent boot. That is the best available explanation for "we reverted everything and nothing changed", and the EC is also what arbitrates power-button-vs-HID wake plus panel power sequencing — matching a power-button-only symptom exactly.

```text
Shut down (Start → Shut down, NOT Restart)
Unplug charger + every display/USB-C cable
Hold the power button 40 s
Plug back in, boot, let the display time out, click the mouse
```
Retest with sleepstudy (Step 6) — `Input Mouse` exit = cleared latch. If the drain does not clear it, the remaining lever of the same class is firmware: check BIOS/EC against the vendor's latest (GA403WR here: installed `309`, vendor shipped `310` on 2026-07-22).

**One co-suspect to clear in the same pass** — repeated user-mode-driver failures on the vendor HID collection:

```text
Kernel-PnP 219   \Driver\WUDFRd failed to load.  Device: HID\VID_0B05&PID_19B6&Col03  Status: 0xC0000365   (6×/day, once per boot/wake)
```
That is the ASUS vendor HID collection failing to initialise on every wake — a documented GA403WR defect (`ntd252/windows-sleep-fix-g14`). Fix: Device Manager → View → *Devices by connection* → the **USB Input Device** under the ASUS keyboard → Power Management → uncheck *"Allow the computer to turn off this device to save power"* → reboot. Cheap, reversible, and it removes the HID-wake stack from the suspect list either way. (Tested here: **no effect** on the wake failure — keep it in the ledger, not the fix list.)

### Step 10 — Every software lever negative? Call it the platform class, then mitigate or escalate

Once the sequence *feature-update rollback → OEM ACPI/SCI rollback → tray EC tool quit → HID power-management
off → input-suppression off* has all come back negative, **stop treating this as a configurable Windows bug.**
Six clean negatives mean the fault is below every configurable layer, in the platform's S0ix + dGPU power
sequencing (BIOS/EC + GPU driver). That is now a citable industry class, not a mystery:

- GA403 (G14) / GU605 (G16) 2025 + RTX 50-series laptop GPUs crash/hang around **Connected Standby and MUX
  transitions** (`nvlddmkm.sys`, `0x113`, `0x133`); the only user-found workaround is forcing legacy S3; ASUS was
  formally asked for *"a BIOS update … that correctly implements S3 sleep support as a fallback"*.
- Sibling GA403s on BIOS 310 report the dGPU **dropping off the PCIe bus** (`pciehp: Link Down`, Xid 79), recovered
  only by full power-off.
- The tell that it is this class and not an input problem: **`DripsResidencyInUs=0` while the panel is dark**
  (the platform never completes the low-power transition), exit only via the EC power button, zero display-driver
  resets, and armed HID devices that produce no wake.

**⚠️ Hard constraint on this machine: never propose S3 / `PlatformAoAcOverride`.** User, verbatim: *"I know s3
sleep state is not supported on this device and it can break other things. Its risky !"* `powercfg /a` agrees
(firmware does not support S3). Do not re-litigate it because a vendor thread prescribes it.

Remaining ladder — offer exactly these three, and nothing else:

| # | Option | Cost / risk |
|---|---|---|
| 1 | **Mitigate:** `powercfg /change monitor-timeout-ac 0` + `-dc 15` — the dead state is only entered on display timeout, so never enter it | zero risk, reversible with the same command; panel stays lit on AC |
| 2 | **Firmware:** BIOS/EC to the vendor's latest (GA403WR: installed 309, shipped 310) | needs explicit user go-ahead, never on battery |
| 3 | **Escalate:** vendor case citing the specific thread IDs + the sleepstudy before/after table | no risk, vendor-dependent |

Full source list, quoted thread text, the machine's before/after table and the access notes for each walled
forum: `references/ga403-modern-standby-platform-class.md`.

**Cleanup before you hand off.** A killed `tracerpt` keeps its output `.evtx` open — it grew to **5.3 GB** after
the job was killed and `rm` silently failed on the lock. `Get-Process tracerpt | Stop-Process -Force`, wait ~2 s,
then delete; also remove your probe logs and `powercfg /sleepstudy` HTML from `%TEMP%` so the machine is left as
found.

### Step 10b — Make the transition failure machine-readable: `powercfg /systempowerreport`

`powercfg /systemsleepdiagnostics` is **deprecated**: it exits 0, prints *"The system sleep diagnostics report has
been deprecated and replaced with the system power report. Please use the command `powercfg /systempowerreport`
instead"*, and writes no file. Use:

```powershell
powercfg /systempowerreport /output C:\Users\<u>\AppData\Local\Temp\spr.html     # elevated; ~5 MB HTML
```

The HTML embeds a `ScenarioInstances` array **plus per-session `Blockers` trees**. The embedded JSON is *not*
cleanly parseable — bracket-matching the `ScenarioInstances` array and calling `json.loads` dies mid-file — so
regex it instead (`execute_code`, never dump the file into context):

```python
i  = s.find('"Name":"No CS Phase"')                                    # the dominant blocker
re.finditer(r'"Blockers"\s*:\s*(\[.{0,800}?\])\s*[,\}]', s, re.S)      # per-session blocker roots
```

Reading it for a session that never sleeps:

```text
Name: "No CS Phase"   ActiveTimePercent: 99   ActivityLevel: 3
  ├─ System Idle          99%
  ├─ Power Requests        0%   (only populated if something held the box up, e.g. MoUsoCoreWorke / USO Worker)
  └─ PDC Transition Worker 0%
```

**"No CS Phase" = the platform never entered the Connected Standby phase** — the machine-readable form of
`DripsResidencyInUs=0` / `ScreenOffDuration == ActiveResidency`. It is the single strongest line to quote in a
vendor case ("99% of every screen-off session is spent with no CS phase"), because it says *the transition never
happened* rather than *input didn't work*, which is the argument that moves the case from OS config to firmware.
Read it alongside the sleepstudy table — the blocker names the phase, sleepstudy names who ended the session.

### Pitfalls

- **Don't build a mechanism on the keyboard-backlight sleep blink (or any cosmetic EC indicator).** A missing
  blink reads like textbook "the EC never completed the entry handshake", and it was written up as the finding —
  the user then checked and reported the blink **perfectly normal**, killing that branch outright. Ask about such
  indicators ("does the keyboard backlight still blink when you put it to sleep?"), never assert from them, and
  keep user-visible cues out of the headline of a report until confirmed. Prefer machine-readable phase evidence
  (Step 10b / Step 6), which the user cannot accidentally contradict.
- **`MSPower_DeviceEnable=True` ≠ wake capable.** It only means Windows may power the device down. Wake capability lives in the separate `MSPower_DeviceWakeEnable` class, which omits most USB/BLE HID nodes entirely.
- **`powercfg` names collide.** All USB/BLE mice are literally named `HID-compliant mouse`; the `(003)` suffix is a **global device index**, not a list position — the same index in `wake_armed` and `wake_programmable` means the same device, but you cannot map it to an InstanceId from powercfg output. Identify the armed device visually (which one has a Power Management tab) — do not guess by port order.
- **Timelines across event providers don't line up.** Kernel-Power 42/107 `TimeCreated` can disagree with Power-Troubleshooter `SleepTime`/`WakeTime` by tens of seconds (observed: 42 at :51, 107 at :54, TS wake at :32). Use TS `SleepTime`/`WakeTime` (UTC in the XML) as truth; treat 42/107 as "a transition happened".
- **`WakeSourceType=0` (rendered "Wake Source: Unknown") is a finding**, not a gap: Windows could not attribute the wake to a device — consistent with the EC power-button path, and inconsistent with a HID wake (which logs a device wake source).
- **`Connectivity in standby is disabled by policy`** in `powercfg /a` (→ `S0 Network Disconnected`) is a real BT-wake suspect: the Wi-Fi/BT combo chip may power down in standby. But check before assuming a GPO — the `ConnectivityInStandby` GUID (`f15576e8-98b7-4186-b944-eafa664402d9`) often appears in neither `powercfg /q SCHEME_CURRENT` nor `HKLM\SOFTWARE\Policies\Microsoft\Power\PowerSettings` because it is a platform/Modern-Standby default, not a policy setting.
- **`HiberWriteDuration`/`HiberPagesWritten` are per-episode measurements**, not boilerplate: they vary episode to episode, so their presence means a hiberfile really was written/read in that transition.
- **Fix ladder, cheapest first:** (A) clear power management on the BT radio + HID nodes; (B) enable connectivity-in-standby; (C) update/rollback the OEM BT driver (G14: MediaTek `USB\\VID_13D3&PID_3602`, ASUS package); (D) move the mouse to a USB receiver (USB HID is the path that is wake-armed and survives updates); (E) neutralise the hibernate leg. Do not present all five as equal — ask which one the user wants (ID-tagged list), then apply only that. **This ladder is only valid AFTER Step 0 says a single input class fails.** If the touchpad or built-in keyboard is also dead, none of A–E is the answer and presenting them wastes two rounds.
- **`powercfg /sleepstudy` and `powercfg /requests` both require elevation** ("This command requires administrator privileges"). Don't promise their output from a non-elevated shell — either defer them to the elevated step or say so.
- **Hidden power settings are not queryable.** `powercfg /q SCHEME_CURRENT SUB_BUTTONS` on this machine returns only `UIBUTTON_ACTION` (start-menu power button); `LIDACTION` / `PBUTTONACTION` / `SBUTTONACTION` are `ATTRIB_HIDE` by default and querying their GUIDs directly fails with "The power scheme, subgroup or setting specified does not exist". Don't read a missing setting as "the OEM removed it".
- **Check Microsoft's per-version release-health page before promising a fix is coming:** `learn.microsoft.com/en-us/windows/release-health/status-windows-11-<version>`. The known-issues table is easiest read in the browser with
  `Array.from(document.querySelectorAll('table')).map(t=>Array.from(t.querySelectorAll('tr')).map(r=>Array.from(r.querySelectorAll('th,td')).map(c=>c.innerText.trim().replace(/\s+/g,' ')).join(' | ')).join('\n')).join('\n\n')`
  — "no wake/display entry on the list" is a citable finding that redirects the user to a local workaround instead of waiting for a patch.
- **Don't design a "did my input reach the OS?" test that the lock screen swallows.** The obvious test — leave Notepad focused, let the screen go off, type `abc`, wake with the power button, check Notepad — is **invalid**: display-off here also locks the session, so keystrokes go to the secure desktop and `abc` can never appear, whether or not input reached the OS. Tell-tale that the session was locked: `BioIso.exe` (Windows Hello trustlet, `Microsoft-Windows-IsolatedUserMode` Id 1) starting a few seconds after each wake, and the user being asked to sign in. Use `powercfg /sleepstudy` exit reasons (Step 6) or a hardware indicator (Caps/Num Lock LED) instead of a text-field test.
- **After a rollback, Windows Update immediately installs something else that looks like "the update won't go away".** Minutes after reverting 26H2, WU installed the **.NET Framework 4.8.1 rollup KB5120708** (`Package_for_DotNetRollup_481 … 10.0.9344.1`, `Description: Fix for KB5120708`). .NET rollups are **not uninstallable** once committed (`DISM` → `0x800f0805 "not valid Windows package"`, Settings refuses), and Update history keeps a permanent stale `Windows 11, version 26H2` line — history is a log, not state. Explain all three or the user thinks the rollback failed. Truth = `DisplayVersion` / `CurrentBuild`, plus a DISM package sweep for the build number.
- **Redirected DISM output is UTF-16LE.** `dism /online /get-packages /format:table > out.txt` from an elevated PowerShell writes UTF-16, so `grep` finds nothing and you wrongly conclude the package is gone. Always `iconv -f UTF-16LE -t UTF-8 out.txt` (or `Get-Content` in PowerShell) before searching.
- **`powercfg /q SCHEME_CURRENT <setting-guid>` needs the subgroup too** (`/q SCHEME_CURRENT SUB_BUTTONS <guid>`), otherwise it errors with "The power scheme, subgroup or setting specified does not exist" even for settings that exist.
- **Set the "allow the computer to turn off this device" checkbox programmatically — don't hunt Device Manager.** The community write-ups describe a path ("View → Devices by connection → USB Input Device, parent of HID Keyboard Device") that this machine does not reproduce: the node lives under **Human Interface Devices** as `USB\VID_0B05&PID_19B6\6&…` and is the only "USB Input Device" with a Power Management tab, which is why the user couldn't find it. The same flag is a writable WMI property — one elevated pass, no GUI:
  ```powershell
  Get-CimInstance -Namespace root/wmi -ClassName MSPower_DeviceEnable |
    Where-Object { $_.InstanceName -like '*VID_0B05*' } |
    ForEach-Object { Set-CimInstance -InputObject $_ -Property @{Enable=$false} }
  ```
  Verify by re-reading `Enable`, and keep the inverse (`Enable=$true`) ready — the user will ask for the revert when it doesn't fix anything. Note this was tested and **did not** restore wake on its own in the 26H2 case; it belongs in the elimination ledger, not the fix list.
- **Driver-delta hunting: WSL shows NTFS mtimes in UTC, so "today" is off by the timezone offset.** `find … -newermt "$(date +%F)"` misses a driver installed at 04:45 local when the box is UTC+5:30, because WSL stamps that file `23:15` on the *previous* day. Widen the window explicitly (`-newermt "2026-10-26 18:00" ! -newermt "2026-10-27 13:00"` = local 00:00–18:30 here) and sort by mtime before drawing any "only X changed" conclusion.
- **A probe script run via `-EncodedCommand` that logs one line and stops has *died*, not finished.** With no console attached, a terminating error leaves nothing behind — the log's last line is the only evidence. Two probe runs were wasted tonight on exactly this. Rules: (a) **`GetTickCount` is not a PowerShell builtin** — use `[Environment]::TickCount` (the shipped `scripts/display_wake_probe.ps1` had this bug; it is now fixed); (b) log a line *before and after* every step, including `'csharp helper loaded ok'` right after `Add-Type` and an explicit `exit 1` when the type is missing; (c) wrap anything that can throw (`Get-WinEvent`, P/Invoke, `New-Object <Nested+Type>`) in `try/catch` that writes the exception into the log. Then a silent one-line log means \"script bug\", never \"nothing happened\".
- **A Windows "ding" on click is first-class evidence, not noise.** If clicking while the panel is dark produces the system sound, input reached user mode — which *kills* the \"input never arrives\" branch and redirects you to the delivered-but-not-honoured branch (`Win32k 700` gone, display still dark ⇒ Step 5c). Ask the user to name which physical device produced it (wired vs BLE): a silent BT mouse plus a chiming wired one means the two devices are failing at different layers.

---

## Related

- Harbor-specific case study: this skill's present-stall section (Harbor as the in-process libmpv example).
- mpv GitHub #15196 (Windows 11 D3D11 present stutter class, closed unfixed — often actually external hooks/driver).
