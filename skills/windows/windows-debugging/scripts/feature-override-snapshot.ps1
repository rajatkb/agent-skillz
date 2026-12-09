# Feature-override snapshot / bulk-disable / restore
#
# Supports the "is it a feature at all?" experiment in
# references/pep-platform-state-attribution.md (needs one reboot between steps).
#
#   .\feature-override-snapshot.ps1 -Action snapshot      # writes priority\id + state
#   .\feature-override-snapshot.ps1 -Action disable-all   # sets every override to 1
#   .\feature-override-snapshot.ps1 -Action restore       # restores from the snapshot
#
# Requires an elevated prompt (writes under HKLM). Reboot after disable-all and after restore.
# WARNING: with thousands of features off, UI/apps look like an older Windows build for one boot.

param(
    [ValidateSet('snapshot','disable-all','restore')]
    [string]$Action = 'snapshot',
    [string]$Path = 'C:\Temp\kd\feature-overrides.txt'
)

$Root = 'HKLM:\SYSTEM\CurrentControlSet\Control\FeatureManagement\Overrides'

function Get-Overrides {
    # MUST recurse: the tree is Overrides\<priority>\<FeatureID>. A non-recursive listing
    # returns only the empty priority keys and falsely looks like "no overrides exist".
    Get-ChildItem $Root -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -match '^\d{6,}$' }
}

switch ($Action) {

    'snapshot' {
        New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
        $rows = foreach ($k in Get-Overrides) {
            $rel = $k.PSPath -replace '^.*\\Overrides\\', ''
            $st  = (Get-ItemProperty $k.PSPath -Name EnabledState -ErrorAction SilentlyContinue).EnabledState
            if ($null -eq $st) { $st = 'absent' }
            "$rel $st"
        }
        $rows | Out-File -Encoding utf8 $Path
        "snapshot: {0} overrides -> {1}" -f @($rows).Count, $Path
    }

    'disable-all' {
        if (-not (Test-Path $Path)) {
            throw "No snapshot at $Path - run -Action snapshot first (it is the backup)."
        }
        $n = 0
        foreach ($k in Get-Overrides) {
            New-ItemProperty $k.PSPath -Name EnabledState -Value 1 -PropertyType DWord -Force | Out-Null
            $n++
        }
        "disabled {0} overrides. Reboot, run the WNF probe, reproduce, then -Action restore + reboot." -f $n
    }

    'restore' {
        if (-not (Test-Path $Path)) { throw "No snapshot at $Path to restore from." }
        $n = 0
        foreach ($line in Get-Content $Path) {
            if ($line -notmatch '^\s*(\S+)\s+(\S+)\s*$') { continue }
            $rel = $Matches[1]; $st = $Matches[2]
            $key = Join-Path $Root $rel
            if (-not (Test-Path $key)) { continue }
            if ($st -eq 'absent') {
                Remove-ItemProperty $key -Name EnabledState -ErrorAction SilentlyContinue
            } else {
                New-ItemProperty $key -Name EnabledState -Value ([int]$st) -PropertyType DWord -Force | Out-Null
            }
            $n++
        }
        "restored {0} overrides from {1}. Reboot to apply." -f $n, $Path
    }
}
