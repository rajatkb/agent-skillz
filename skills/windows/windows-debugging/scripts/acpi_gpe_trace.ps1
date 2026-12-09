<#
.SYNOPSIS
  ACPI GPE / wake trace for Modern Standby diagnosis — start, stop+convert, report.

.DESCRIPTION
  Answers one question: does the platform raise a wake event (GPE) when the user touches
  an input device during a blanked display?
    - GPE fires but on a masked bit  -> Kernel-Acpi ID 2 -> firmware/ACPI-table defect
    - no GPE at all                  -> EC wake routing dead
  Uses a logman provider FILE because `logman ... -p A -p B` is rejected
  ("Argument 'p' has been defined too many times").

.EXAMPLES
  # 1. start (elevated)
  powershell -ExecutionPolicy Bypass -File acpi_gpe_trace.ps1 -Action start
  #    ... user: hands off until panel dark, click/keyboard/touchpad, then power button ...
  # 2. stop + convert (elevated)
  powershell -ExecutionPolicy Bypass -File acpi_gpe_trace.ps1 -Action stop
  # 3. report
  powershell -ExecutionPolicy Bypass -File acpi_gpe_trace.ps1 -Action report

.NOTES
  start/stop need an elevated shell (logman). report does not.
  Trace: Kernel-Acpi (level 5), Kernel-Power (level 4), ACPI Driver Trace (level 5).
  ~70 MB per 2 minutes, capped at 200 MB. Keep the .etl; the .csv is disposable.
#>
[CmdletBinding()]
param(
  [ValidateSet('start','stop','report')] [string]$Action = 'report',
  [string]$Dir  = (Join-Path $env:LOCALAPPDATA 'Temp'),
  [int]$WindowMinutes = 10
)

$ErrorActionPreference = 'Stop'
$session = 'acpit'
$prov    = Join-Path $Dir 'acpi_providers.txt'
$log     = Join-Path $Dir 'acpi_gpe.log'

function Log($m) { "$((Get-Date).ToString('HH:mm:ss'))  $m" | Tee-Object -FilePath $log -Append }

switch ($Action) {

  'start' {
    $lines = @(
      '{C514638F-7723-485B-BCFC-96565D735D4A} 0xFFFFFFFFFFFFFFFF 5',  # Microsoft-Windows-Kernel-Acpi
      '{331C3B3A-2005-44C2-AC5E-77220C37D6B4} 0xFFFFFFFFFFFFFFFF 4',  # Microsoft-Windows-Kernel-Power
      '{DAB01D4D-2D48-477D-B1C3-DAAD0CE6F06B} 0xFFFFFFFFFFFFFFFF 5'   # ACPI Driver Trace Provider
    )
    [System.IO.File]::WriteAllLines($prov, $lines, (New-Object System.Text.ASCIIEncoding))  # ASCII: no BOM

    & logman stop $session -ets *> $null
    & logman delete $session *> $null
    Get-ChildItem $Dir -Filter 'wakeacpi*.etl' -ErrorAction SilentlyContinue | Remove-Item -Force

    & logman create trace $session -pf $prov -o (Join-Path $Dir 'wakeacpi.etl') `
        -f bin -max 200 -bs 64 -ct perf | Out-Null
    & logman start $session | Out-Null
    Start-Sleep -Seconds 2

    $q = & logman query $session 2>&1 | Out-String
    if ($q -notmatch 'Status:\s+Running') { Log "FAILED TO START`n$q"; exit 1 }
    Log 'trace RUNNING — user sequence: panel dark -> click x2 -> keys -> touchpad -> power button'
    Log 'then run: -Action stop'
  }

  'stop' {
    $r = & logman stop $session -ets 2>&1 | Out-String
    Log "stop: $($r.Trim())"
    Start-Sleep -Seconds 2
    $etl = Get-ChildItem $Dir -Filter 'wakeacpi*.etl' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $etl) { Log 'no .etl produced — the trace never ran'; exit 1 }
    Log ("etl: {0}  {1:N0} bytes" -f $etl.Name, $etl.Length)
    $csv = Join-Path $Dir 'wake.csv'
    & tracerpt $etl.FullName -o $csv -of CSV -y | Out-Null
    Log ("csv: {0}  {1:N0} bytes  ->  -Action report" -f $csv, (Get-Item $csv).Length)
  }

  'report' {
    $csv = Join-Path $Dir 'wake.csv'
    if (-not (Test-Path $csv)) { Log "missing $csv — run -Action stop first"; exit 1 }

    $epoch = [datetime]::new(1601,1,1,0,0,0,[System.DateTimeKind]::Utc)
    $acpi = @(); $id2 = @(); $pw = @()

    $reader = [System.IO.StreamReader]::new($csv)
    [void]$reader.ReadLine()                        # header
    while ($null -ne ($line = $reader.ReadLine())) {
      $f = $line.Split(',')
      if ($f.Count -lt 18) { continue }
      $ft = $f[16].Trim()
      if ($ft -notmatch '^\d+$') { continue }
      $t = $epoch.AddTicks([int64]$ft * 10).ToLocalTime()   # FILETIME -> local
      if ('Acpi' -like $f[0]) { }                     # no-op, keep structure clear
      $rec = [pscustomobject]@{ Time = $t; Provider = $f[0].Trim(); Id = $f[2].Trim(); Data = ($f[19]).Trim() }
      if ($rec.Provider -match 'Kernel-Acpi') { $acpi += $rec; if ($rec.Id -eq '2') { $id2 += $rec } }
      elseif ($rec.Provider -match 'Kernel-Power') { $pw += $rec }
    }
    $reader.Close()

    if (-not $acpi.Count) { Log 'no Kernel-Acpi events in the CSV'; exit 1 }

    $from = ($acpi | Sort-Object Time | Select-Object -First 1).Time.AddMinutes(-1)
    $to   = ($acpi | Sort-Object Time | Select-Object -Last  1).Time.AddMinutes(1)

    Write-Host "`n=== Kernel-Acpi ID 2 (unexpected GPE on DISABLED bits) — the signal that matters ==="
    if (-not $id2.Count) {
      Write-Host "  none. No GPE fired on a masked bit in this capture."
      Write-Host "  (Also check for GPEs on *enabled* bits: look for button IRQs, ID 24/25.)"
    } else {
      foreach ($e in ($id2 | Sort-Object Time)) { Write-Host ("  {0}  data={1}" -f $e.Time.ToString('HH:mm:ss.fff'), $e.Data) }
      Write-Host "`n  Input reaching the platform but being dropped = ACPI wake GPE not declared/enabled."
      Write-Host "  No Windows setting can unmask it: firmware/DSDT defect -> vendor escalation."
    }

    Write-Host "`n=== per-second volume (acpi vs power) — power is noise, acpi is the signal ==="
    $acpi | Group-Object { $_.Time.ToString('HH:mm:ss') } | Sort-Object Name |
      ForEach-Object {
        $sec = $_.Name
        $pwc = ($pw | Where-Object { $_.Time.ToString('HH:mm:ss') -eq $sec }).Count
        "{0}  acpi={1,4}  power={2,6}" -f $sec, $_.Count, $pwc
      } | Select-Object -Last 90 | Write-Host

    Write-Host "`nReference: ID 2 = unexpected GPE on disabled bits | ID 7 = ACPI method eval"
    Write-Host "           ID 24/25 = button notification / IRP complete (power button) | ID 4 = thermal trip"
  }
}
