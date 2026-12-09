# deviceremoval_report.ps1 — Kernel-PnP 1010 "surprise removed" report
#
# Purpose: find devices that left the bus while the machine was blanked/in standby.
# Explains BOTH "input cannot wake it" (device absent) and the Windows
# device-disconnect chime the user heard while away.
#
# Usage (elevated not required for reading this channel, but harmless):
#   powershell -NoProfile -ExecutionPolicy Bypass -File deviceremoval_report.ps1 -Days 7
#   powershell -NoProfile -File deviceremoval_report.ps1 -Days 7 -Out C:\Users\<u>\AppData\Local\Temp\removals.txt
#
# Pairs with references/modern-standby-wake-forensics.md §15.

param(
    [int]$Days = 7,
    [string]$Out = "$env:TEMP\deviceremoval_report.txt"
)

$lines = New-Object System.Collections.Generic.List[string]
function W($m) { $lines.Add($m) }

$W("=== Kernel-PnP surprise removals, last $Days day(s) ===")
$W("generated: " + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
$W("")

$log = 'Microsoft-Windows-Kernel-PnP/Device Management'
try {
    $ev = Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = (Get-Date).AddDays(-$Days) } -ErrorAction Stop |
          Where-Object { $_.Message -match 'surprise removed' }
} catch {
    $W("ERROR reading $log : " + $_.Exception.Message)
    $ev = $null
}

if (-not $ev) {
    $W("No surprise-removal events found in window.")
} else {
    # --- per-day counts: the regression-dating view -----------------------
    $W("--- per-day counts ---")
    $ev | ForEach-Object { $_.TimeCreated.ToString('yyyy-MM-dd') } |
        Group-Object | Sort-Object Name |
        ForEach-Object { $W(('{0}  {1,4} removals' -f $_.Name, $_.Count)) }
    $W("")

    # --- per-device-family counts ----------------------------------------
    $W("--- per device family ---")
    $fam = foreach ($e in $ev) {
        $m = ($e.Message -replace '\s+', ' ')
        if ($m -match '(SWD\\MMDEVAPI)\\([^ ]+)')  { "MMDEVAPI (audio endpoint)" }
        elseif ($m -match 'BTHLE|BTHENUM|\{00001812')     { "Bluetooth HID/BLE" }
        elseif ($m -match 'VID_([0-9A-Fa-f]{4})&PID_([0-9A-Fa-f]{4})') { "USB " + $Matches[1] + ":" + $Matches[2] }
        elseif ($m -match '(SWD\\SGDEVAPI)')      { "SGDEVAPI (virtual)" }
        else { "other" }
    }
    $fam | Group-Object | Sort-Object Count -Descending |
        ForEach-Object { $W(('{0,4}  {1}' -f $_.Count, $_.Name)) }
    $W("")

    # --- chronological detail with audio endpoints resolved ---------------
    $W("--- chronological detail ---")
    $cache = @{}
    foreach ($e in ($ev | Sort-Object TimeCreated)) {
        $msg = ($e.Message -replace '\s+', ' ')
        $extra = ""
        if ($msg -match 'MMDEVAPI\\\{([0-9a-fA-F\-]{36})\}') {
            $g = '{' + $Matches[1] + '}'
            if (-not $cache.ContainsKey($g)) {
                $p = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render\$g\Properties"
                if (Test-Path $p) {
                    $k = Get-ItemProperty $p
                    $fn = $k.'{a45c254e-df1c-4efd-8020-67d146a850e0},2'
                    $dd = $k.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'
                    $cache[$g] = ("{0} / {1}" -f $fn, $dd)
                } else { $cache[$g] = "unresolved $g" }
            }
            $extra = "   <== " + $cache[$g]
        }
        $W($e.TimeCreated.ToString('MM-dd HH:mm:ss') + '  ' + $msg.Substring(0, [Math]::Min(170, $msg.Length)) + $extra)
    }
}

$W("")
$W("Interpretation: an audio endpoint removed at EVERY blank = GPU display link torn")
$W("down (not merely blanked). A USB composite removed with a large 'Count of devices")
$W("removed' = keyboard/mouse left the bus during standby -> cannot deliver wake input,")
$W("and the removal plays the Windows disconnect chime.")

$lines | Out-File -Encoding utf8 $Out
$lines | ForEach-Object { Write-Output $_ }
Write-Output ""
Write-Output "written to: $Out"
