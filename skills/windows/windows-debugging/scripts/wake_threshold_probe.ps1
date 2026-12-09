<#
  wake_threshold_probe.ps1  —  find WHERE in the dark window input stops waking the display.

  Use when the user says: "it wakes if I click straight away, but not if I wait".
  That sentence means a transition happens seconds into the panel-off period; this
  probe measures the boundary instead of guessing at it.

  How it works, per episode:
    1. waits for a FRESH Kernel-Power 506 (Modern Standby entry) newer than the
       episode start — i.e. the panel has just gone dark;
    2. sleeps -Delays[n] seconds;
    3. injects one mouse nudge, waits 2 s, then checks whether a new 507 appeared
       (507 newer than 506 == the display came back);
    4. logs the result with elapsed time and GetLastInputInfo idle.

  IMPORTANT: a successful wake ends the dark period, so each episode yields ONE data
  point. Pass several delays and the user presses the power button after each failed
  attempt; the next panel-off starts the next episode. Do not read a single success
  as "the threshold" — the boundary is only defined once you have both a worked and a
  failed delay.

  No elevation needed (mouse_event + GetLastInputInfo are user-level), but run it
  hidden/detached so it survives the caller:
    powershell.exe -NoProfile -Command "Start-Process powershell -WindowStyle Hidden `
      -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','<this file>'"

  Log: %TEMP%\wake_threshold.log   (written line-by-line, so evidence survives a crash)
#>
param(
  [int[]]$Delays        = @(10, 30, 60, 120, 300),
  [int]$MaxWaitMinutes  = 12,
  [string]$Log          = "$env:TEMP\wake_threshold.log"
)

$cs = @'
using System;
using System.Runtime.InteropServices;
public class WakeProbe {
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, int dx, int dy, uint d, UIntPtr e);
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LI p);
  // NOTE: this struct MUST be public or Add-Type fails with
  // "Inconsistent accessibility: parameter type ... is less accessible than method ..."
  [StructLayout(LayoutKind.Sequential)] public struct LI { public uint cbSize; public uint dwTime; }
  public static void Nudge() { mouse_event(0x0001, 3, 3, 0, UIntPtr.Zero); mouse_event(0x0001, -3, -3, 0, UIntPtr.Zero); }
  public static int Idle() {
    LI li = new LI(); li.cbSize = (uint)Marshal.SizeOf(typeof(LI));
    if (!GetLastInputInfo(ref li)) return -1;
    return (int)(((uint)Environment.TickCount - li.dwTime) / 1000u);
  }
}
'@

function W($m) { (Get-Date).ToString('HH:mm:ss') + '  ' + $m | Out-File -Append -Encoding utf8 $Log }

"=== wake_threshold_probe start $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ===" | Out-File -Encoding utf8 $Log
try { Add-Type -TypeDefinition $cs -ErrorAction Stop; W 'csharp ok' }
catch { W ('ADD-TYPE FAILED: ' + $_.Exception.Message); exit 1 }

function LastEv([int]$id) {
  $e = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=$id} -MaxEvents 1 -ErrorAction SilentlyContinue
  if ($e) { return $e.TimeCreated } else { return [datetime]::MinValue }
}

foreach ($d in $Delays) {
  $armStart = Get-Date
  W ("episode: waiting for panel-off (delay test = ${d}s)")
  $panelOff = $false
  while (((Get-Date) - $armStart).TotalMinutes -lt $MaxWaitMinutes) {
    $e506 = LastEv 506
    if ($e506 -gt (LastEv 507) -and $e506 -gt $armStart) { $panelOff = $true; break }
    Start-Sleep -Seconds 2
  }
  if (-not $panelOff) { W "no panel-off detected in ${MaxWaitMinutes} min - stopping"; break }

  $base = LastEv 506
  W ("  panel off at " + $base.ToString('HH:mm:ss') + "  (waiting ${d}s)")
  Start-Sleep -Seconds $d

  [WakeProbe]::Nudge()
  Start-Sleep -Seconds 2
  $woke = ((LastEv 507) -gt $base)
  W ("  RESULT delay=${d}s  woke=$woke  idle=$([WakeProbe]::Idle())s  last507=$((LastEv 507).ToString('HH:mm:ss'))")
  if ($woke) {
    W "  -> input still wakes the display at ${d}s; threshold is ABOVE this"
  } else {
    W "  -> input no longer wakes at ${d}s; threshold is BELOW this. Press the power button to re-arm for the next episode."
  }
}
W '=== end ==='
