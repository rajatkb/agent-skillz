# kernel-power-sessions.ps1 — Kernel-Power 506/507 session table
#
# Prints one line per standby session with the payload fields that decide
# "screen-off but awake" vs "real sleep", plus the exit reason.
# Key discriminator: SleepEntered=false + drips=0  ->  nothing slept; the
# failure is display-on, NOT wake routing.
#
# Usage (elevated recommended):
#   powershell -NoProfile -File kernel-power-sessions.ps1 -MaxEvents 40
#   powershell -NoProfile -File kernel-power-sessions.ps1 -Days 2

param(
    [int]$MaxEvents = 40,
    [int]$Days = 0
)

$filter = @{
    LogName      = 'System'
    ProviderName = 'Microsoft-Windows-Kernel-Power'
    Id           = 506, 507
}
if ($Days -gt 0) { $filter['StartTime'] = (Get-Date).AddDays(-$Days) }

$ev = @(Get-WinEvent -FilterHashtable $filter -MaxEvents $MaxEvents -ErrorAction SilentlyContinue |
        Sort-Object TimeCreated)

foreach ($e in $ev) {
    $x = [xml]$e.ToXml()
    $d = @{}
    $x.Event.EventData.Data | ForEach-Object { $d[$_.Name] = $_.'#text' }

    if ($e.Id -eq 506) {
        '{0} ENTER  reason={1}  lid={2}  extMon={3}' -f `
            $e.TimeCreated.ToString('MM-dd HH:mm:ss'), $d['Reason'], $d['LidOpenState'], $d['ExternalMonitorConnectedState']
        continue
    }

    $line = ($e.Message -split "`r?`n") | Where-Object { $_ -match 'Reason' } | Select-Object -First 1
    $reason = if ($line) { ($line -replace '.*Reason:\s*', '').Trim() } else { '?' }

    $sleepSec = if ($d['SleepDurationInUs'])    { [math]::Round([double]$d['SleepDurationInUs'] / 1e6, 1) }    else { 0 }
    $offSec   = if ($d['ScreenOffDurationInUs']) { [math]::Round([double]$d['ScreenOffDurationInUs'] / 1e6, 1) } else { 0 }

    '{0} EXIT   {1,-26} sleepEntered={2,-5} sleep={3,8}s screenOff={4,8}s drips={5} monOn={6}ms' -f `
        $e.TimeCreated.ToString('MM-dd HH:mm:ss'), $reason, $d['SleepEntered'], $sleepSec, $offSec,
        $d['DripsResidencyInUs'], $d['MonitorPowerOnTime']
}

''
'--- exit reasons in this window ---'
$ev | Where-Object Id -eq 507 | ForEach-Object {
    $l = ($_.Message -split "`r?`n") | Where-Object { $_ -match 'Reason' } | Select-Object -First 1
    if ($l) { ($l -replace '.*Reason:\s*', '').Trim() } else { '?' }
} | Group-Object | Sort-Object Count -Descending | ForEach-Object { '{0,5}  {1}' -f $_.Count, $_.Name }
