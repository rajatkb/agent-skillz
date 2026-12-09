<#
  Headless minidump triage with cdb.
  Copy step needs admin (C:\Windows\Minidump is ACL'd to Administrators); analysis does not.
  Usage: powershell -NoProfile -File triage-minidumps.ps1 [-Src C:\Windows\Minidump] [-Work C:\Temp\kd]
  Prints one block per dump: BUGCHECK_CODE / FAILURE_BUCKET_ID / IMAGE_NAME / PROCESS_NAME / SYMBOL_NAME.
#>
param(
    [string]$Src  = 'C:\Windows\Minidump',
    [string]$Work = 'C:\Temp\kd'
)

New-Item -ItemType Directory -Force -Path $Work | Out-Null

Get-ChildItem $Src -Filter *.dmp -ErrorAction SilentlyContinue | ForEach-Object {
    $dest = Join-Path $Work $_.Name
    if (-not (Test-Path $dest)) { Copy-Item $_.FullName $dest -Force -ErrorAction SilentlyContinue }
}

# Locate cdb: Store WinDbg package, else the copied-out debugger folder.
$cdb = $null
$pkg = Get-ChildItem 'C:\Program Files\WindowsApps' -Directory -Filter 'Microsoft.WinDbg*' -ErrorAction SilentlyContinue |
       Select-Object -First 1
if ($pkg) { $c = Join-Path $pkg.FullName 'amd64\cdb.exe'; if (Test-Path $c) { $cdb = $c } }
if (-not $cdb) { $c = 'C:\Tools\Dbg\amd64\cdb.exe'; if (Test-Path $c) { $cdb = $c } }
if (-not $cdb) { throw "cdb.exe not found. Install: winget install --id Microsoft.WinDbg --accept-source-agreements --accept-package-agreements" }

# Symbols go through -y. NEVER put .sympath/.reload in -c: the semicolons get parsed into the
# symbol path and the debugger waits forever.
$sym = 'srv*C:\Symbols*https://msdl.microsoft.com/download/symbols'
$pattern = '^\s*(BUGCHECK_CODE|FAILURE_BUCKET_ID|IMAGE_NAME|MODULE_NAME|PROCESS_NAME|SYMBOL_NAME|Probably caused by)\s*:'

foreach ($f in Get-ChildItem $Work -Filter *.dmp) {
    $out = Join-Path $Work ($f.BaseName + '.analysis.txt')
    & $cdb -y $sym -z $f.FullName -c '!analyze -v;q' 2>&1 | Out-File -Encoding utf8 $out
    Write-Output "=== $($f.Name) ==="
    $hits = Select-String -Path $out -Pattern $pattern
    if ($hits) { $hits | ForEach-Object { '  ' + $_.Line.Trim() } }
    else { '  (no !analyze output - check symbol path / dump integrity: ' + $out + ')' }
}
