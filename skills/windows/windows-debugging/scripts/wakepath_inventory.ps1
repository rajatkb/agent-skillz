<#
  wakepath_inventory.ps1 — map the firmware/ACPI wake path and each device's declared
  wake capability. Read-only.

  Use when a machine will not wake from input and you need to answer:
    "what is the hardware path, and what software sits on it?"
  Pair with references/modern-standby-wake-forensics.md §17.

  Run (from WSL, avoids quoting issues):
    ENC=$(base64 -w0 < wakepath_inventory.ps1 | iconv -f utf-8 -t utf-16le | base64 -w0)   # or just copy the file to C:\ and run:
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Users\<u>\AppData\Local\Temp\wakepath_inventory.ps1

  Output: console + %TEMP%\wakepath.txt
#>

$out = Join-Path $env:TEMP 'wakepath.txt'
$r = New-Object System.Collections.Generic.List[string]
function Add-Line([string]$s) { $r.Add($s); Write-Host $s }

$dps = @('Unspecified','D0','D1','D2','D3','Maximum')
$sps = @('Unspecified','Working(S0)','S1','S2','S3','Hibernate','Shutdown','Maximum')

function Decode-PowerData([string]$instanceId, [string]$label) {
    $p = Get-PnpDeviceProperty -InstanceId $instanceId -KeyName 'DEVPKEY_Device_PowerData' -ErrorAction SilentlyContinue
    if (-not $p -or -not $p.Data -or $p.Data.Length -lt 56) {
        return ('{0,-34} {1,-52} <NO POWER DATA: cannot be a wake source>' -f $label, $instanceId)
    }
    $b = [byte[]]$p.Data
    $caps = [BitConverter]::ToUInt32($b, 8)
    $deep = [BitConverter]::ToUInt32($b, 52)
    $map = @(); for ($i = 0; $i -lt 7; $i++) { $map += [BitConverter]::ToUInt32($b, 24 + 4 * $i) }
    $cs = @()
    if ($caps -band 0x01) { $cs += 'D0' }; if ($caps -band 0x02) { $cs += 'D1' }
    if ($caps -band 0x04) { $cs += 'D2' }; if ($caps -band 0x08) { $cs += 'D3' }
    if ($caps -band 0x10) { $cs += 'WkD0' }; if ($caps -band 0x20) { $cs += 'WkD1' }
    if ($caps -band 0x40) { $cs += 'WkD2' }; if ($caps -band 0x80) { $cs += 'WkD3' }
    $dw = if ($deep -lt $sps.Count) { $sps[$deep] } else { "?$deep" }
    return ('{0,-34} {1,-52} caps=0x{2:X2} [{3}] inS0->{4} deepestWake={5}' -f `
            $label, $instanceId, $caps, ($cs -join ' '), $dps[$map[1]], $dw)
}

Add-Line "=== wakepath inventory  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ==="
Add-Line ("BIOS: {0}  ({1})" -f (Get-CimInstance Win32_BIOS).SMBIOSBIOSVersion,
                              (Get-CimInstance Win32_BIOS).ReleaseDate)
Add-Line ("Boot: {0}" -f (Get-CimInstance Win32_OperatingSystem).LastBootUpTime)
Add-Line ''

Add-Line '--- ACPI / EC / platform devices ---'
$acpi = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
        Where-Object { $_.InstanceId -match '^ACPI\\' }
foreach ($d in $acpi) {
    $v = Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_DriverVersion' -ErrorAction SilentlyContinue
    $i = Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction SilentlyContinue
    Add-Line ('{0,-46} {1,-44} v={2} inf={3}' -f $d.FriendlyName, $d.InstanceId, $v.Data, $i.Data)
}

Add-Line ''
Add-Line '--- kernel drivers on the wake path ---'
Get-CimInstance Win32_SystemDriver -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match 'Acpi|Asus|^pci$|USBXHCI|hid|i2c|gpio|Bth' } |
    Sort-Object Name |
    ForEach-Object { Add-Line ('{0,-20} state={1,-9} start={2,-8} {3}' -f $_.Name, $_.State, $_.StartMode, $_.PathName) }

Add-Line ''
Add-Line '--- firmware-declared wake capability (CM_POWER_DATA) ---'
$targets = @(
    @('ACPI\PNP0C09\4&272FEA23&0',                    'Embedded Controller'),
    @('ACPI\PNP0C0C\2&DABA3FF&0',                     'ACPI Power Button'),
    @('ACPI\PNP0C0D\2&DABA3FF&0',                     'ACPI Lid'),
    @('ACPI\ASUS2018\2&DABA3FF&0',                    'ASUS System Control Interface')
)
# discover the real input devices rather than hard-coding instance IDs
foreach ($d in (Get-PnpDevice -PresentOnly -Class Keyboard,Mouse -ErrorAction SilentlyContinue)) {
    $targets += ,@($d.InstanceId, $d.FriendlyName)
}
foreach ($t in $targets) { Add-Line (Decode-PowerData $t[0] $t[1]) }

Add-Line ''
Add-Line '--- wake arming ---'
Add-Line 'wake_armed:';        (powercfg -devicequery wake_armed)        2>&1 | ForEach-Object { Add-Line ('  ' + $_) }
Add-Line 'wake_programmable:'; (powercfg -devicequery wake_programmable) 2>&1 | ForEach-Object { Add-Line ('  ' + $_) }
Add-Line 'wake_from_S3_supported:'; (powercfg -devicequery wake_from_S3_supported) 2>&1 | ForEach-Object { Add-Line ('  ' + $_) }
Add-Line ''
Add-Line '--- lastwake ---'
(powercfg /lastwake) 2>&1 | ForEach-Object { Add-Line $_ }

Add-Line ''
Add-Line '--- device-level power policy (Device Manager checkboxes as WMI) ---'
Get-CimInstance -Namespace root/wmi -ClassName MSPower_DeviceWakeEnable -ErrorAction SilentlyContinue |
    ForEach-Object { Add-Line ('WAKE  {0}  Enable={1}' -f $_.InstanceName, $_.Enable) }
Get-CimInstance -Namespace root/wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceName -match 'ROOT_HUB|DEV_151|HID\\|VID_|ASCE' } |
    ForEach-Object { Add-Line ('SLEEP {0}  Enable={1}' -f $_.InstanceName, $_.Enable) }

Add-Line ''
Add-Line '--- settings that can power down USB / PCIe ---'
(powercfg /q SCHEME_CURRENT 2a737441-1930-4402-8d77-b2bebba308a3 48e6b7a6-50f5-4782-a5d4-53bb8f07e226) 2>&1 |
    Select-String 'Current AC|Current DC' | ForEach-Object { Add-Line ('USB selective suspend: ' + $_.Line.Trim()) }
(powercfg /q SCHEME_CURRENT 501a4d13-42af-4429-9fd1-a8218c268e20 ee12f906-d277-404b-b6da-e5fa1a576df5) 2>&1 |
    Select-String 'Current AC|Current DC' | ForEach-Object { Add-Line ('PCIe ASPM: ' + $_.Line.Trim()) }

$r | Out-File -Encoding utf8 $out
Write-Host ''
Write-Host "saved: $out"
