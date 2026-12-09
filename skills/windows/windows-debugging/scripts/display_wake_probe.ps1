<#
display_wake_probe.ps1  —  unattended three-way display-wake discriminator

Use when: the screen is off, HID input demonstrably reaches the OS (a "ding", a
keystroke landing, a lock-screen reaction) and the panel STILL does not light —
so the remaining question is *which layer* is failing.

The script waits until the machine has been idle long enough that the panel must
be dark, then fires three independent wake attempts 8 s apart and logs which one
(if any) ended the Modern Standby session:

  A  SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED) held 6 s
     -> lights the panel?  power manager's display-on path works
  B  SendMessage(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, -1)
     -> lights the panel?  display/GPU path works
  C  mouse_event(MOUSEEVENTF_MOVE) x2  (synthetic input)
     -> lights the panel?  OS input->display path works, so REAL devices aren't
        reaching it (device / EC / firmware class)

Everything is non-destructive and reversible: a power request that is released,
a monitor-on broadcast, and two 3-pixel cursor moves.

Run elevated (RunAs keeps the interactive session, so the desktop is the target):

  powershell -NoProfile -ExecutionPolicy Bypass -File display_wake_probe.ps1

From WSL, avoid quoting entirely with an encoded command:

  python3 -c "import base64,sys;print(base64.b64encode(open(sys.argv[1]).read().encode('utf-16-le')).decode())" \
      ~/.hermes/skills/windows/windows-debugging/scripts/display_wake_probe.ps1 > /tmp/enc.txt
  powershell.exe -NoProfile -Command "Start-Process powershell -Verb RunAs -Wait -ArgumentList '-NoProfile','-EncodedCommand','$(cat /tmp/enc.txt)'"

Then read %TEMP%\display_wake_probe.log and correlate with
powercfg /sleepstudy (elevated) exit reasons.

Do NOT substitute a full WPR capture for this: `wpr -start Power -start
DesktopComposition -start GPU -filemode` produced a 4 GB ETL in ~4 minutes on a
G14 GA403, and tracerpt->EVTX took >20 min and >3.7 GB. Two-provider logman at
most, or nothing.
#>
param(
  [int]    $IdleSeconds    = 185,          # panel is off by now (VIDEOIDLE is typically 180 s)
  [int]    $MaxWaitSeconds = 900,          # give up waiting for idle after this
  [string] $LogPath        = (Join-Path $env:TEMP 'display_wake_probe.log')
)

$ErrorActionPreference = 'Continue'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class DisplayProbe {
  [DllImport("user32.dll")] public static extern uint SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, UIntPtr dwExtraInfo);
  [DllImport("user32.dll")] public static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
  [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
  [StructLayout(LayoutKind.Sequential)] public struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
}
'@

function Write-Probe([string]$m) {
  ((Get-Date).ToString('HH:mm:ss.fff') + '  ' + $m) | Out-File -Append -Encoding utf8 $LogPath
}

# Fail loudly if the C# helper did not compile — otherwise every later call throws and, with no
# console attached (elevated -EncodedCommand), the script dies leaving a one-line log.
if (-not ('DisplayProbe' -as [type])) {
  Write-Probe 'FATAL: Add-Type did not produce DisplayProbe — C# helper missing, aborting'
  exit 1
}
Write-Probe 'csharp helper loaded ok'

function Get-IdleSeconds {
  # GetTickCount() is NOT a PowerShell builtin — it resolves to nothing, throws, and (inside an
  # -EncodedCommand run with no console) kills the probe SILENTLY right after its first log line.
  # [Environment]::TickCount is the correct source. This exact bug cost two failed probe runs.
  try {
    $li = New-Object DisplayProbe+LASTINPUTINFO
    $li.cbSize = 8
    if (-not [DisplayProbe]::GetLastInputInfo([ref]$li)) { return -1 }
    return [math]::Round(((([double][Environment]::TickCount) - [double]$li.dwTime) / 1000), 1)
  } catch {
    Write-Probe ('Get-IdleSeconds failed: ' + $_.Exception.Message)
    return -1
  }
}

function Get-LastExit {
  $e = Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=507} -MaxEvents 1 -ErrorAction SilentlyContinue
  if ($e) { return ($e.TimeCreated.ToString('HH:mm:ss') + ' ' + (($e.Message -replace '\s+',' '))) } else { return 'none' }
}

'=== display_wake_probe start ===' | Out-File -Encoding utf8 $LogPath
Write-Probe ("host=" + $env:COMPUTERNAME + "  idleTarget=" + $IdleSeconds + "s  log=" + $LogPath)
Write-Probe ("baseline last507: " + (Get-LastExit))

# ---- wait for the panel to be dark -----------------------------------------
$waited = 0
while ($waited -lt $MaxWaitSeconds) {
  $idle = Get-IdleSeconds
  if ($idle -ge $IdleSeconds) { break }
  Start-Sleep -Seconds 10
  $waited += 10
}
Write-Probe ("idle=" + (Get-IdleSeconds) + "s after waiting " + $waited + "s -> assuming panel is OFF")

$before = Get-LastExit

# ---- A: power-request path --------------------------------------------------
[void][DisplayProbe]::SetThreadExecutionState(0x80000001)   # ES_CONTINUOUS | ES_DISPLAY_REQUIRED
Write-Probe 'TEST A: SetThreadExecutionState(ES_CONTINUOUS|ES_DISPLAY_REQUIRED) held 6 s'
Start-Sleep -Seconds 6
[void][DisplayProbe]::SetThreadExecutionState(0x80000000)   # ES_CONTINUOUS (release)
Start-Sleep -Seconds 2
$afterA = Get-LastExit
Write-Probe ("after A: last507=" + $afterA + "  changed=" + ($afterA -ne $before) + "  idle=" + (Get-IdleSeconds) + "s")

Start-Sleep -Seconds 8

# ---- B: monitor-on broadcast ------------------------------------------------
$beforeB = Get-LastExit
[void][DisplayProbe]::SendMessage([IntPtr]0xffff, 0x0112, [IntPtr]0xF170, [IntPtr](-1))
Write-Probe 'TEST B: SendMessage(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, -1)'
Start-Sleep -Seconds 3
$afterB = Get-LastExit
Write-Probe ("after B: last507=" + $afterB + "  changed=" + ($afterB -ne $beforeB) + "  idle=" + (Get-IdleSeconds) + "s")

Start-Sleep -Seconds 8

# ---- C: synthetic input -----------------------------------------------------
$beforeC = Get-LastExit
[DisplayProbe]::mouse_event(0x0001, 3, 3, 0, [UIntPtr]::Zero)    # MOUSEEVENTF_MOVE
Start-Sleep -Milliseconds 120
[DisplayProbe]::mouse_event(0x0001, -3, -3, 0, [UIntPtr]::Zero)
Write-Probe 'TEST C: mouse_event(MOUSEEVENTF_MOVE) x2'
Start-Sleep -Seconds 3
$afterC = Get-LastExit
Write-Probe ("after C: last507=" + $afterC + "  changed=" + ($afterC -ne $beforeC) + "  idle=" + (Get-IdleSeconds) + "s")

Write-Probe '=== done — read this log top-to-bottom; a 507 timestamp that matches a step means that step ended standby ==='
