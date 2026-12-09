# wake-armed-audit.ps1 — who can actually wake this machine?
# Read-only, no elevation. Run: powershell -NoProfile -File wake-armed-audit.ps1
# Answers "input does nothing" by separating DEVICE arming from OS-level suppression.

Write-Output "=== powercfg /devicequery wake_armed (can wake) ==="
powercfg /devicequery wake_armed

Write-Output "`n=== powercfg /devicequery wake_programmable (could be armed) ==="
powercfg /devicequery wake_programmable

Write-Output "`n=== per-device wake-enable bit (MSPower_DeviceWakeEnable) ==="
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceWakeEnable -ErrorAction SilentlyContinue |
  ForEach-Object {
    $inst = ($_.InstanceName -replace '_0$','') -replace '\\\\','\'
    $p = Get-PnpDevice -InstanceId $inst -ErrorAction SilentlyContinue
    [pscustomobject]@{
      Enable   = $_.Enable
      Name     = if ($p) { $p.FriendlyName } else { '<not resolved>' }
      Class    = if ($p) { $p.Class } else { '' }
      Instance = $inst
    }
  } | Format-Table -AutoSize

Write-Output "`n=== mice / keyboards / HID present ==="
Get-PnpDevice -Class Mouse,Keyboard,HIDClass -Status OK -ErrorAction SilentlyContinue |
  Select-Object Class, FriendlyName, InstanceId | Format-Table -AutoSize

Write-Output "`n=== Kernel-Power 506/507 (MS enter / exit), last 2 days ==="
Get-WinEvent -FilterHashtable @{
    LogName      = 'System'
    ProviderName = 'Microsoft-Windows-Kernel-Power'
    Id           = 506,507
    StartTime    = (Get-Date).AddDays(-2)
  } -ErrorAction SilentlyContinue |
  Sort-Object TimeCreated |
  ForEach-Object { "$($_.TimeCreated.ToString('MM-dd HH:mm:ss.fff'))  id=$($_.Id)  $((($_.Message -split "`n")[0]).Trim())" }

Write-Output "`n=== sleep vs display timeout (0 = never) ==="
$s = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -Name ActivePowerScheme).ActivePowerScheme
$base = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes\' + $s
$pairs = @(
  @{ n='STANDBYIDLE (sleep)';   p="$base\238c9fa8-0aad-41ed-83f4-97be242c8f20\29f6c1db-86da-48c5-9fdb-f2b67b1f44da" },
  @{ n='VIDEOIDLE (display)';   p="$base\7516b95f-f776-4464-8c53-06167f40cc99\3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e" }
)
foreach ($x in $pairs) {
  if (Test-Path $x.p) { $v = Get-ItemProperty $x.p; "{0}  AC={1}  DC={2}" -f $x.n, $v.ACSettingIndex, $v.DCSettingIndex }
  else { "$($x.n)  <absent>" }
}
Write-Output "`nNote: on Modern Standby systems display-off IS standby entry; STANDBYIDLE=0 does not prevent Kernel-Power 506."
