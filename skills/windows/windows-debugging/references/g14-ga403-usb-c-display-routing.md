# G14 GA403 USB-C Display Routing & USB4 DP Failure — Case Notes

Session: Aug 2026 — user's G14 GA403 (2025, RTX 5070 Ti) showed "USB 2.0 Billboard" in Device Manager with no USB gadget plugged in; display worked on RIGHT USB-C port but not LEFT. Root findings below.

## Port-GPU wiring evidence

- Reddit r/ZephyrusG14, "Zephyrus G14 USB4 and Thunderbolt Dock Issue (2024, 8945HS, 4060)" (Dec 2024): *"The 2024 G14 outputs the iGPU on the left hand USB-C Port (and the dGPU Signal through there when it's in use) and only the dGPU on the HDMI and right side USB-C Port."* — https://www.reddit.com/r/ZephyrusG14/comments/1ha7vyp/zephyrus_g14_usb4_and_thunderbolt_dock_issue_2024/
- ASUS ROG forum thread 1105375 (Jul 2025): GA403W user's working USB-C setup "had always driven the Monitor on the AMD IGP until an application or game requires dGPU performance"; HDMI "is TMDS and it is always from the nVidia GPU". Consistent with left USB4 = iGPU, HDMI = dGPU.
- Port inventory (Laptophia GA403UU review): LEFT = power, HDMI 2.1, USB-C 4.0 (40Gbps, DP 1.4, PD), USB-A 3.2 Gen 2, audio jack; RIGHT = USB-C 3.2 Gen 2 (DP alt, PD, G-SYNC), USB-A, microSD UHS-II.
- Older G14 (2023 GA402) routing was DIFFERENT — sources conflict (ultrabookreview: left=iGPU/right=dGPU vs a Reddit answer claiming left=dGPU/right=iGPU). Do not extrapolate wiring across generations; verify per model year.

## The GA403W "USB-C Display Port died" case (thread 1105375, Solved)

- Symptom: USB-C (alt mode) DP connection to Viewsonic VP3268a-4K died overnight; laptop LCD black at first, then fine after reboot; external monitor undetectable on BOTH USB-C ports; HDMI worked.
- Exhausted: monitor power cycles, Detect Displays, different USB-C→DP and USB-C→USB-C cables, left/right port swaps, GPU mode dGPU-only↔Auto in BIOS, 40s EC reset, AMD+NVIDIA driver reinstalls, AC/PD/battery variations. Monitor proven good on a Razer Blade 14.
- Fix (OP, worked): DDU in Safe Mode → strip all AMD + NVIDIA drivers → reinstall NVIDIA Studio driver from ASUS download center → reinstall AMD chipset drivers from ASUS → deliberately skip AMD Adrenalin display driver. USB-C DP restored.
- OP note: "There is no Thunderbolt on AMD laptops so that is irrelevant."
- Confirmation comment: user with USB4 DP dead + dock Ethernet capped at ~300Mbps (expected ~1Gbps) fixed BOTH with the same DDU procedure.

## USB Billboard Device Class (what it is)

- USB-IF-defined class in the Type-C spec: a USB 2.0 full-speed device on a Type-C link that reports Alternate Mode (DisplayPort / Thunderbolt) negotiation status to the host with human-readable strings. Often implemented by docks, monitors, and adapters that support DP alt mode.
- Sources: Wikipedia "USB-C" ("USB 2.0 Billboard Device Class is defined to communicate the details of supported Alternate Modes to the computer host OS..."); STMicroelectronics technical article dm00479305 ("The USB Billboard Device Class is a mechanism defined by the USB-IF to signal that the Alternate Mode procedure... has failed").
- On this rig: MSI MAG321UP QD-OLED has a USB-C input with DP Alt Mode (4K@165Hz, 15W PD — per notebookcheck review and OverclockersClub specs) → when on the USB-C cable it enumerates a Billboard over the link. Harmless; in-box "USB Billboard" / "Billboard NT" driver.
- Phantom variant: with Device Manager → View → Show hidden devices, previously-plugged USB-C devices (docks, adapters, eGPU enclosures) leave ghost Billboard entries — explains a Billboard with nothing physically plugged in.
- Pin split: Billboard rides the USB 2.0 (D+/D−) pins; DP alt mode needs the SuperSpeed pins (shared with USB 3.0 data). Billboard present ≠ alt mode negotiated. The MAG321UP's Billboard enumerates as VID 2109 (VIA Labs VL103 chip), NOT VID 1462 (MSI) — search by chip vendor.
- Discriminator: USB 3.0 speed test on the dead port — full speed = pins fine (driver/firmware state); ~40MB/s = SuperSpeed pin damage.

## 2026-08-19 recurrence — firmware-class evidence & read-only probes

Symptom chain: Ultimate mode switch (19:16 IST) → display dead → Standard restored (19:52) → reboot (20:43) → STILL dead on left port; right port (dGPU) worked throughout with the same cable. Billboard Present=True (VID 2109 VIA Labs), MAG321UP `Present=False` with NO new PnP instance after reboot, zero Display-provider 4101 TDR events, USB4 router Problem=0 → EC/UCSI firmware-refusal signature (not driver, not cable — monitor confirmed good on the right port).

Read-only probes (PowerShell via `powershell.exe -NoProfile -ExecutionPolicy Bypass -File`):
- GPU mode + pending-switch detection: `gpu_mode` in `C:\Users\<u>\AppData\Roaming\GHelper\config.json` (0=Eco,1=Standard,2=Ultimate) + file mtime vs `(Get-Process GHelper).StartTime` — config written after process start = mode switch never rebooted
- MUX state: `nvidia-smi --query-gpu=name,display_active --format=csv,noheader` + `Get-CimInstance Win32_VideoController | select Name,CurrentHorizontalResolution,...`
- Monitor registration: `Get-PnpDevice -Class Monitor` (MAG321UP = `DISPLAY\MSI4DD3\...`; Present flag; LastArrival via `DEVPKEY_Device_LastArrivalDate`); `DISPLAY\NVD0000\...` NV-Failsafe = dGPU saw a sink but no valid EDID/mode
- Billboard: `Get-PnpDevice | ? FriendlyName -match 'Billboard'` → `USB\VID_2109&PID_0103` (VIA Labs)
- TDRs: `Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Display'}` — 4101 = driver reset; only 4127/4107 info events = no crash
- Enumeration attempts: `Select-String 'MSI4DD3|MAG321UP' C:\Windows\INF\setupapi.dev.log`
- USB4 health: `Get-PnpDevice | ? Class -match 'USB4'` — Problem code 0 = healthy router

## BIOS status (GA403WR)

- Installed: 309 (2025-09-30). Latest: **310 released 2026-07-22**; also PD_FW 0002 (2025-10-29).
- Fetch: `https://www.asus.com/support/api/product.asmx/GetPDBIOS?website=global&model=GA403WR` — bare model string works; the full product name returns FAIL.
- BiosVersion from `(Get-CimInstance Win32_BIOS).SMBIOSBIOSVersion`.

## Sources

- SLIMBOOK EVO15-A8 gist (identical AMD arch: Ryzen 8845HS/780M + USB4, ITE UCSI): https://gist.github.com/gnespolino/81abd597153fd19aa2a039f66b8359a3
- G-Helper issues: #2143 (display state broken after mode switches), #3907 (Eco kills external displays)
- ROG forum GA402XY "left USB-C + Eco mode" thread (td-p/1053311) — Eco-mode left-port failure
- Recurrence pattern on this machine: 3 occurrences Aug 2026, all GPU-mode-switch triggered; user's "it fixed itself last time" = spontaneous firmware recovery after hours
