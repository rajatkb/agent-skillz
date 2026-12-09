# Wake forensics — deep probes (vendor-package attribution, raw HID read)

Extends chapter 10 of SKILL.md. Use when the basics (sleepstudy exits, wake arming,
GPE trace, ACPI tables) already say "no wake event is ever raised" and you need to
either (a) attribute the regression to a specific vendor component, or (b) prove
whether input reaches user mode while the panel is dark.

## 1. Raw HID report reader (does input reach user mode during standby?)

ETW `Microsoft-Windows-Input-HIDCLASS` does NOT log per-report events (only provider
lifecycle IDs 1/2/3), so its silence proves nothing. Low-level hooks miss the secure
desktop, and Raw Input needs the focused window. The only reliable user-mode probe is
to **open the HID collection handle directly** — the HID class driver multiplexes input
reports to every open handle regardless of focus/desktop/lock state.

Reader: `scripts/hid-report-reader.cs` (compile with
`C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /target:exe /out:... file.cs`).

### Device-path rules — these cost three failed builds, get them right first time

1. Enumerate from the registry, not SetupAPI (avoids `SP_DEVICE_INTERFACE_DETAIL_DATA`
   cbSize/alignment marshalling on x64):
   `HKLM\SYSTEM\CurrentControlSet\Control\DeviceClasses\{4d1e55b2-f16f-11cf-88cb-001111000030}`
2. Subkey names look like `##?#HID#ASCE1206&Col01#4&b24e9bc&0&0000#{guid}`.
   Convert ONLY the `##?#` prefix to `\\?\`. **Keep the `#` separators** — do not turn
   them into backslashes. `\\?\HID#VID_0B05&PID_19B6&Col04#...#{guid}` is the valid form.
