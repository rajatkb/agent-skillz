// display-state-watch.cs — log console display-state transitions (ON / DIM / OFF) and,
// optionally, ask Windows to turn the display back on when it goes off.
//
// Compile:
//   csc /nologo /target:exe /out:C:\path\DispWatch.exe C:\path\DispWatch.cs
//   (from PowerShell: & $csc /nologo /target:exe "/out:$exe" "$src"  — /out:(Join-Path …) fails)
// Run (same interactive session, hidden):
//   Start-Process DispWatch.exe -ArgumentList '"C:\path\dispw.log"','20' -WindowStyle Hidden
//   (arg1 = log path, arg2 = minutes to run)
//
// WHY: SetThreadExecutionState + powercfg /requests alone do not tell you whether the
// PANEL actually came back. Registering for GUID_CONSOLE_DISPLAY_STATE gives an
// authoritative, timestamped record of the OS's display state, independent of what the
// user happens to be looking at — so the verdict survives even if nobody is watching.
//
// SAFETY: this probe never turns anything off. On receiving state=OFF it waits 3 s, then
// requests ES_DISPLAY_REQUIRED for 25 s. Compare the resulting state transitions against
// Kernel-Power 507 (a following "Power Button" exit means the user pressed it, not us).
//
// Interpretation (GA403WR, Oct 2026): request registered in powercfg /requests, held 25 s,
// display state stayed OFF, then ON only after the button ⇒ display power-on does not
// execute even for an explicit request. Caveat: while the session is LOCKED the secure
// desktop owns display power, so a background request may legitimately be ignored —
// repeat with the session unlocked before concluding the panel path is at fault.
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
    static WndProcDelegate proc;
    static Guid CONSOLE_DISPLAY_STATE = new Guid("6fe69556-704a-47a0-8f24-c28d936fda47");
    const uint WM_POWERBROADCAST = 0x0218;
    const int PBT_POWERSETTINGCHANGE = 0x8013;
    static int offCount = 0;

    static void L(string s) { log.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "  " + s); log.Flush(); }

    static void Main(string[] args)
    {
        string path = args.Length > 0 ? args[0] : Path.Combine(Path.GetTempPath(), "dispw.log");
        int minutes = args.Length > 1 ? int.Parse(args[1]) : 15;
        log = new StreamWriter(path, true); log.AutoFlush = true;
        L("=== dispwatch start (pid " + System.Diagnostics.Process.GetCurrentProcess().Id + ") minutes=" + minutes + " ===");

        proc = new WndProcDelegate(Wnd);
        WNDCLASSEX wc = new WNDCLASSEX();
        wc.cbSize = (uint)Marshal.SizeOf(typeof(WNDCLASSEX));
        wc.lpfnWndProc = Marshal.GetFunctionPointerForDelegate(proc);
        wc.hInstance = GetModuleHandle(null);
        wc.lpszClassName = "DispWatchCls";
        RegisterClassEx(ref wc);
        // a hidden TOP-LEVEL window; message-only (HWND_MESSAGE -3) may not receive power broadcasts
        IntPtr hwnd = CreateWindowEx(0, "DispWatchCls", "DispWatch", 0, 0, 0, 0, 0, IntPtr.Zero, IntPtr.Zero, wc.hInstance, IntPtr.Zero);
        L("hidden window=0x" + hwnd.ToInt64().ToString("X"));
        IntPtr hreg = RegisterPowerSettingNotification(hwnd, ref CONSOLE_DISPLAY_STATE, 0);
        L("registered CONSOLE_DISPLAY_STATE: 0x" + hreg.ToInt64().ToString("X") + " err=" + Marshal.GetLastWin32Error());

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
                int state = pbs.Data;   // 0 = OFF, 1 = ON, 2 = DIM
                L("DISPLAY STATE -> " + (state == 0 ? "OFF" : (state == 1 ? "ON" : "DIM(" + state + ")")));
                if (state == 0)
                {
                    offCount++;
                    int n = offCount;
                    ThreadPool.QueueUserWorkItem(delegate(object o)
                    {
                        Thread.Sleep(3000);
                        uint prev = SetThreadExecutionState(0x80000000u | 0x00000002u); // ES_CONTINUOUS | ES_DISPLAY_REQUIRED
                        L("  [#" + n + "] requested ES_DISPLAY_REQUIRED prev=0x" + prev.ToString("X"));
                        Thread.Sleep(25000);
                        SetThreadExecutionState(0x80000000u);
                        L("  [#" + n + "] released");
                    });
                }
            }
        }
        return DefWindowProc(h, m, w, l);
    }
}
