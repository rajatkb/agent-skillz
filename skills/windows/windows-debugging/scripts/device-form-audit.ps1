#requires -Version 5.1
<#
  device-form-audit.ps1 — first-pass gate for "only the power button wakes my laptop".

  Run this BEFORE any suppression/Modern Standby forensics. It answers, in one shot:
    1. Is the machine misclassified as a gaming handheld?  (DeviceForm = 46 / 0x2E)
    2. Which devices are actually armed to wake it?
    3. Are the handheld-specific wake-filter features present in this build's catalog?

  Read-only. No elevation needed except where noted. No registry writes.
  Exit code: 0 = clean, 1 = misclassification found, 2 = no device armed.
#>

$ErrorActionPreference = 'SilentlyContinue'

$class = @{
    1  = 'Unknown'
    2  = 'Tablet'
    3  = 'Desktop'
    4  = 'Notebook'
    5  = 'Convertible'
    6  = 'Detachable'
    7  = 'All-in-One'
    8  = 'Stick PC'
    9  = 'Puck'
    10 = 'Surface Hub'
    11 = 'Head-mounted display'
    12 = 'Industry handheld'
    13 = 'Industry tablet'
    17 = 'Gaming'
    46 = 'Gaming handheld  <-- a laptop must NOT be this'
}

$oem = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM'
$df  = (Get-ItemProperty $oem -Name DeviceForm).DeviceForm

Write-Host "=== DeviceForm ===" -ForegroundColor Cyan
if ($null -eq $df) {
    Write-Host "  DeviceForm = (not set)  -> defaults to the chassis/BIOS form factor"
} else {
    $label = $class[[int]$df]
    if (-not $label) { $label = '(unmapped value)' }
    $colour = if ([int]$df -eq 46) { 'Red' } elseif ([int]$df -eq 4) { 'Green' } else { 'Yellow' }
    Write-Host ("  DeviceForm = 0x{0:X} ({0})  {1}" -f [int]$df, $label) -ForegroundColor $colour
}

Write-Host "`n=== Xbox-FSE tweak artefacts (who set DeviceForm, and to what) ===" -ForegroundColor Cyan
$fseDir = 'C:\Program Files\8bit2qubit\Xbox Full Screen Experience Tool'
if (Test-Path $fseDir) {
    Write-Host "  8bit2qubit tool installed"
    $bak = Join-Path $fseDir 'DeviceForm.bak'
    if (Test-Path $bak) {
        Write-Host ("    DeviceForm.bak = " + (Get-Content $bak -Raw).Trim() + "   <- ORIGINAL value before the tweak")
    }
    $log = Join-Path $fseDir 'XboxFullScreenExperienceTool.log'
    if (Test-Path $log) {
        Write-Host "    last log lines (records the value, the feature IDs it enabled, the tasks it made):"
        Get-Content $log -Tail 4 | ForEach-Object { Write-Host ("      " + $_) }
    }
}
else { Write-Host "  8bit2qubit tool not installed at the default path" }

$vinBak = 'C:\ProgramData\DeviceForm_backup.txt'
if (Test-Path $vinBak) {
    Write-Host ("  vinytek script backup = " + (Get-Content $vinBak -Raw).Trim())
}

$fseTasks = Get-ScheduledTask | Where-Object { $_.TaskName -match 'XFSE' }
if ($fseTasks) {
    $fseTasks | ForEach-Object { Write-Host ("  task: " + $_.TaskName + "  [" + $_.State + "]  -- may re-apply the value") }
}
else { Write-Host "  no XFSE tasks (orphaned tweak: the value stays, nothing re-applies it)" }

Write-Host "`n=== Devices armed to wake this PC ===" -ForegroundColor Cyan
$armed = & powercfg /devicequery wake_armed
if ($armed) { $armed | ForEach-Object { Write-Host "  $_" } }
else        { Write-Host "  (none)" -ForegroundColor Red }

Write-Host "`n=== Handheld wake-filter features in this build's catalog ===" -ForegroundColor Cyan
# Names live in the feature-staging catalogs; IDs are what the store keys on.
$catalogHits = Select-String -Path "$env:SystemRoot\System32\featurestaging-ext-*.dll" `
                             -Pattern 'GamingHandheldPowBtnFilter|DisableAutoRotationOnGameHandheld|PreferSecondScreenOnlyOnGameHandheld' `
                             -AllMatches -Encoding Byte -ErrorAction SilentlyContinue
if ($catalogHits) { Write-Host "  present: GamingHandheldPowBtnFilter (61200493) and relatives" }
else              { Write-Host "  not found in catalog (pre-24H2 build?)" }

Write-Host "`n=== Verdict ===" -ForegroundColor Cyan
if ([int]$df -eq 46) {
    Write-Host "  MISCLASSIFIED as gaming handheld." -ForegroundColor Red
    Write-Host "  Fix (ask the user first, back up, then reboot):"
    Write-Host '    reg export "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM" "$env:USERPROFILE\Desktop\OEM-Backup.reg" /y'
    Write-Host '    reg add    "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\OEM" /v DeviceForm /t REG_DWORD /d 4 /f'
    exit 1
}
if (-not $armed) {
    Write-Host "  No device is armed to wake this machine; suppression forensics are premature." -ForegroundColor Yellow
    exit 2
}
Write-Host "  Classification looks sane; continue with the wake ladder." -ForegroundColor Green
exit 0
