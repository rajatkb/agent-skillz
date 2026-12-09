<#
.SYNOPSIS
  One-pass Modern Standby wake audit. READ-ONLY - changes no settings.

.DESCRIPTION
  Answers, in one run:
    1. What has actually woken the machine (Kernel-Power 507 exit reasons, N days).
    2. What is armed / programmable as a wake source right now.
    3. Which devices have "turn off to save power" / "allow to wake" set (root\WMI classes).
    4. Per-device CM_POWER_DATA: capability bits + deepest system wake (0x7F = S0-only
       device wake, 0x89 = real platform wake).
    5. Recent Kernel-PnP 219 / WUDFRd 0xC0000365 failures (G14/Kernel-PnP root cause).

.PARAMETER Days
  Look-back window for 507 events. Default 7.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\StandbyWakeAudit.ps1 -Days 3

.NOTES
  Elevation recommended (507 enumeration + powercfg devicequery).
  See references/standby-wake-capability-and-pnp219.md for interpretation.
#>
param([int]$Days = 7)

$ErrorActionPreference = 'SilentlyContinue'
function H($t) { Write-Host ''; Write-Host "=== $t ===" -ForegroundColor Cyan }

$DEVSTATE = @{ 0 = 'Unspecified'; 1 = 'Working(S0)'; 2 = 'S1'; 3 = 'S2'; 4 = 'S3'; 5 = 'S4'; 6 = 'S5' }

function Decode-Capabilities([uint32]$c) {
  $f = @()
  if ($c -band 0x01) { $f += 'D0' }
  if ($c -band 0x02) { $f += 'D1' }
  if ($c -band 0x04) { $f += 'D2' }
  if ($c -band 0x08) { $f += 'D3' }
  if ($c -band 0x10) { $f += 'WkD0' }
  if ($c -band 0x20) { $f += 'WkD1' }
  if ($c -band 0x40) { $f += 'WkD2' }
  if ($c -band 0x80) { $f += 'WkD3' }
  return ($f -join ',')
}

H "Wake-capability audit  (window: $Days days, run $(Get-Date -Format 'yyyy-MM-dd HH:mm'))"

# ---------------------------------------------------------------- 1. what woke it
H "1. Exit reasons (Kernel-Power 507)"
$ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 507; StartTime = (Get-Date).AddDays(-$Days) })
if ($ev.Count -eq 0) {
  Write-Host '  no 507 events in window'
}
else {
  $hist = @{}
  foreach ($e in $ev) {
    $line = ($e.Message -split "`r?`n") | Where-Object { $_ -match 'Reason' } | Select-Object -First 1
    $r = if ($line) { ($line -replace '.*Reason:\s*', '').Trim() } else { '(unparsed)' }
    if ($hist.ContainsKey($r)) { $hist[$r]++ } else { $hist[$r] = 1 }
  }
  Write-Host ("  sessions: {0}" -f $ev.Count)
  $hist.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object {
    Write-Host ("    {0,-42} {1}" -f $_.Key, $_.Value)
  }
  Write-Host '  (a dead input-wake shows as Power Button dominating; input/lid/timer rows prove routing works)'
}

# ---------------------------------------------------------------- 2. armed / programmable
H "2. Armed and programmable wake sources"
Write-Host '  ARMED (wake_armed):'
(powercfg -devicequery wake_armed) | ForEach-Object { Write-Host "    $_" }
Write-Host '  PROGRAMMABLE (wake_programmable):'
(powercfg -devicequery wake_programmable) | ForEach-Object { Write-Host "    $_" }
Write-Host '  WAKE TIMERS:'
(powercfg /waketimers) | ForEach-Object { Write-Host "    $_" }

# ---------------------------------------------------------------- 3. device-manager checkboxes
H "3. Power-management checkboxes (root\WMI - registry Enum scan is unreliable)"
$en = @(Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceEnable)
$wk = @(Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceWakeEnable)
Write-Host '  "Allow the computer to turn off this device to save power" = True:'
$en | Where-Object { $_.Enable } | ForEach-Object { Write-Host ("    {0}" -f $_.InstanceName) }
Write-Host '  "Allow this device to wake the computer":'
$wk | ForEach-Object { Write-Host ("    WakeEnable={0,-5} {1}" -f $_.Enable, $_.InstanceName) }
Write-Host '  (Kernel-PnP 219 fix on ASUS G14: set USB\VID_0B05&PID_19B6 to Enable=False)'

# ---------------------------------------------------------------- 4. CM_POWER_DATA
H "4. CM_POWER_DATA per input device (caps + deepest system wake)"
$ids = @()
$ids += (Get-PnpDevice -Class HIDClass | Select-Object -ExpandProperty InstanceId)
$ids += (Get-PnpDevice | Where-Object { $_.InstanceId -match '^USB\\VID_(0B05|258A|046D|13D3)' -or $_.InstanceId -like 'ACPI\ASCE*' } | Select-Object -ExpandProperty InstanceId)

foreach ($id in ($ids | Sort-Object -Unique)) {
  $dev = Get-PnpDevice -InstanceId $id
  if (-not $dev) { continue }
  $pd = (Get-PnpDeviceProperty -InstanceId $id -KeyName 'DEVPKEY_Device_PowerData').Data
  if (-not ($pd -is [byte[]]) -or $pd.Length -lt 56) { continue }
  $caps = [BitConverter]::ToUInt32($pd, 8)
  $deep = [BitConverter]::ToUInt32($pd, 52)
  $deepName = if ($DEVSTATE.ContainsKey([int]$deep)) { $DEVSTATE[[int]$deep] } else { "$deep" }
  $verdict = if (($caps -band 0x80) -or ($deep -ge 4)) { 'PLATFORM-WAKE' } else { 'S0-only' }
  $name = $dev.FriendlyName
  if ($name.Length -gt 38) { $name = $name.Substring(0, 38) }
  Write-Host ("    {0,-38} caps=0x{1:X4} [{2,-22}] deepest={3,-12} {4}" -f $name, $caps, (Decode-Capabilities $caps), $deepName, $verdict)
}

# ---------------------------------------------------------------- 5. Kernel-PnP 219
H "5. Kernel-PnP 219 (WUDFRd failed to load) - last $Days days"
$pnp = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-PnP'; Id = 219; StartTime = (Get-Date).AddDays(-$Days) })
Write-Host ("  occurrences: {0}" -f $pnp.Count)
$pnp | Group-Object { if ($_.Message -match 'Device:\s*(\S+)') { $matches[1] } else { '?' } } |
  Sort-Object Count -Descending | Select-Object -First 6 | ForEach-Object {
  Write-Host ("    {0,4}x  {1}" -f $_.Count, $_.Name)
}
if ($pnp.Count -gt 0) { Write-Host '  -> matches the documented G14/GA403WR WUDFRd-at-wake root cause' }

H "Done - read references/standby-wake-capability-and-pnp219.md before drawing conclusions"
