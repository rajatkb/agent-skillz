#requires -Version 5.1
<#
.SYNOPSIS
  Sample per-device D-state (PD_MostRecentPowerState) across a display-off / Modern Standby
  window, to prove whether anything in the input path actually powers down.

.DESCRIPTION
  Reads DEVPKEY_Device_PowerData (CM_POWER_DATA) for devices matching -Patterns and logs
  1=D0 2=D1 3=D2 4=D3 every -IntervalSec seconds.

  Use with watch-display-requests.ps1 and the Caps Lock LED to fill in the three-layer
  verdict table in references/input-suppression-and-display-on.md:
     device powered  -> this script
     input processed -> Caps Lock LED (ask the user)
     display request -> watch-display-requests.ps1

  Expectation while the panel is off and the user clicks:
     D0 for GPIO / I2C-HID / touchpad / keyboard / xHCI  => hardware healthy, fault is above
     D3 for any of them                                  => that device's wake line is dead

.EXAMPLE
  # 7 minutes, default device set, then run the dark-window cycle
  powershell -ExecutionPolicy Bypass -File .\device-dstate-sampler.ps1 -Seconds 420
#>
param(
  [int]$Seconds = 420,
  [int]$IntervalSec = 2,
  [string]$OutFile = (Join-Path $env:TEMP 'dstate.log'),
  [string[]]$Patterns = @(
    'ACPI\AMDI0030*',              # AMD GPIO controller  - owns the touchpad INT line
    'ACPI\AMDI0010*',              # AMD I2C controllers  - touchpad data bus
    'ACPI\ASCE1206*',              # I2C HID device (touchpad transport)
    'ACPI\AMDI000A*',              # AMD Micro PEP
    'PCI\VEN_1022&DEV_151F*',      # xHCI 2.0
    'PCI\VEN_1022&DEV_151C*',      # USB4 host router
    'HID\ASCE1206&Col01*',         # touchpad mouse collection
    'HID\VID_0B05&PID_19B6&Col04*',# ASUS internal keyboard
    'HID\VID_0B05&PID_19B6&Col0A*',# ASUS keyboard mouse collection
    'USB\VID_0B05&PID_19B6\*'      # ASUS keyboard device node
  )
)

$ErrorActionPreference = 'SilentlyContinue'
if (Test-Path $OutFile) { Remove-Item $OutFile -Force }

$ids = @()
foreach ($p in $Patterns) {
  $ids += (Get-PnpDevice | Where-Object { $_.InstanceId -like $p } | Select-Object -ExpandProperty InstanceId)
}
$ids = $ids | Sort-Object -Unique

$map = @{ 0 = '?'; 1 = 'D0'; 2 = 'D1'; 3 = 'D2'; 4 = 'D3' }
$short = @{}
foreach ($id in $ids) {
  $short[$id] = ($id -replace '^ACPI\\','' -replace '^HID\\','' -replace '^USB\\','' -replace '^PCI\\VEN_1022&DEV_','pci')
}

Add-Content $OutFile ("# devices: {0}  (1=D0 2=D1 3=D2 4=D3)" -f $ids.Count)
foreach ($id in $ids) { Add-Content $OutFile ("#   {0}  <-  {1}" -f $short[$id], $id) }

$end = (Get-Date).AddSeconds($Seconds)
while ((Get-Date) -lt $end) {
  $parts = @()
  foreach ($id in $ids) {
    $pd = (Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_PowerData').Data
    $st = '?'
    if ($pd -is [byte[]] -and $pd.Length -ge 8) {
      # PD_MostRecentPowerState is the DWORD at offset 4
      $v = [int][BitConverter]::ToUInt32($pd, 4)
      $st = if ($map.ContainsKey($v)) { $map[$v] } else { "?$v" }
    }
    $parts += ($short[$id] + '=' + $st)
  }
  Add-Content $OutFile ((Get-Date).ToString('HH:mm:ss') + ' | ' + ($parts -join ' '))
  Start-Sleep -Seconds $IntervalSec
}

Write-Output ("sampled {0} devices -> {1}" -f $ids.Count, $OutFile)
Write-Output "Correlate against Kernel-Power 506/507 entry/exit times (scripts/kernel-power-sessions.ps1)."
