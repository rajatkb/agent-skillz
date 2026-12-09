<#
  Run elevated work without repeated UAC prompts.
  Create the task ONCE (one consent prompt), then trigger it as often as needed from a normal
  shell: `schtasks /run` on your own task does not require elevation.

  Usage:
    powershell -NoProfile -File run-elevated-via-task.ps1 -Action create -TaskName kd-capture -Script C:\Tools\kd\capture.ps1
    powershell -NoProfile -File run-elevated-via-task.ps1 -Action run    -TaskName kd-capture -WaitSec 90
    powershell -NoProfile -File run-elevated-via-task.ps1 -Action query  -TaskName kd-capture
    powershell -NoProfile -File run-elevated-via-task.ps1 -Action delete -TaskName kd-capture

  Design notes:
   * Parameterise the WRAPPED SCRIPT via files (label.txt, command.txt), not via the task's
     command line - otherwise every different capture means re-creating the task (another UAC).
   * `schtasks /run` prints SUCCESS even when the task body fails. Always verify the artifact
     (output file exists and is non-zero) after running; never trust the exit code alone.
#>
param(
    [ValidateSet('create','run','query','delete')][string]$Action = 'run',
    [string]$TaskName = 'kd-capture',
    [string]$Script,
    [int]$WaitSec = 60
)

switch ($Action) {

    'create' {
        if (-not $Script) { throw '-Script is required for -Action create' }
        if (-not (Test-Path $Script)) { throw "script not found: $Script" }
        $tr = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $Script + '"'
        schtasks /create /tn $TaskName /tr $tr /sc once /st 23:59 /ru $env:USERNAME /rl HIGHEST /f
        schtasks /query /tn $TaskName /fo LIST
    }

    'run' {
        schtasks /run /tn $TaskName
        if ($WaitSec -gt 0) {
            Write-Output "waiting ${WaitSec}s for the task body to finish..."
            Start-Sleep -Seconds $WaitSec
        }
        Write-Output 'NEXT: verify the artifact (dump/txt size), not the schtasks exit code.'
    }

    'query' { schtasks /query /tn $TaskName /fo LIST /v }

    'delete' { schtasks /delete /tn $TaskName /f }
}
