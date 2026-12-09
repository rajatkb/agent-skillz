// display-state-probe.cs — non-blocking console-display-state probe for Windows.
//
// WHY: measuring "did the panel come back?" from inference is how you burn a session.
// This registers for GUID_CONSOLE_DISPLAY_STATE power notifications, logs every
// OFF / ON / DIM transition with a timestamp, and (optionally) issues an explicit
// SetThreadExecutionState(ES_DISPLAY_REQUIRED) request a few seconds after each OFF
// so you can see whether an explicit display-on request is honoured.
//
// SAFE: it never turns anything off and never blocks. Deliberately does NOT use
// SendMessageTimeout(SC_MONITORPOWER) — that call blocks ~60 s on a locked/blanked
// session and returns err=5, which looks like the machine misbehaving.
//
// BUILD (Windows, no SDK needed):
//   C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /target:exe ^
//       /out:%TEMP%\DispWatch.exe %TEMP%\DispWatch.cs
// RUN:
//   %TEMP%\DispWatch.exe %TEMP%\dispw.log 20      (log path, minutes)
// Then let the display blank on its own and read the log:
//   DISPLAY STATE -> OFF       panel blanked (align with Kernel-Power 506)
//   [#1] requested ES_DISPLAY_REQUIRED   explicit display-on request issued
//   DISPLAY STATE -> ON        restore confirmed (if this never appears, the
//                              display-on path ignored the request)
//
// Cross-check while the request is held: powercfg /requests should show
//   DISPLAY: [PROCESS] ...\DispWatch.exe
// which proves the request reached the power manager, not just the API.

using System;
using System.IO;
using System.Threading;
using System.Runtime.InteropServices;

class DispWatch
{
    delegate IntPtr WndProcDelegate(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    struct WNDCLASSEX
    {
        public uint cbSize; public uint style; public IntPtr lpfnWndProc;
        public int cbClsExtra; public int cbWndExtra; public IntPtr hInstance;
        public IntPtr hIcon; public IntPtr hCursor; public IntPtr hbrBackground;
        public string lpszMenuName; public string lpszClassName; public IntPtr hIconSm;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct POWERBROADCAST_SETTING { public Guid PowerSetting; public uint DataLength; public byte Data; }

    [StructLayout(LayoutKind.Sequential)]
    struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int x; public int y; }

    [DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    static extern ushort RegisterClassEx(ref WNDCLASSEX lpwcx);
    [DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    static extern IntPtr CreateWindowEx(uint exStyle, string cls, string name, uint style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll")] static extern IntPtr DefWindowProc(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr RegisterPowerSettingNotification(IntPtr recipient, ref Guid guid, uint flags);
    [DllImport("user32.dll")] static extern int GetMessage(out MSG msg, IntPtr h, uint min, uint max);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessage(ref MSG msg);
    [DllImport("kernel32.dll", CharSet = CharSet.Auto)] static extern IntPtr GetModuleHandle(string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint SetThreadExecutionState(uint flags);

    static StreamWriter log;
    static WndProcDelegate proc;            // keep delegate alive or the WndProc gets collected
    static Guid CONSOLE_DISPLAY_STATE = new Guid("6fe69556-704a-47a0-8f24-c28d936fda47");
    const uint WM_POWERBROADCAST = 0x0218;
    const int PBT_POWERSETTINGCHANGE = 0x8013;
    const uint ES_CONTINUOUS = 0x80000000u;
    const uint ES_DISPLAY_REQUIRED = 0x00000002u;
    static int offCount = 0;

    static void L(string s) { log.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "  " + s); log.Flush(); }

    static void Main(string[] args)
    {
        string path = args.Length > 0 ? args[0] : Path.Combine(Path.GetTempPath(), "dispw.log");
        int minutes = args.Length > 1 ? int.Parse(args[1]) : 15;
        log = new StreamWriter(path, true); log.AutoFlush = true;
        L("=== display-state probe start (pid " + System.Diagnostics.Process.GetCurrentProcess().Id + ") minutes=" + minutes + " ===");

        proc = new WndProcDelegate(Wnd);
        WNDCLASSEX wc = new WNDCLASSEX();
        wc.cbSize = (uint)Marshal.SizeOf(typeof(WNDCLASSEX));
        wc.lpfnWndProc = Marshal.GetFunctionPointerForDelegate(proc);
        wc.hInstance = GetModuleHandle(null);
        wc.lpszClassName = "DispWatchCls";
        RegisterClassEx(ref wc);

        // Hidden top-level window (NOT HWND_MESSAGE) so power broadcasts are delivered.
        IntPtr hwnd = CreateWindowEx(0, "DispWatchCls", "DispWatch", 0, 0, 0, 0, 0,
                                     IntPtr.Zero, IntPtr.Zero, wc.hInstance, IntPtr.Zero);
        L("hidden window=0x" + hwnd.ToInt64().ToString("X"));
        RegisterPowerSettingNotification(hwnd, ref CONSOLE_DISPLAY_STATE, 0);
        L("registered CONSOLE_DISPLAY_STATE err=" + Marshal.GetLastWin32Error());

        Thread t = new Thread(delegate() { Thread.Sleep(minutes * 60 * 1000); L("=== timeout, exiting ==="); Environment.Exit(0); });
        t.IsBackground = true; t.Start();

        MSG msg;
        while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) { DispatchMessage(ref msg); }
    }

    static IntPtr Wnd(IntPtr h, uint m, IntPtr w, IntPtr l)
    {
        if (m == WM_POWERBROADCAST && w.ToInt32() == PBT_POWERSETTINGCHANGE)
        {
            POWERBROADCAST_SETTING pbs = (POWERBROADCAST_SETTING)Marshal.PtrToStructure(l, typeof(POWERBROADCAST_SETTING));
            if (pbs.PowerSetting == CONSOLE_DISPLAY_STATE)
            {
                int state = pbs.Data;                       // 0 = off, 1 = on, 2 = dimmed
                L("DISPLAY STATE -> " + (state == 0 ? "OFF" : (state == 1 ? "ON" : "DIM(" + state + ")")));
                if (state == 0)
                {
                    offCount++;
                    int n = offCount;
                    ThreadPool.QueueUserWorkItem(delegate(object o)
                    {
                        Thread.Sleep(3000);                  // let the blank settle
                        uint prev = SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED);
                        L("  [#" + n + "] requested ES_DISPLAY_REQUIRED prev=0x" + prev.ToString("X"));
                        Thread.Sleep(25000);
                        SetThreadExecutionState(ES_CONTINUOUS);
                        L("  [#" + n + "] released");
                    });
                }
            }
        }
        return DefWindowProc(h, m, w, l);
    }
}
