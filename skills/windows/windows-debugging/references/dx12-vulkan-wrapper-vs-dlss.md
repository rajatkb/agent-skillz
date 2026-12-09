# DX12→Vulkan wrapper vs NVIDIA DLSS — "enabling DLSS crashes the game"

Worked case: Red Dead Redemption 1 (PC remaster, FitGirl repack) on the G14 GA403 (RTX 5070 Ti Laptop + Radeon 890M iGPU), Sept 2026. User's own hypothesis was "ScriptHookRDR doesn't work with NVIDIA DLLs". It was wrong — the wrapper was the cause.

## 1. Install state (read-only inventory of `D:\Red Dead Redemption`)

| Artifact | Meaning |
|---|---|
| `game/rr_manifest.xml` → `Version 4.2` | Reality Redemption 4.2, `update/` RPF method (not rpf_patch) |
| `ScriptHookRDR.dll` + `dinput8.dll` | ScriptHookRDR **1.5.2** (build `Sat Jan 18 21:53:16 2025`), deployed by **Vortex** |
| `reality_fx_rdr1.asi`, `RedDeadRedemption.FusionMod.asi`, `reshade-shaders/` | RealityFX, FusionMod, ReShade |
| `sl.interposer.dll`, `sl.dlss.dll`, `sl.dlss_g.dll`, `sl.common.dll`, `sl.reflex.dll`, `sl.pcl.dll`, `nvngx_dlss.dll`, `nvngx_dlssg.dll` | The game's DLSS = **Streamline + NGX** |
| `dxgi.dll`, `d3d12.dll`, `d3d12core.dll`, `dxcompiler.dll`, `VKD3D_CONFIG` (`single_queue`) | **Vulkan wrapper** = Nexus RDR1 mod 153, file `RDR_PORT_VULKAN(Proton NativeV1.2)` (DXVK + vkd3d-proton) |
| `RDR_dxgi.log` (DXVK v2.5.2), `vkd3d-proton.cache`, `vkd3d-proton.cache.write` | Proof the wrapper actually ran in this directory |

Loader logs: `asiloader.log` ("Mod loader by kepmehz … Loaded kml.asi"), `kml.log` (kepmehz mod loader 0.1 BETA), `ScriptHookRDR.log`.

## 2. The smoking gun (user's own DXVK log, repeated 15×)

```
info:  Game: RDR.exe
info:  DXVK: v2.5.2
info:  NVIDIA GeForce RTX 5070 Ti Laptop GPU:
info:    Driver : NVIDIA 616.64.0
info:  AMD Radeon(TM) 890M Graphics:
info:    Driver : AMD proprietary driver 2.0.331
info:  DXGI: Hiding actual GPU, reporting vendor ID 0x1002, device ID 73df
warn:  DxgiSwapChain::GetFrameStatistics: Frame statistics may be inaccurate
```

`0x1002` = AMD vendor, `73df` = Radeon 890M iGPU. **No `dxvk.conf` existed** — `dxgi.hideNvidiaGpu` defaults to *Auto*, which hides the NVIDIA adapter whenever another vendor's GPU is present (hybrid laptops). So the game was told it runs on AMD and the RTX 5070 Ti was invisible to it.

`ScriptHookRDR.log` showed the second hook layer:
```
[INIT] Hooking functions...
[HOOKS] Created hook rage::scrThread::Run / ::Reset / ConvertThreadToFiber
[DX12] Starting DX12 hook setup
[Scripts] No scripts registered, not adding any new thread stacks!
```
→ ScriptHook was hooking the *translated* DX12 path while driving **zero** script mods. Risk layer, not cause.

## 3. Why it must crash

NGX (`nvd3d12` create-feature path) needs a real NVIDIA D3D12 device + the driver's NvAPI behind it. vkd3d-proton's "D3D12 device" is a Vulkan emulation and the adapter the game reads is AMD → NGX resolution returns invalid state/null → the game dereferences it → `EXCEPTION_ACCESS_VIOLATION (0xC0000005)` the instant DLSS is toggled. FXAA/TAA/FSR are shader-path features with no driver coupling, so they keep working — that asymmetry is the diagnostic signature.

