# Power-state modifiers: debloaters, policies, firmware switches

Scope: "did something turn Modern Standby / sleep on or off?" and "which component should I rebuild?"
Read alongside `standby-exit-vs-wake-layers.md` (layer discipline) and
`asus-update-pipeline-forensics.md` (vendor packages arriving via Windows Update).

## 1. Chris Titus WinUtil power tweaks (verified against `config/tweaks.json`, main)

A user mentioning "I ran a debloater" is a first-class lead — these tools write durable power state.

| Tweak | Registry effect | Meaning |
|---|---|---|
| **S3 Sleep** (`WPFToggleS3Sleep`) | `HKLM\SYSTEM\CurrentControlSet\Control\Power\PlatformAoAcOverride = 0` (OriginalValue `<RemoveEntry>`) | **the Modern Standby kill switch** — absence of the value = MS on |
| **S0 Sleep Network Connectivity** (`WPFToggleStandbyFix`) | `HKCU\SOFTWARE\Policies\Microsoft\Power\PowerSettings\f15576e8-98b7-4186-b944-eafa664402d9\ACSettingIndex = 1` | network during standby; makes `powercfg /a` print "S0 Low Power Idle — Network Disconnected" and "Network Connected: disabled by policy" |
| **Hibernation – Disable** (`WPFTweaksHiber`) | `HibernateEnabled=0`, `ShowHibernateOption=0`, `powercfg /hibernate off` | also removes Fast Startup |

Audit in one pass:

```powershell
Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name PlatformAoAcOverride,CsEnabled -EA SilentlyContinue
Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name HibernateEnabled -EA SilentlyContinue
Get-ItemProperty 'HKCU:\SOFTWARE\Policies\Microsoft\Power\PowerSettings\f15576e8-98b7-4186-b944-eafa664402d9' -EA SilentlyContinue
powercfg /a
```

**Do not offer `PlatformAoAcOverride=0` as a "fix" without reading `powercfg /a` first.** On most
modern AMD/Intel laptops the firmware reports *"S3: The system firmware does not support this
standby state"* and Device Guard independently blocks S3. Setting the override there does not
produce S3 — it removes the only working sleep state, so the panel blanks and nothing ever sleeps.
Say that out loud before the user tries it.

## 2. A constant cannot explain a regression

Before blaming any setting, tool or event, date it against the onset:

- Group the suspect event per day across the whole log and compare with the onset date.
  Example: `Kernel-PnP 219 / WUDFRd 0xC0000365` fired 61× from 6 Sep while input-wake still worked
  through 26 Oct → constant, not cause.
- Same test for the state itself: 506 entry events. If the state existed daily for six weeks while the
  feature worked, "we started entering standby" is false.
- Exact 506 text is `The system is entering Modern Standby Reason: Idle Timeout.` (raw `Reason=12`).
  Quote it as "Idle Timeout" in reports — not "Video Idle Timeout".

## 3. Choosing what to rebuild, by evidence

Rank by what the measurements indict, not by cost alone:

| Evidence | Best-value action |
|---|---|
| `DISPLAY: None.` on every sample of the dark window (see `scripts/watch-display-requests.ps1`) | OS never asked for the panel → **in-place repair install** (setup.exe, keep files/apps) outranks driver work |
| HID/ACPI transport dead below the session | chipset/PEP (`amdpmf`, `amdgpio2`, `amdi2c`) reinstall, then RMA |
| Platform can't wake from *any* source, incl. lid/timer | firmware → BIOS defaults reset, then RMA with a **Linux live-USB s2idle cross-check** first |

Cheap-but-unindicated work is a legitimate option when the user asks for it — but label it as such.

**Rollbacks do not survive long on ASUS laptops**: Windows Update re-pushes the package (and a Store
app such as `ASUSPCAssistant` silently re-runs the SCI installer). Before any A/B driver test:
`Get-AppxPackage *ASUSPCAssistant* | Remove-AppxPackage`, set
`HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching\SearchOrderConfig=0` and
`HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\ExcludeWUDriversInQualityUpdate=1`,
and disable `ASUSSoftwareManager` — then record the version actually bound to `ACPI\ASUS2018`.

### AMD chipset reinstall (self-service procedure worth quoting)

1. Snapshot: `Get-CimInstance Win32_PnPSignedDriver | ? DeviceName -match 'GPIO|I2C|PMF|PEP|Provisioning' | Select DeviceName,DriverVersion,InfName`
   plus `Checkpoint-Computer`.
2. Source: ASUS support page for the exact model (Chipset group, carries platform INF) → preferred;
   AMD.com Chipsets → "AMD Ryzen AI 300 Series" generic package as fallback. Install any separate
   "AMD PMF Driver" package too.
3. Uninstall "AMD Chipset Software" from Settings → Apps → reboot → run installer as admin → reboot.
4. Verify: driver table changed, `Get-PnpDevice -Status Error` empty, `powercfg /a` unchanged.

## 4. Baseline device-power data (G14 GA403WR, Oct 2026)

- `MSPower_DeviceEnable=True` on: `ACPI\ASCE1206`, `USB\VID_0B05&PID_19B6`, wired `258A:002A` MI_00/01,
  BT radio `13D3:3602`. Everything else False/absent — i.e. `True` is the norm here, not a finding.
- Only armed wake source: `HID\ASCE1206&Col01` (touchpad mouse collection).
- `ACPI\AMDI0030` (GPIO) and all four `ACPI\AMDI0010` (I2C) expose caps `0x0009` — **no wake bits**,
  so the touchpad's INT line cannot itself create a platform wake event on this design.
