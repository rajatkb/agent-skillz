# ASUS update pipeline forensics (dating an unexplained version change)

Problem this solves: "it started failing at 14:32 on <date> — what changed?" On ASUS laptops the
answer is often that **Windows Update silently installed an ASUS package (driver, firmware capsule,
or a Store app whose setup runs the SCI installer)**. Versions move under you mid-investigation, and
any test you run can be invalidated by the next push.

## 1. Find what Windows Update installed, and when

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-WindowsUpdateClient';
    StartTime=(Get-Date).AddHours(-3)} |
  ForEach-Object { $_.TimeCreated.ToString('HH:mm:ss') + ' Id=' + $_.Id + ' :: ' + ($_.Message -replace '\s+',' ') }
```

- `Id=43` = installation started, `Id=19` = successful — the message names the update, e.g.
  `ASUSTeK COMPUTER INC. Driver Update (10.1.2.2)` or a Store app `9N7R5S6B0ZZH-B9ECED6F.ASUSPCAssistant`.
- **ASUS PC Assistant** (Appx) is a common trojan horse: its setup unpacks and runs the
  System Control Interface installer. Confirm via `setupapi.dev.log` copy sources pointing at
  `C:\Windows\Temp\is-XXXX.tmp\ASUSSystemControlInterfacev3_ASUS_Z_V3.1.73.0_18168\...`
  (`is-*.tmp` = Inno Setup).

## 2. Date the driver install precisely

| Source | What it gives |
|---|---|
| `C:\Windows\INF\setupapi.dev.log` | section timestamps, source temp path, `Installing best driver (oemXX.inf) on device 'ACPI\ASUS2018'`, WHQL signer |
| `DriverStore\FileRepository\<pkg>` folder mtime | import time |
| Appx `AppxManifest.xml` mtime | when the Store app landed |
| `C:\ProgramData\ASUS\ASUS System Control Interface\InstallerLog\ASCIInstaller.log` | installer's own run (UTF-16) |
| `...\AsusSoftwareManager\AsusLiveUpdate\Filter_Updateitems.log` | what the updater *offers* and filters out |
| `C:\ProgramData\ASUS\EC_Logs\EC_Update.txt` | **EC DLL version history with timestamps** — the money log for EC-related regressions |

## 3. Driver version ≠ EC DLL version

`pnputil /enum-drivers` lists several stale `asussci2` packages coexisting. Per FileRepository folder:

```powershell
Get-ChildItem 'C:\Windows\System32\DriverStore\FileRepository' -Directory -Filter 'asussci2.inf_amd64*' |
  ForEach-Object {
    $inf = Join-Path $_.FullName 'asussci2.inf'
    $dll = Join-Path $_.FullName 'AsusECDLL\AsusEC_X64.dll'
    [pscustomobject]@{
      Pkg = $_.Name
      DriverVer = if (Test-Path $inf) { (Select-String $inf -Pattern 'DriverVer' | Select-Object -First 1).Line.Trim() }
      EcDll = if (Test-Path $dll) { (Get-Item $dll).VersionInfo.FileVersion } else { '-' }
    }
  }
```

- Rolling back the *driver* (`AsusWmiAcpi.sys`) does **not** roll back `AsusEC_X64.dll` — they live in
  separate folders inside the same package. Check both.
- The old package usually remains on disk → a downgrade target exists **without downloading anything**.

## 4. Does the BIOS package even contain EC firmware?

Before telling anyone "flash the BIOS to match the EC", prove the payload exists:

- Unpack the capsule, parse FVs/FFS files, and search **both ASCII and UTF-16LE** for EC markers
  (`IT8987`, `IT8xxx`, `ECFW`, `PcdECFwVersion`, `Low Power S0 Idle`, `Modern Standby`).
- Run an entropy scan for ≥32 KB string-less high-entropy blocks (an encrypted/compressed EC image).
- On this platform: only a 48-byte `$JIG$ … IT8987` identity block and AMD CPM token names
  (`PcdModernStandbyEnable`) existed — **no EC firmware at all**, so a BIOS flash cannot fix an
  EC/DLL pairing mismatch. UTF-16 setup strings also reveal whether a BIOS menu option exists:
  "Sleep Mode" / "Low Power S0 Idle" had 0 hits; the only "Modern Standby" string was AMD CBS
  security-level prose.

## 5. Keep the pipeline closed during tests

Windows Update re-delivers ASUS packages within hours of a manual downgrade:

```powershell
Get-AppxPackage *ASUSPCAssistant* | Remove-AppxPackage
Set-Service ASUSSoftwareManager -StartupType Manual   # ASUS Live Update
reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\DriverSearching" /v SearchOrderConfig /t REG_DWORD /d 0 /f
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" /v ExcludeWUDriversInQualityUpdate /t REG_DWORD /d 1 /f
```

Record driver + EC DLL + firmware (ESRT entries) versions **at the moment of every test**, or the
result is unattributable. ESRT: `Get-PnpDevice -InstanceId 'UEFI\RES_*'` + `DEVPKEY_Device_FirmwareVersion`
(PD-controller entries show up as e.g. "ITE PD" fwver 35).
