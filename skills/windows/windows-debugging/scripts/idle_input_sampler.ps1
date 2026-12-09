# idle_input_sampler.ps1 — does input reach Windows while the panel is dark?
#
# Answers the decisive fork in Modern Standby / "screen won't wake on input" cases:
#   idle counter resets to 0 during the dark window  -> input ARRIVES, display path is at fault
#   idle counter keeps climbing through clicks       -> input never reaches the OS (HID/firmware)
#
# Usage (elevated, hidden — the detail of `powercfg /requests` needs admin):
#   powershell -NoProfile -ExecutionPolicy Bypass -File idle_input_sampler.ps1 -Seconds 600
# From WSL, prefer -EncodedCommand so quoting survives; see the skill's §9.
#
# Output: $Minutes long log at %TEMP%\idle.log, one line per tick (~1 s):
#   18:18:35 idle=186s | DISPLAY: None. SYSTEM: None. AWAYMODE: None. ...
#
# Protocol to give the user:
#   1) hands completely off until the panel times out (~3 min)
#   2) 10 s after it goes dark: click twice (5 s apart), press a key 3x, tap touchpad 3x
#   3) press the power button to recover
#   4) then interleave this log with Kernel-Power 506/507 timestamps
# If idle never exceeds ~10 s, the screen never went dark and the test did NOT run.

param(
    [int]$Seconds = 600,
    [string]$LogPath = "$env:TEMP\idle.log"
)

$ErrorActionPreference = 'Continue'

# C# helper: return idle seconds directly. Avoids PowerShell nested-struct
# marshalling (New-Object Foo+LI) which fails silently in some hosts.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class IdleProbe {
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO p);
  [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
  public static int Seconds() {
    LASTINPUTINFO li = new LASTINPUTINFO();
    li.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
    if (!GetLastInputInfo(ref li)) return -1;
    // [Environment]::TickCount equivalent; GetTickCount is NOT a PowerShell builtin
    return (int)(((uint)Environment.TickCount - li.dwTime) / 1000u);
  }
}
'@ -ErrorAction Stop

"=== idle sampler start $(Get-Date -Format HH:mm:ss) seconds=$Seconds ===" |
    Out-File -Encoding utf8 $LogPath

$ticks = [int]([math]::Ceiling($Seconds / 0.95))
for ($i = 0; $i -lt $ticks; $i++) {
    $t = (Get-Date).ToString('HH:mm:ss')
    $idle = [IdleProbe]::Seconds()
    # keep only the header lines of powercfg /requests so each line stays short
    $req = ((powercfg /requests) 2>&1 | Where-Object { $_ -match '^\S' } |
            ForEach-Object { $_.Trim() }) -join ' '
    "$t idle=${idle}s | $req" | Out-File -Append -Encoding utf8 $LogPath
    Start-Sleep -Milliseconds 950
}

"=== end $(Get-Date -Format HH:mm:ss) ===" | Out-File -Append -Encoding utf8 $LogPath