3. `CreateFile(path, GENERIC_READ, FILE_SHARE_READ|FILE_SHARE_WRITE, OPEN_EXISTING)`.
4. Error meanings seen in practice:
   - `err=3` (ERROR_PATH_NOT_FOUND) → path malformed (doubled backslash after `?`,
     or `#` wrongly converted to `\`). Fix the transform, not the flags.
   - `err=5` / `err=32` (ACCESS_DENIED / SHARING_VIOLATION) → another process holds the
     collection exclusively. On ASUS laptops `AsusPTPService` owns the precision
     touchpad collections (`HID\ASCE1206&Col01/Col02`), so the touchpad cannot be read
     while it runs. Keyboard collections usually open fine.
5. In C#, build the prefix without backslash literals — escaping is the usual bug:
   `char bs = (char)92; string p = new string(new char[] { bs, bs, (char)63, bs }) + n.Substring(4);`

Interpretation during a dark window:
- `REPORT` lines while dark → input reaches user mode → break is in wake routing (EC/ACPI).
- No `REPORT` lines until after the power button → HID delivery itself stops during standby.

### The control test that makes this conclusive (run it, don't guess)

Raw report counts are ambiguous on their own — the same device may emit background chatter.
Run the reader twice: **panel on** while pressing keys, then **panel off** while pressing the
same keys. Compare the *signatures* (interface, length, leading bytes), not the counts.

### ASUS keyboards never emit boot-style reports

On `VID_0B05&PID_19B6` the key events arrive on the **vendor collection `Col06`** as 33-byte
reports with report ID `0x5D` (`5D 0A …`, occasional `5D EC 02|B3|B4|B5 …`); `Col02` emits a
2-byte `05 00` frame. There is **no** 8-byte modifier+keycode report anywhere in the stream.

⇒ On ASUS hardware, "no standard keyboard report appeared" proves **nothing**. Always compare
awake vs dark signatures instead of judging report format — judging format led straight to the
wrong conclusion ("keys aren't registering") before the control run contradicted it.

### Verified outcome (GA403WR, Oct 2026) — input IS delivered while dark

| | dark window | awake, same keys |
|---|---|---|
| `Col06` `5D 0A` | 46 | 26 |
| `Col06` `5D EC …` | 5 | 5 |
| `Col02` `05 00` | 3 | 2 |

Identical signatures, while every one of 92 standby sessions still exited `Power Button`.
Conclusion: reports reach user mode during panel-off, and the platform never raises them as a
wake event → the fault is **wake routing (EC/ACPI)**, not device power, not the HID stack.
That is a defensible, RMA-grade statement — and it takes two runs, not a kernel debugger.

Complement with the I2C bus view: `Microsoft-Windows-SPB-HIDI2C` at verbose logs transport
traffic. Bursts aligned to your taps while dark = device is alive and reporting on the bus.

Measured example: two bursts of 410 and 1280 events (IDs `1010`–`1014`, 338 of each) landed
inside a 19 s dark window matching two touchpad taps, with **no ID `1020`** ("Reset Command
sent to HIDI2C device") and **zero events in the three quiet minutes before** panel-off —
a clean baseline that proves the bursts were the taps and the touchpad was not being reset.

## 2. Who pushed the change? (Windows Update attribution)

Vendor drivers/software arrive as WU updates and re-apply themselves; a rollback that
"didn't work" may simply have been overwritten. Always date the change before blaming code.

- `Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-WindowsUpdateClient'}`
  — `Id=43` "Installation Started: …", `Id=19` "Installation Successful: …" and the message
  **names the publisher/package** (e.g. `9N7R5S6B0ZZH-B9ECED6F.ASUSPCAssistant`,
  `ASUSTeK COMPUTER INC. Driver Update (10.1.2.2)`). A Store app can be the trojan horse
  that silently runs a vendor driver installer.
- `C:\Windows\INF\setupapi.dev.log` — find the section header
  `>>> [Device Install (DiInstallDriver) - ...]`, then read the `flq:` copy lines: they
  reveal the **staging path and installer name/version**, e.g.
  `C:\Windows\Temp\is-XXXX.tmp\ASUSSystemControlInterfacev3_ASUS_Z_V3.1.73.0_18168\20261029110056\…`
  (`is-*.tmp` = Inno Setup; the numeric folder is the unpack timestamp).
- DriverStore holds every version side by side — enumerate
  `C:\Windows\System32\DriverStore\FileRepository\<inf>_amd64_*`, read each `DriverVer`,
  and compare payload versions (e.g. `AsusECDLL\AsusEC_X64.dll` 2.0.0.1 vs 2.0.0.4).
  `pnputil /enum-drivers` maps published `oemNN.inf` → original INF + DriverVer.
- Vendor logs worth knowing: `C:\ProgramData\ASUS\EC_Logs\EC_Update.txt` (EC DLL version
  history with timestamps — this is how a DLL bump was dated to the minute),
  `…\AsusSoftwareManager\AsusLiveUpdate\Filter_Updateitems.log` (what the vendor updater
  offers and filters), `…\InstallerLog\ASCIInstaller.log`.

## 3. Firmware identity (ESRT) and BIOS-package contents

- Firmware components are PnP devices `UEFI\RES_{GUID}`; read
  `DEVPKEY_Device_FirmwareVersion`. Entries are often unlabelled ("Device Firmware") until
  a capsule update lands — after a PD firmware update one read **"ITE PD" fwver=35**.
- Does the BIOS package even contain EC firmware? Prove or disprove rather than assume:
  unzip → `_FVH` scan → FFS walk → LZMA-decompress volumes → string/entropy scan for
  EC markers (`IT8987`, `ECFW`) and for 32 KB+ high-entropy string-less blobs. In the
  GA403WR 312 package: no EC image, only a 48-byte `$JIG$ … IT8987` identity block and a
  `PcdECFwVersion` build token → **a BIOS flash cannot update the EC on this model**.

## 3b. Reading an AsusEC DLL diff (and not over-claiming it)

Old and new vendor packages stay side by side in the DriverStore, so the EC layer can be
diffed without downloading anything (`…\asussci2.inf_amd64_*\AsusECDLL\AsusEC_X64.dll`,
check `VersionInfo.FileVersion`): 2.0.0.1 → 2.0.0.4 added `BCryptSignHash`/`VerifySignature`,
`GenerateChallengeNonce`, `CheckSignTask` and an `[Ext3rdCmd][IOCTL]` error ladder
(`EC_DLL_NOT_AUTHENTICATED`, `EC_DRV_CHALLENGE_FAILED`, `EC_DRV_RESPONSE_REJECTED`,
`EC_DRV_VERSION_INCORRECT`), while the `(MAPMEM) HalTranslatephysicalAddress` /
`ZwMapViewOfSection` physical-mapping strings disappeared — i.e. the EC access path moved from
direct memory mapping to HID transport with in-DLL authentication.

Two traps that sent this investigation the wrong way twice:

- `Ext3rdCmd` is the DLL's **own external-command transport**, not "third-party applications";
  the auth check runs *inside* the DLL, so this is not an EC-firmware key handshake. Inferred
  "new signed protocol the EC can't answer" was wrong.
- There is **no switch** to disable it (`DisableSign`/`SignEnable`/`SkipVerify`/ini-json
  toggles: zero hits; `RegLegacy` is a WinTrust struct field, not a flag). The clean A/B is to
  install the older package, not to patch a signed DLL.
- Falsifier to run before believing any of this: do the vendor's own EC functions still work
  (Fn+F7 backlight, Fn+F5 fan mode)? If yes, EC communication is healthy and an "auth blocks
  all EC writes" theory collapses. Also confirm no process has the DLL loaded at all.

## 4. Discipline pitfalls (learned the hard way, each cost a wrong conclusion)

- **Verify the component is actually running before blaming it.** Before attributing a
  regression to a DLL/driver, check it is loaded: enumerate process modules
  (`Get-Process | % { $_.Modules | ? ModuleName -match 'X' }`) and service states.
  `AsusEC_X64.dll` was blamed for hours while nothing had it loaded.
- **Label every claim**: verified / inferred / unknown. When a conclusion rests on a
  timestamp correlation, state what observation would falsify it, and check the cheapest
  falsifier first (does the vendor's own EC function still work? do Fn hotkeys respond?).
- Check for **superseded work**: re-read versions at test time — WU may have replaced the
  thing you downgraded minutes earlier.
- Long standbys (~35 min+) can genuinely surprise-remove USB devices (Kernel-PnP 1010);
  that is a separate bug from a short-standby wake failure — do not merge them.

## 5. Running Windows probes from WSL — two mechanical rules

- **PowerShell from zsh eats `$var`/`$_`.** Never inline them; build the script in
  PowerShell here-string, base64-encode as UTF-16LE and run
  `powershell.exe -NoProfile -Command "Start-Process powershell -ArgumentList '-NoProfile','-EncodedCommand','<b64>'"`.
- **Do not use `Start-Process -Verb RunAs -Wait` in a loop.** It queues UAC prompts and
  blocked calls hang for ~3 min. Launch elevated work **without `-Wait`**, have the script
  write a status file, then poll that file from the non-elevated side.
- `logman create trace` rejects multiple `-p` arguments — always use a provider file
  (`-pf prov.txt`, lines `{GUID} <flags> <level>`). `tracerpt -of CSV` puts Clock-Time as a
  FILETIME in column 17 and Duration in 100 ns units.
- **`-max <MB>` silently stops the trace at the cap.** A `-max 60` ACPI trace produced a 63 MB
  ETL and stopped recording ~3 min *before* the test window, so the window showed zero events
  and looked like "no GPE ever fires". Always check the ETL's last timestamp (and size) before
  concluding absence, and size the cap to the window (`-max 500`) or start the trace just
  before the dark cycle. Kernel-Acpi at level 5 runs ~3,100 events/s — hours of it is a firehose.
- `powercfg /systemsleepdiagnostics` is **deprecated**: it prints a redirect and writes no file.
  Use `powercfg /systempowerreport -output <file.html>`; its data is an embedded JSON blob —
  extract sessions with a regex on
  `\{"Type":\d+,"SessionId":\d+,"ActivityLevel":\d+,"EnterReason":"…","ExitReason":"…",…,"Duration":\d+\}`
  (Duration is 100 ns ticks ÷ 1e7 = seconds), not by stripping HTML tags (that yields only
  `${Scope.…}` template placeholders).
- Compiling with csc from PowerShell: `& $csc /nologo /target:exe "/out:$exe" "$src"`. Writing
  `/out:(Join-Path …)` yields `CS2005: Missing file specification for '/out:'` and leaves the
  **old** exe running — which then reproduces the old bug and looks like a failed fix.
