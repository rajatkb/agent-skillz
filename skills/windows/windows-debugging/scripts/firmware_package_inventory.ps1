#Requires -RunAsAdministrator
<#
  firmware_package_inventory.ps1 — read-only inventory for "is it firmware / did the
  update actually land / what does this vendor package install?" questions.

  Writes a report to %TEMP%\fw_inventory.txt and prints the path.

  Covers:
    1. ESRT firmware components (UEFI\RES_*) — fwver per component; proves a flash landed
    2. Component-firmware HID channels (vendor EC/keyboard updaters) + health
    3. DriverStore packages: DriverVer from the INF + hashes of .sys/.dll/.inf
       -> use this to prove whether a "new" package actually changed anything, and to
          see how much user-mode payload a driver rollback would NOT remove
    4. Any device currently in an error state

  Reads only. No writes to the registry or devices.
  Pass -Filter 'asussci2' to focus the DriverStore section on one INF family.
#>
param(
  [string]$Filter = '*',
  [string]$OutFile = (Join-Path $env:TEMP 'fw_inventory.txt')
)

$r = New-Object System.Collections.Generic.List[string]
$r.Add("=== firmware inventory  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===")
$r.Add("BIOS: " + (Get-CimInstance Win32_BIOS).SMBIOSBIOSVersion)
$r.Add("")

$r.Add("--- 1. ESRT firmware components (UEFI\RES_*) ---")
Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
  Where-Object { $_.InstanceId -like 'UEFI\RES_*' } | ForEach-Object {
    $fv = Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_FirmwareVersion' -ErrorAction SilentlyContinue
    $dv = Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion'    -ErrorAction SilentlyContinue
    $dd = Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_DriverDate'       -ErrorAction SilentlyContinue
    $r.Add(('{0,-26} {1,-48} fwver={2,-10} drvver={3} date={4}' -f `
      $_.FriendlyName, $_.InstanceId, $fv.Data, $dv.Data, $dd.Data))
  }
$r.Add("")

$r.Add("--- 2. Component-firmware channels (HID / class Firmware) ---")
$comp = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
        Where-Object { $_.Class -eq 'Firmware' -or $_.FriendlyName -match 'Component Firmware|Firmware Update' }
if (-not $comp) { $r.Add("  none found") }
else {
  foreach ($d in $comp) {
    $svc = Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_Service'       -ErrorAction SilentlyContinue
    $ver = Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion' -ErrorAction SilentlyContinue
    $r.Add(('{0,-34} {1,-46} status={2,-8} problem={3,-4} svc={4} v={5}' -f `
      $d.FriendlyName, $d.InstanceId, $d.Status, $d.Problem, $svc.Data, $ver.Data))
  }
}
$r.Add("  (a WUDFRd failure with status 0xC0000365 / Kernel-PnP 219 means the EC/component")
$r.Add("   update channel is broken -> updates can silently not apply)")
$r.Add("")

$r.Add("--- 3. DriverStore packages matching '$Filter' ---")
$repos = Get-ChildItem 'C:\Windows\System32\DriverStore\FileRepository' -Directory -Filter "$Filter.inf_amd64*" -ErrorAction SilentlyContinue
if (-not $repos) { $r.Add("  no repo matched") }
foreach ($repo in $repos) {
  $inf = Get-ChildItem $repo.FullName -Filter *.inf -ErrorAction SilentlyContinue | Select-Object -First 1
  $dv  = if ($inf) { (Select-String -Path $inf.FullName -Pattern 'DriverVer\s*=' -ErrorAction SilentlyContinue | Select-Object -First 1).Line.Trim() } else { '?' }
  $r.Add("REPO: $($repo.Name)   $dv")
  $files = Get-ChildItem $repo.FullName -Recurse -File -ErrorAction SilentlyContinue |
           Where-Object { $_.Extension -match '^\.(sys|dll|exe|inf)$' }
  $r.Add(('  payload: {0} files, {1:N1} MB total  (only .sys is restored by an INF rollback)' -f `
    $files.Count, (($files | Measure-Object Length -Sum).Sum / 1MB)))
  foreach ($f in $files) {
    $h = (Get-FileHash $f.FullName -Algorithm SHA256 -ErrorAction SilentlyContinue).Hash
    $r.Add(('   {0,-56} {1,9} {2}' -f $f.FullName.Replace($repo.FullName + '\',''), $f.Length, $h.Substring(0,16)))
  }
  $r.Add("")
}

$r.Add("--- 4. Devices not in OK state ---")
$bad = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.Status -ne 'OK' }
if (-not $bad) { $r.Add("  none") } else {
  foreach ($d in $bad) { $r.Add(('{0,-40} {1,-8} problem={2} {3}' -f $d.FriendlyName, $d.Status, $d.Problem, $d.InstanceId)) }
}

$r | Out-File -Encoding utf8 $OutFile
Write-Output $OutFile
