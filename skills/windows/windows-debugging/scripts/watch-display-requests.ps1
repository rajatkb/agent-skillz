<#
watch-display-requests.ps1 — prove whether anything requests the display during a dark window.

Answers: "is the OS (or any process) asking for the panel to come back?"
Sample rate 250 ms; writes  HH:mm:ss.fff|D=<display>|S=<system>  per line.

Usage (elevated powershell, run detached so it outlives the launching shell):
  Start-Process powershell -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass',
      '-File','C:\path\watch-display-requests.ps1','-Seconds','420',
      '-Log','C:\Users\<u>\AppData\Local\Temp\disp_req.log' -WindowStyle Hidden

Then have the user let the panel blank, press keys / click, and read the log.

Interpretation
  all samples D=None.                     -> nothing requests the panel (OS-level defect in the
                                             display-on path). Pair with an input-arrival probe
                                             before claiming input was dropped.
  D=[PROCESS] \Device\...\X.exe at press  -> a request WAS issued and was ignored -> defect below
                                             win32k / power manager.
  D=[SYSTEM] ...                          -> a kernel component holds the request.

Notes
  - Each sample spawns powercfg (~80-120 ms). 250 ms interval is the practical floor.
  - Run it BEFORE the panel blanks; if you start it late you only capture the wake.
  - Do not combine with an SC_MONITORPOWER broadcast on a locked desktop (that call blocks ~58 s).
#>
param(
    [int]$Seconds = 420,
    [string]$Log = "$env:TEMP\disp_req.log",
    [int]$IntervalMs = 250
)

if (Test-Path $Log) { Remove-Item $Log -Force -ErrorAction SilentlyContinue }
$end = (Get-Date).AddSeconds($Seconds)
$n = 0

while ((Get-Date) -lt $end) {
    $o = (powercfg /requests 2>&1) -join "`n"
    $disp = 'unknown'; $sys = 'unknown'
    if ($o -match '(?s)DISPLAY:\s*(.*?)SYSTEM:')      { $disp = ($matches[1] -replace '\s+', ' ').Trim() }
    if ($o -match '(?s)SYSTEM:\s*(.*?)AWAYMODE:')     { $sys  = ($matches[1] -replace '\s+', ' ').Trim() }

    Add-Content -Path $Log -Encoding utf8 -Value (
        (Get-Date).ToString('HH:mm:ss.fff') + '|D=' + $disp + '|S=' + $sys)
    $n++
    Start-Sleep -Milliseconds $IntervalMs
}

Write-Output ("samples=" + $n + " log=" + $Log)
