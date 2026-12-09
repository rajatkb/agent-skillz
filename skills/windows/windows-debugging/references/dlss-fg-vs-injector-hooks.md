# DLSS Frame Generation + Reflex vs in-process Present hooks

Companion to `windows-debugging` chapter 9. Covers the **second** fault class found in the RDR1 case
(Sept 2026): after the DX12→Vulkan wrapper was removed, DLSS-SR worked but **Frame Generation and
Low Latency (Reflex) still hard-crashed with `0xC0000005`** whenever ScriptHookRDR was loaded.

## The case

| Item | Value |
|---|---|
| Game | Red Dead Redemption (PC remaster, Steam app 2668510), FitGirl repack, `D:\Red Dead Redemption` |
| Mods | Reality Redemption 4.2 (`update/` RPF method), RealityFX `reality_fx_rdr1.asi`, `RedDeadRedemption.FusionMod.asi`, ReShade shaders |
| ScriptHook | ScriptHookRDR **1.5.2** (build Jan 18 2025) deployed by Vortex (symlink_activator) + `dinput8.dll` |
| GPU / driver | RTX 5070 Ti Laptop, NVIDIA 616.64.0; AMD Radeon 890M iGPU present (hybrid) |
| Removed | Nexus RDR1 mod 153 "Vulkan Wrapper" (`RDR_PORT_VULKAN(Proton NativeV1.2)`): DXVK `dxgi.dll` + vkd3d-proton `d3d12.dll`/`d3d12core.dll` + `dxcompiler.dll` + `VKD3D_CONFIG` (`single_queue`) |

**Fault 1 (wrapper):** every DLSS mode crashed. Evidence: `RDR_dxgi.log` (DXVK v2.5.2) repeating
`DXGI: Hiding actual GPU, reporting vendor ID 0x1002, device ID 73df` (0x1002 = AMD; 73df = 890M iGPU),
plus `vkd3d-proton.cache[.write]` in the root. Fix: removed mod 153 → DLSS-SR healthy.

**Fault 2 (this document):** with the wrapper gone, enabling **DLSS Frame Generation** and/or
**Low Latency** crashed — *only while ScriptHookRDR was enabled*. User-isolated: toggle ScriptHook off →
FG works; on → crashes.

## Why FG is the sensitive one (not SR)

- DLSS-FG ships as a **Streamline plugin** (`sl.dlss_g.dll` + `nvngx_dlssg.dll`) and **intercepts
  `IDXGISwapChain::Present`**; NVIDIA's own forum documents that DLSS-G intercepts Present and executes
  the presentation asynchronously — <https://forums.developer.nvidia.com/t/using-dlssg-without-idxgiswapchain-present/247260>
  (thread also states the FG part of DLSS exists only as a Streamline plugin).
- ScriptHookRDR installs its own DX12 hook (`ScriptHookRDR.log`: `[10:41:29] [DX12] Starting DX12 hook setup`,
  with `[Scripts] No scripts registered` — i.e. the hook layer exists even with zero script mods).
- Two chains on one vtable: whoever detours last leaves the other holding a stale/cached "original"
  `Present` pointer → call with foreign state → `EXCEPTION_ACCESS_VIOLATION`.
- **Reflex is not a separate switch.** Frame Generation requires Reflex, so "FG + low latency" fails as a
  single code path — which is why Super Resolution (no Present interception) survives untouched.
- Same class documented for overlays: OptiScaler's RDR2 wiki instructs RTSS users to enable
  *Use Microsoft Detours API hooking* and disable *Inject NVIDIA Reflex latency markers* to stop
  startup crashes (overlay hook vs Reflex/FG pacing) —
  <https://github.com/optiscaler/OptiScaler/wiki/Red-Dead-Redemption-II>

## Faulting-module triage

`crashpad_handler.exe` sits in the game root, so dumps exist. WER / Event Viewer → Application Error
gives the module:

| Faulting module | Meaning |
|---|---|
| `nvngx_dlssg.dll`, `sl.dlss_g.dll` | Hook-chain ordering — the other hook clobbered Streamline's Present path |
| `sl.reflex.dll`, `nvapi64.dll` | Reflex latency-marker path (fires even with FG off) |
| `ScriptHook*.dll` | ScriptHook calling into a swapchain state it no longer owns |

## Narrowing matrix (cheap → conclusive)

1. SR + Reflex ON, FG OFF → is Reflex alone the crasher, or does it need FG?
2. ScriptHook's own UI off (`ScriptHookConfig.ini`: `Show notifications=false`, `TTY Console=false`,
   `Enable Debug Level=false`) → does the DX12 hook exist only to draw notifications? Cheapest real fix.
3. RTSS fully off / Detours mode / Reflex marker injection off → removes a third Present chain.
4. Load order via the `kml.asi` loader (kepmehz Mod loader, Nexus 291), and pull the other `.asi` mods
   (RealityFX, FusionMod) to see whether they hook DX12 too.

## Resolution ladder

1. Config-level: disable the mod's on-screen UI so there's nothing to render → hook may be skipped.
2. RTSS: Detours hooking + no Reflex latency markers.
3. Refresh `sl.*` + `nvngx_dlssg.dll` to the newest Streamline set (keep backups) — hook/pacing behaviour
   changed materially across versions.
4. Swap ScriptHook implementation (RDR1: RedHook, Nexus 192 — own SDK/memory patches, different internals).
5. **Driver-level FG instead of in-game FG:** NVIDIA Smooth Motion (RTX 40/50, DX11/DX12/Vulkan, toggled in
   NVIDIA App → Graphics → program settings → Driver Settings) or Lossless Scaling — no new in-process
   Present hook, so ScriptHookRDR stays.
6. XOR + two profiles: mods profile (FG/Reflex off) and frames profile (ScriptHook disabled in Vortex).
7. Upstream report to **kepmehz** (author of both ScriptHookRDR and the `kml.asi` loader): ask for a config
   flag to skip the DX12 hook or for correct vtable chaining. Re-chaining interop shim = last resort.

**If you do remove it: rename the ScriptHook DLL only, never its ASI loader.** `dinput8.dll` is the ASI
*loader* — deleting or renaming it also stops every other `.asi` mod in the folder from loading (RealityFX,
FusionMod). The surgical change is `ScriptHookRDR.dll` → `ScriptHookRDR.dll.off` with `dinput8.dll` left
alone: mods keep loading, the DX12 Present hook is gone, and reverting is one rename back. Cross-check that
nothing actually needs ScriptHook first — its own log says `[Scripts] No scripts registered` when idle, and
asset-only overhauls (Reality Redemption) don't touch it.

## Corroborating community evidence

- Nexus ScriptHookRDR posts (mod 164) and Rampage Trainer posts (mod 520) carry the same signature —
  DLSS in use = crash, FXAA = stable, diagnosed by the reporter as "some kind of compatibility issue …
  with the DLSS rendering path".
- Steam RDR1 "Cutscene stuttering / slow down fix" thread (app 2668510):
  *"putting a Vulkan wrapper into the game folder (this disabled DLSS so I decided to try other things)"*
  and a reply *"A Vulkan wrapper is also not really a good solution because of DLSS"* — independent
  confirmation that wrapper XOR DLSS.
- ScriptHookRDR 1.5.2 is the newest build (Nexus 164 blurb: "Update to version 1.5.2 if your game crashes
  on startup with a breakpoint error") — no version bump available to fix the FG conflict.

**Fetch caveat:** Nexus Mods and Steam Community are Cloudflare-walled ("Just a moment…"), and `r.jina.ai`
is walled as well. The quotes above came from search-engine snippets of the exact threads; cite the URLs,
don't claim a direct read.

## Status at end of session

Root cause of both faults established by user isolation; the resolution ladder above was **not** yet
executed. Next steps agreed: pull the faulting module from the last crash dump, then run narrowing
tests 2 → 1 → 3.