## 4. Detection method (cheap, read-only)

1. List the game root: `*.dll`, `*.asi`, `*.conf`, extensionless files, `*.log`, `*.cache*`. Any of `dxgi.dll` / `d3d12.dll` / `d3d12core.dll` / `wined3d` / `dxvk.conf` / `VKD3D_CONFIG` = translation layer present.
2. Read `*dxgi.log` (or `dxgi.log`) and grep for `Hiding actual GPU` / `marking as integrated` / the `Vulkan:` banner. Also look for `vkd3d-proton.cache`.
3. **Vortex pitfall:** files deployed with `"deploymentMethod": "symlink_activator"` are symlinks and can be **absent from a plain directory enumeration** (this is why `dxgi.dll`, `d3d12.dll`, `ScriptHookRDR.dll`, `dinput8.dll` didn't show in a normal file glob while `dxcompiler.dll`, a real file, did). Source of truth: `<game root>/vortex.deployment.<gameid>-<mod>.json` (lists `relPath` per deployed file) + staging dir `C:\Users\<u>\AppData\Roaming\Vortex\<gameid>\mods\<mod>\`. Confirm activation indirectly from runtime artifacts (log/cache files next to the exe).
4. Community cross-check: search for "DLSS crash / FXAA fine" for that game + wrapper.

## 5. Resolution matrix

| Goal | Action |
|---|---|
| Want DLSS / DLSS-FG | Remove the wrapper (`dxgi.dll`, `d3d12.dll`, `d3d12core.dll` — disable the Vortex mod), game runs native DX12 on the dGPU |
| Want the wrapper (its stutter/perf fix) | DLSS is off the table; use FSR/XeSS or native + FXAA/TAA |
| Isolate ScriptHook as a suspect | Re-test after removing the wrapper — then toggle ScriptHook alone. Do the wrapper test FIRST, it's the dominant variable |

Note the game's own DX12 path may still be buggy (RDR1 has known cutscene stutter / ReBAR weirdness) — the wrapper is popular precisely as a stutter workaround, which is how users end up in this conflict.

## 6. Sources (Sept 2026)

- Steam Community, RDR1 (app 2668510), "Cutscene stuttering / slow down fix" — https://steamcommunity.com/app/2668510/discussions/0/694251179407970906/ — *"putting a Vulkan wrapper into the game folder (this disabled DLSS so I decided to try other things)"*; reply: *"A Vulkan wrapper is also not really a good solution because of DLSS."*
- Nexus RDR1 **mod 153** "Red Dead Redemption Vulkan Wrapper" (files tab lists `RDR_PORT_VULKAN(Proton NativeV1.2)`) — https://www.nexusmods.com/reddeadredemption/mods/153
- Nexus RDR1 **mod 164** ScriptHookRDR posts — https://www.nexusmods.com/reddeadredemption/mods/164?tab=posts — *"The problem ended up being the Anti-Aliasing / Upscaling Method … FXAA = Works perfectly. The second I switched back to DLSS, the crash immediately came back."* (same text on Rampage Trainer, mod 520)
- TechPowerUp "DX12 to Vulkan MOD for older GPUs on Windows" — https://www.techpowerup.com/forums/threads/dx12-to-vulkan-mod-for-older-gpus-on-windows.315239/ — the DLL set is *"mainly intended to be used under Linux"*

## 7. Research-path notes (Nexus/forum access)

- Nexus Mods post/comment pages are Cloudflare-walled for both the browser tool and `r.jina.ai` ("Just a moment…", HTTP 403 page). The comment JSON endpoint `nexusmods.com/<game>/mods/<id>?tab=posts&jump=comment&j2coff=true` is gated the same way.
- **Working pattern:** exact-phrase `web_search` (`"The second I switched back to DLSS, the crash immediately came back"`) — the index already contains the post body, and the snippet expands with the surrounding sentences. Steam Community, GitHub wikis and TechPowerUp forums are directly readable via the browser/`web_extract`.
- `web_extract` fails outright when the configured extract backend is search-only (DuckDuckGo/ddgs: "cannot extract URL content"); the browser tool is the fallback in that case.
