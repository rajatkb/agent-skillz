# HID-level input measurement + OEM package forensics (Modern Standby wake)

Companion to `references/modern-standby-wake-forensics.md`. That file covers the
ACPI/sleepstudy side (exit reasons, `_PRW`/`_S0W`/`_DSW`, FRTP EC bits). This one
covers the two questions it leaves open:

1. **Did the input device actually report while the panel was dark?**
2. **Which OEM package/driver changed, and when — and what delivered it?**

Derived from a GA403WR case where input never woke the panel and every Windows-side
setting was inert.

---

## 1. HID-level: measure delivery, not intent

### Instrument ladder (use in this order)

| Instrument | Works while locked/dark? | Notes |
|---|---|---|
| Low-level hooks (`WH_KEYBOARD_LL`/`WH_MOUSE_LL`) | ❌ | per-desktop; the lock screen is a **different desktop**, so hooks log nothing. Silence is uninformative. |
| Raw Input (`RegisterRawInputDevices`) | ❌ | delivers to the *focused* window only. |
| `Microsoft-Windows-Input-HIDCLASS` ETW | ⚠️ | **does not log per-input-report events** — its only events are provider lifecycle (IDs 1/2/3). Silence ≠ no reports. |
| **`CreateFile` + `ReadFile` on the HID collection** | ✅ | HID class driver multiplexes reports to *every* open handle regardless of focus/desktop/session state. This is the reliable probe. |
| `Microsoft-Windows-SPB-HIDI2C` ETW (verbose) | ✅ | shows I2C **transport** activity (touchpad on I2C HID), not HID delivery. |

### SPB-HIDI2C interpretation

- IDs `1010`–`1014` = undocumented tracepoints (blank descriptions), emitted in tight
  bursts of ~338 each. No `1020` in a burst ⇒ no device reset.
- ID `1000` = "HIDI2C driver enumerated successfully"; `1001`–`1003` = enumeration failure;
  `1020` = "Reset Command sent to HIDI2C device".
- Bursts that align with user taps **while the panel is dark** prove the device keeps
  talking to the OS during standby → the fault is *above* the bus (wake routing), not
  device power-down.

### Provider-file syntax (logman rejects multiple `-p` in one call)

```
{GUID} {flags} {level}
```
one line per provider, then:

```powershell
logman create trace hidt -pf prov.txt -o hidtrace.etl -f bin -max 60 -bs 64 -ct perf
logman start hidt
# ... reproduce ...
logman stop hidt -ets
tracerpt hidtrace.etl -o hid.csv -of CSV -y
```

Useful GUIDs:

| Provider | GUID |
|---|---|
| Microsoft-Windows-Input-HIDCLASS | `{6465DA78-E7A0-4F39-B084-8F53C7C30DC6}` |
| Microsoft-Windows-SPB-HIDI2C | `{991F8FE6-249D-44D6-B93D-5A3060C1DEDB}` |
| Microsoft-Windows-hidcfu | `{7628E972-6D6F-4974-B58F-6428622EC09A}` |
| Microsoft-Windows-Kernel-Acpi | `{C514638F-7723-485B-BCFC-96565D735D4A}` |
| ACPI Driver Trace | `{DAB01D4D-2D48-477D-B1C3-DAAD0CE6F06B}` |
| Microsoft-Windows-Kernel-Power | `{331C3B3A-2005-44C2-AC5E-77220C37D6B4}` |

### tracerpt CSV parsing

- **Field 16 (0-indexed) = Clock-Time as FILETIME** (100-ns ticks since 1601):
  `datetime(1601,1,1,tz=utc) + timedelta(microseconds=int(v)/10)`.
- Field 19 = user data (hex/string) — **naive `split(',')` breaks** when payloads contain
  commas; parse Clock-Time from the right position and treat the rest as best-effort.
- Convert a 3-minute narrow trace in seconds; multi-GB WPR traces are not worth it.

---

## 2. powercfg report recipes

- `powercfg /systemsleepdiagnostics` is **deprecated** → prints a redirect message and
  produces no file. Use `powercfg /systempowerreport -output <path.html>` instead
  (sleep study, ~11 MB).
- The HTML is a JS template (`${...}` placeholders); the real data is a large embedded
  JSON blob. `json.loads` on the whole blob fails — **regex out the session records**
  instead, e.g.:

  ```python
  r'\{"Type":(\d+),"SessionId":(\d+),"ActivityLevel":\d+,"EnterReason":"([^"]*)",'
  r'"ExitReason":"([^"]*)","EntryTimestamp":"[^"]*","EntryTimestampLocal":"([^"]*)"'
  r',"ExitTimestamp":"[^"]*","ExitTimestampLocal":"[^"]*","Duration":(\d+)'
  ```
- `Duration` is in **100-ns units** → divide by `1e7` for seconds.
- Aggregate `ExitReason` counts is the fastest way to date a regression
  (e.g. 27 × `Input Mouse` before onset vs 92 × `Power Button` after).

---

## 3. OEM package forensics (who changed what, when)

### Windows Update is the delivery pipe for OEM drivers/software

- System log, `Microsoft-Windows-WindowsUpdateClient`:
  - **ID 43** = installation started, **ID 19** = successful — both **name the payload**
    (often a Store app, e.g. `9NRZT3Q9R3DL-Microsoft.WindowsAppRuntime.2`,
    `9N7R5S6B0ZZH-B9ECED6F.ASUSPCAssistant`).
  - The Store app then silently runs the vendor's own installer.
