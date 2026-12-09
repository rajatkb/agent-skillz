# input_hook_logger.ps1 — per-device input attribution (keyboard vs mouse)
#
# Why: GetLastInputInfo only says "SOME input arrived". This logs WHICH device class
# delivered each event, with millisecond timestamps, so you can answer:
#   "during the dark window, did the keyboard deliver anything at all?"
#
# Usage (hidden, detached, no admin needed):
#   powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File input_hook_logger.ps1
#   powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File input_hook_logger.ps1 -Minutes 20 -OutPath C:\Users\me\AppData\Local\Temp\input.log
#
# Output lines:
#   HH:mm:ss.fff  KEYBOARD vk=0x41 msg=256     (256=WM_KEYDOWN, 257=WM_KEYUP)
#   HH:mm:ss.fff  MOUSE msg=512                (512=move, 513=LButtonDown, 514=LButtonUp)
#
# Sanity check the hooks actually installed — from another process:
#   powershell -NoProfile -c "Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.SendKeys]::SendWait('a')"
#   expect:  KEYBOARD vk=0x41 msg=256 / 257     (LL hooks see injected input too)
#
# IMPORTANT blind spot: low-level hooks are NOT called for input delivered to the
# secure desktop / lock screen, while GetLastInputInfo DOES update. If hooks are silent
# but the idle counter resets, sample (Get-Process LogonUI).Count to tell the two apart.

param(
  [string]$OutPath = "$env:TEMP\input.log",
  [int]$Minutes = 12
)

for ($i = 0; $i -lt 200; $i++) { if ($OutPath -like "*'*") { break }; break }

$cs = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public class InpLog {
  delegate IntPtr LLProc(int nCode, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll", SetLastError=true)]
  static extern IntPtr SetWindowsHookEx(int idHook, LLProc lpfn, IntPtr hMod, uint dwThreadId);
  [DllImport("user32.dll")]
  static extern IntPtr CallNextHookEx(IntPtr h, int nCode, IntPtr w, IntPtr l);

  static StreamWriter sw;
  static LLProc kp, mp;

  public static void Start(string path, int minutes) {
    sw = new StreamWriter(path, true);
    sw.AutoFlush = true;
    kp = new LLProc(KbHook);
    mp = new LLProc(MsHook);
    IntPtr h1 = SetWindowsHookEx(13, kp, IntPtr.Zero, 0);   // WH_KEYBOARD_LL
    IntPtr h2 = SetWindowsHookEx(14, mp, IntPtr.Zero, 0);   // WH_MOUSE_LL
    sw.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "  HOOKS kb=" + h1 + " mouse=" + h2
                 + (h1 == IntPtr.Zero || h2 == IntPtr.Zero ? "  << INSTALL FAILED" : ""));
    var t = new Timer();
    t.Interval = Math.Max(1, minutes) * 60000;
    t.Tick += (s, e) => { sw.WriteLine("=== timeout ==="); Environment.Exit(0); };
    t.Start();
    Application.Run();
  }

  static IntPtr KbHook(int nCode, IntPtr w, IntPtr l) {
    if (nCode >= 0) {
      int vk = Marshal.ReadInt32(l);
      sw.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "  KEYBOARD vk=0x"
                   + vk.ToString("X2") + " msg=" + w);
    }
    return CallNextHookEx(IntPtr.Zero, nCode, w, l);
  }

  static IntPtr MsHook(int nCode, IntPtr w, IntPtr l) {
    if (nCode >= 0 && (w == (IntPtr)0x200 || w == (IntPtr)0x201 || w == (IntPtr)0x202)) {
      sw.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "  MOUSE msg=" + w);
    }
    return CallNextHookEx(IntPtr.Zero, nCode, w, l);
  }
}
'@

"=== input logger start $(Get-Date -Format HH:mm:ss) ===" | Out-File -Encoding utf8 $OutPath
try {
  Add-Type -TypeDefinition $cs -ReferencedAssemblies System.Windows.Forms, System.Drawing -ErrorAction Stop
} catch {
  ("ADD-TYPE FAILED: " + $_.Exception.Message) | Out-File -Append -Encoding utf8 $OutPath
  exit 1
}
[InpLog]::Start($OutPath, $Minutes)
