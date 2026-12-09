# monitor-topology-poller.ps1
# Samples which displays Windows considers ACTIVE, plus monitor IDs, every N seconds.
# Use to test the "external-display veto": if the external monitor drops out of the
# active list the moment the panels blank, the input-suppression veto is disarmed then.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File monitor-topology-poller.ps1 -Minutes 12 -Interval 4
#
# No admin needed. Writes tabular lines; line the timestamps up against
# Kernel-Power 506 (session entry) / Win32k 700 (INPUT_SUPPRESS_REQUEST=1).

param(
    [string]$Path = 'C:\Temp\kd\mon.log',
    [int]$Minutes = 12,
    [int]$Interval = 4
)

$dir = Split-Path -Parent $Path
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

$end = (Get-Date).AddMinutes($Minutes)
"start " + (Get-Date).ToString('HH:mm:ss') | Out-File -Encoding utf8 $Path

while ((Get-Date) -lt $end) {
    $t = (Get-Date).ToString('HH:mm:ss')

    $active = try {
        @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBasicDisplayParams -ErrorAction Stop |
            ForEach-Object { ($_.InstanceName -split '\\')[1] + '=active:' + $_.Active }) -join ','
    } catch { 'ERR' }

    $ids = try {
        @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction Stop |
            ForEach-Object {
                $name = ($_.UserFriendlyName | Where-Object { $_ -ne 0 } | ForEach-Object { [char]$_ }) -join ''
                ($_.InstanceName -split '\\')[1] + '=' + $name
            }) -join ','
    } catch { 'ERR' }

    $pnp = try {
        @(Get-PnpDevice -Class Monitor -Status OK -ErrorAction Stop |
            ForEach-Object { $_.FriendlyName }) -join ','
    } catch { 'ERR' }

    ("$t  ACTIVE[$active]  MONIDS[$ids]  PNP[$pnp]") | Out-File -Encoding utf8 -Append $Path
    Start-Sleep -Seconds $Interval
}

"end " + (Get-Date).ToString('HH:mm:ss') | Out-File -Encoding utf8 -Append $Path
