<#
  wake-hid-etw-trace.ps1 - narrow ETW trace for "does input reach the OS while the
  display is dark?" on Modern Standby machines.

  Why a provider FILE: `logman create trace ... -p A -p B` is rejected; -pf is the
  working syntax for multiple providers.

  Usage (elevated):
    .\wake-hid-etw-trace.ps1 -Start          # arm, then reproduce the dark window
    .\wake-hid-etw-trace.ps1 -Stop           # stop + convert to CSV + print paths
    .\wake-hid-etw-trace.ps1 -Stop -Acpi     # same, but with the ACPI power set

  Then read the CSV: field 16 (0-indexed) = Clock-Time FILETIME (100ns since 1601),
  field 19 = user data. Filter to the 506/507 window from
  Microsoft-Windows-Kernel-Power.

  Instrument caveat: Microsoft-Windows-Input-HIDCLASS does NOT log per-input-report
  events (only provider lifecycle 1/2/3), so its silence is not evidence of missing
  input. SPB-HIDI2C verbose is the useful bus-level signal; for true "did the report
  reach user mode?" open the HID collection handle (CreateFile+ReadFile) - reports are
  multiplexed to every open handle regardless of desktop/focus.
#>
[CmdletBinding()]
param(
  [switch]$Start,
  [switch]$Stop,
  [switch]$Acpi,
  [string]$Dir = "$env:TEMP\hidtrace",
  [int]$MaxMB = 60
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
$prov = Join-Path $Dir 'providers.txt'
$etl  = Join-Path $Dir 'hidtrace.etl'
$csv  = Join-Path $Dir 'hidtrace.csv'

$providers = @(
  '{6465DA78-E7A0-4F39-B084-8F53C7C30DC6} 0xFFFFFFFFFFFFFFFF 5',  # Input-HIDCLASS
  '{991F8FE6-249D-44D6-B93D-5A3060C1DEDB} 0xFFFFFFFFFFFFFFFF 5',  # SPB-HIDI2C
  '{7628E972-6D6F-4974-B58F-6428622EC09A} 0xFFFFFFFFFFFFFFFF 5'   # hidcfu
)
if ($Acpi) {
  $providers += '{C514638F-7723-485B-BCFC-96565D735D4A} 0xFFFFFFFFFFFFFFFF 5'  # Kernel-Acpi
  $providers += '{331C3B3A-2005-44C2-AC5E-77220C37D6B4} 0xFFFFFFFFFFFFFFFF 4'  # Kernel-Power
}

if ($Start) {
  [System.IO.File]::WriteAllLines($prov, $providers, (New-Object System.Text.ASCIIEncoding))
  & logman stop hidt -ets *> $null
  & logman delete hidt *> $null
  Remove-Item (Join-Path $Dir 'hidtrace*.etl') -Force -ErrorAction SilentlyContinue
  & logman create trace hidt -pf $prov -o $etl -f bin -max $MaxMB -bs 64 -ct perf | Out-Null
  & logman start hidt | Out-Null
  Start-Sleep -Seconds 2
  $q = & logman query hidt
  $q | Where-Object { $_ -match 'Status|Provider Guid|Level' }
  Write-Host "`nARMED. Now: let the panel go dark, interact, press the power button, then run -Stop." -ForegroundColor Green
}
elseif ($Stop) {
  & logman stop hidt -ets | Out-Null
  Start-Sleep -Seconds 2
  $files = Get-ChildItem $Dir -Filter 'hidtrace*.etl' -ErrorAction SilentlyContinue
  if (-not $files) { Write-Warning "no ETL found in $Dir"; return }
  $total = ($files | Measure-Object Length -Sum).Sum
  Write-Host ("ETL: {0} file(s), {1:N0} bytes" -f $files.Count, $total)
  & tracerpt $files[0].FullName -o $csv -of CSV -y | Out-Null
  Write-Host "CSV: $csv"
  # print the standby window + per-second event density
  $ev = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=506,507} -MaxEvents 4 -ErrorAction SilentlyContinue | Sort-Object TimeCreated
  foreach ($e in $ev) { Write-Host ("  {0:HH:mm:ss.fff}  Id={1}" -f $e.TimeCreated, $e.Id) }
}
else { Write-Host "Use -Start or -Stop (optionally -Acpi)." }