- `C:\Windows\INF\setupapi.dev.log`:
  - staging path reveals the exact installer + version:
    `C:\Windows\Temp\is-XXXX.tmp\ASUSSystemControlInterfacev3_ASUS_Z_V3.1.73.0_18168\20261029110056\…`
    (`is-*.tmp` = Inno Setup; trailing dir = unpack timestamp `YYYYMMDDHHMMSS`)
  - `Installing best driver (oemNNN.inf) on device 'ACPI\…'` = the actual binding.
- `Get-AppxPackage` + `AppxManifest.xml` mtime = when the wrapper app landed.

### Multi-version driver inventory

```powershell
pnputil /enum-drivers                       # published oemNNN.inf + DriverVer
Get-ChildItem C:\Windows\System32\DriverStore\FileRepository -Directory -Filter '<inf>_amd64*'
Get-CimInstance Win32_PnPSignedDriver | ? DeviceName -match '<name>'   # active INF/version
```
Several versions coexist in `FileRepository\<inf>_amd64_<hash>\` → you can **diff the same
binary across versions** and **A/B by rebinding**, without downloading anything.

### OEM-specific ground truth

| Source | What it gives |
|---|---|
| `C:\ProgramData\ASUS\EC_Logs\EC_Update.txt` | `EC_GetDLLVersion` lines with timestamps — exact `AsusEC_X64.dll` version history |
| `…\ASUS System Control Interface\InstallerLog\ASCIInstaller.log` | installer runs (UTF-16!), `callerAppVersion` |
| `…\AsusSoftwareManager\AsusLiveUpdate\{alulist.txt,Filter_Updateitems.log}` | offered items, download paths, silent install commands, version filters |
| `…\ASUS System Control Interface\log\*` | service/diagnosis logs |
| `Win32_Service.PathName` | which FileRepository package the services actually run from |

Package installs **reset service start types** (disabled → auto). Always re-check
`Get-CimInstance Win32_Service` after any driver/package install.

### Doing a controlled downgrade

```powershell
# 0. stop the thing that re-upgrades it
Set-Service <VendorUpdateService> -StartupType Manual; Stop-Service <VendorUpdateService> -Force
Get-AppxPackage *<wrapper-app>* | Remove-AppxPackage
# block WU driver delivery (reversible)
reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching" /v SearchOrderConfig /t REG_DWORD /d 0 /f
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" /v ExcludeWUDriversInQualityUpdate /t REG_DWORD /d 1 /f
# 1. rebind to the older package
pnputil /delete-driver oemNNN.inf /uninstall /force
pnputil /add-driver "<FileRepository>\<older pkg>\<inf>.inf" /install
# 2. verify version + DLL + service paths, reboot, then one standby cycle
```

Without step 0 the downgrade silently reverts within hours — observed twice in 48 h on the
same machine (3.1.70 → 3.1.72 → 3.1.73).

---

## 4. Evidence discipline (the actual lesson from this case)

Order of operations that saves days:

1. **Cheap liveness tests before theory.**
   - `Fn+F7` backlight / `Fn+F5` fan ⇒ EC command path alive.
   - Caps Lock LED toggling ⇒ keyboard input is being processed.
   - A wake **timer** (scheduled task with "wake the computer") ⇒ proves the SoC *can*
     leave standby, isolating the fault to *device* wake.
   - `Get-Process | %{ $_.Modules }` filtered for the suspect DLL ⇒ if **no process holds
     it**, its runtime logic cannot be the cause.
2. **Label every claim `observed` vs `inferred`, in the output itself.** Three causal
   stories in this case were asserted and then retracted by later data:
   - `Kernel-Acpi` ID 2 ("unexpected GPE on disabled bits") was attributed to input taps;
     the payload showed GPE `0x2` = a **PCIe port carrying the SD card reader**.
   - "No `_PRW` for xHCI ⇒ no wake route" ignored `_S0W`/`_DSW`, which is the S0ix
     (Modern Standby) mechanism; `_PRW` covers S1–S4 only.
   - "New DLL's signed challenge handshake is incompatible with EC firmware" — the strings
     (`Ext3rdCmd`, `EC_DLL_NOT_AUTHENTICATED`, *"caller not authenticated"*) show the check
     is **host-side in the DLL**, not an EC handshake.
3. **ACPI tables only change with a BIOS flash.** If the regression predates any flash,
   the tables *cannot* be the cause — no matter how interesting the disassembly is. Use an
   image-vs-running byte diff to date them (66 differing bytes of 66,275 = runtime patching,
   i.e. same tables).
4. **A BIOS package may contain no EC/PD firmware at all.** Verify before promising
   "reflash to fix the EC": parse firmware volumes (`_FVH`), scan for vendor/EC markers,
   and scan for 32 KB+ high-entropy string-less blobs. If there are none, that flash cannot
   possibly update the EC — so "flash the BIOS first" was never a test of that theory.
5. **Separate the two failure halves.** Short-standby failure (devices present, no wake) and
   long-standby failure (devices surprise-removed, hence the disconnect chime) are different
   bugs with different fixes; don't let one explain the other.
