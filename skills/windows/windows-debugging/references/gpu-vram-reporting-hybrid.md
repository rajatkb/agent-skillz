# GPU VRAM Reporting + Hybrid Routing — Case Study (G14 GA403)

Case: RTX 5070 Ti Laptop GPU (12GB GDDR7, 12288 MiB physical), driver 610.74, Win11.
Hybrid setup: AMD 890M drives ALL displays (laptop panel + OLED via USB-C); dGPU shows
`Disp.A: Off`. User's games showed 11.1GB in internal graphics-settings VRAM bars (FH6,
AC Black Flag Resynced) — not 12GB.

## Measured numbers (nvidia-smi, live)

- `memory.total` = **12227 MiB** (61 MiB below physical — driver/hardware reservation, normal)
- Idle, zero processes: `0 MiB used / 11944 MiB free` → **283 MiB driver idle reserve**
- FH6 open at settings screen (showing "11.1GB"): **67 MiB used, P8, 0% util, 6W, processes
  listed with "N/A" memory** → game was rendering on the **890M (iGPU)**, not the dGPU.
  A game at a live settings screen would be P0 + hundreds of MiB + nonzero util if on the dGPU.
- Readout math: 12227 − 283 (driver) − ~578 (WDDM budget headroom + game-side estimate)
  ≈ 11366 MiB ≈ **11.1 GiB** = what games display as "available".

## Key facts / semantics

- Games read WDDM/DXGI memory budget (`DXGI_ADAPTER_DESC.DedicatedVideoMemory`,
  `IDXGIAdapter3::QueryVideoMemoryInfo`), NOT physical VRAM and NOT nvidia-smi's
  framebuffer numbers. Driver-side reservations are invisible to every process table —
  "nothing holds my VRAM" is consistent with them.
- Driver-reported total (12227 MiB) shows as "12.2GB" in decimal-based displays
  (12227 ÷ 1000 = 12.2) — matches what users see in some tools. Not a discrepancy.

## Same class of reports elsewhere (all ~92–93% of physical)

- 4070 Super 12GB → 11GB usable; 5080 16GB → 11GB; 4080 16GB → 12GB (readout flips to
  16GB when RT is lowered = dynamic, usage-sensitive).
- AMD 9070 16GB → 11.6GB, reportedly resolution-dependent (1080p 10GB / 4K 11GB / 4K+ 12GB).
- r/radeon 16GB → 15.5GB alone, 14.5GB with RT on, less with Steam+Discord+browser running.
- r/ForzaHorizon: "that is how much the game has access to after factoring in other
  background tasks that are using a small amount of VRAM".
- Steam FH6 thread: "OS eats up about 1.2GB after rebooting, but like right now it's
  eating up 3.5GB. Reboot your system." (Zapix)

## Forza-specific bug layer (why the readout persists)

- FH6 documented VRAM **leak** (shrinks available over a session):
  pixelnitro.com/how-to-fix-forza-horizon-6-low-video-memory-warning-and-vram-crashes/,
  2upskill.com (FH6 VRAM leak), respawnfirst.com, Steam thread 653730358120061408.
- FHD01 "Out of Video Memory" crash — widely reported.
- Forza forum "Estimated VRAM usage still wrong" (forums.forza.net/t/…/760314) — never fixed.
- June 15 2026 patch (support.forza.net release notes) fixed rain particles on High preset,
  smoke pixelation etc. — NOT the VRAM readout.

## AC Black Flag "Resynced" — gotcha

"Black Flag Resynced" is the **2026 DX12 remaster**, not the 2013 original. It has its own
documented VRAM leak + out-of-video-memory crashes (pixelnitro / worldeka / 2upskill
guides). Same available-VRAM readout class as FH6; don't diagnose against the old game.

- "Extended" RT option missing from its settings = device form-factor detection, NOT the
  VRAM class (Xbox FSE → Windows reports Handheld → Anvil engine drops the tier). Fix:
  form-factor spoof proxy DLL — see windows-debugging **Chapter 4**
  (`mayathaim-hue/bfresynced-extended-rt-fix`).

## Optimus/hybrid routing background

- DXGI adapter order on hybrid laptops: iGPU = 0, dGPU = 1; games that blindly pick
  adapter 0 render on the iGPU and report its shared RAM (GameDev.net "Game uses iGPU
  instead of dedicated GPU", Overclock.net "Nvidia card uses shared memory").
- Classic 32-bit DXGI overflow: >4GB cards reported negative/capped in old tools
  (GameDev.net 679144) — irrelevant to DX12 titles.
- MS Learn "Retrieving Graphics Memory Numbers" = the API contract for all of the above.
- TechteamGB "NVIDIA Advanced Optimus and MUX Switches Explained" = topology background.

## Per-process VRAM inventory (who actually holds what)

```powershell
nvidia-smi.exe --query-gpu=name,memory.total,memory.used,memory.free,utilization.gpu --format=csv
Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory | ForEach-Object { $n = $_.Name -split "_"; $p = $n[1]; $proc = Get-Process -Id $p -ErrorAction SilentlyContinue; [PSCustomObject]@{ PID=$p; Process=if($proc){$proc.ProcessName}else{"unknown"}; DedicatedMB=[math]::Round($_.DedicatedUsage/1MB); SharedMB=[math]::Round($_.SharedUsage/1MB) } } | Sort-Object DedicatedMB -Descending | Format-Table -AutoSize
```

- The WMI counter is what Task Manager's GPU column uses: `DedicatedUsage` = VRAM, `SharedUsage` = system RAM for the GPU. Name format `pid_<id>_luid_...`.
- nvidia-smi per-process memory shows `N/A` on WDDM — totals are reliable, attribution is not.
- **The counter mixes BOTH GPUs** — attribute by size: only the dGPU can hold GBs of dedicated memory (observed: ACBlackFlag 8397 MiB dedicated); DWM/explorer rows (tens of MiB dedicated + shared) are the 890M.
- Active-game ledger that balances (AC Black Flag Resynced, 99% util): 12227 − 283 (driver reserve) − 8403 (game) − 88 (misc) = 3453 ≈ the 3454 free nvidia-smi reported. If the ledger balances, nothing is "missing".

## "11176 MB maximum" — two different traps

- Black Flag Resynced's settings showed max **11176 MiB** (= 12227 − 1051). Engines compute slightly different budgets (FH6: 11366, BF: 11176) depending on which API they query and when — same class, don't chase the exact figure.
- ALSO: Windows display-adapter properties for an iGPU-driven display can read "Total available graphics memory: **11176 MB**" = 512 dedicated + 10664 shared on the **890M** — that is NOT the dGPU. Users misread it as their 12GB card. Task Manager → Performance → GPU 1 shows the real dGPU number (12.2 GB dedicated).

## Diagnostic sequence that worked

1. Observe the game's settings bar (11.1GB of 12GB) — establish the number.
2. `nvidia-smi.exe` snapshot while game is open at settings → check P-state, util, power,
   process memory ("N/A" = no attribution).
3. If dGPU idle → game is on iGPU → fix routing (Windows Graphics settings High
   performance / NVIDIA App), THEN re-evaluate the readout.
4. Only if the game IS on the dGPU does the "available budget" explanation fully apply.
