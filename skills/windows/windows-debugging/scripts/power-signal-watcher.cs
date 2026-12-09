// power-signal-watcher.cs — logs live Windows power-setting notifications with ms timestamps.
// Use when you must prove what state Windows *believes* it is in (lid, display, AC/DC,
// console display) instead of inferring it from Kernel-Power payloads.
//
// Compile (x64 .NET Framework, no SDK needed):
//   C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /target:exe ^
//     "/out:C:\Users\<u>\AppData\Local\Temp\PowWatch.exe" "power-signal-watcher.cs"
//
// Run (start it from an elevated shell so it survives the parent exiting; it is user-session
// safe and needs no admin itself):
//   Start-Process ...\PowWatch.exe -ArgumentList '"...\powwatch.log"','20' -WindowStyle Hidden
//
// Args: <logPath> <minutes>
// Log lines: HH:mm:ss.fff  LID = 1 (OPEN) / DISPLAY = 0 (OFF) / ACDC = 0 (AC) / SESSIONSWITCH …
//
// Why it matters: if LID never emits a change across a display-off while Kernel-Power 506 says
// lid=true, the lid signal is healthy and any input-suppression action is a Win32k gate bug —
// do NOT go hunting EC/ACPI lid signalling (see references/modern-standby-known-regressions.md).
//
// csc gotchas: pass "/out:<path>" quoted; a PowerShell subexpression like /out:(Join-Path ...)
// fails with CS2005. A foreach loop variable cannot be passed by `ref` — copy it to a local first.

using System;
using System.IO;
using System.Threading;
using System.Runtime.InteropServices;

class PowWatch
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
    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr RegisterPowerSettingNotification(IntPtr r, ref Guid g, uint f);
    [DllImport("user32.dll")] static extern int GetMessage(out MSG msg, IntPtr h, uint min, uint max);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessage(ref MSG msg);
    [DllImport("kernel32.dll", CharSet = CharSet.Auto)] static extern IntPtr GetModuleHandle(string name);

    static StreamWriter log;
    static WndProcDelegate proc;
    static Guid LID     = new Guid("ba3e0f4d-b817-4094-a2d1-d56379e6a0f3");
    static Guid DISPLAY = new Guid("6fe69556-704a-47a0-8f24-c28d936fda47");
    static Guid ACDC    = new Guid("5d3e9a59-e9d5-4b00-a6bd-ff34ff516548");
    static Guid SESSION = new Guid("2b84c20e-ad23-4ddf-93db-05ffbd7efca5");

    static void L(string s) { log.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "  " + s); log.Flush(); }

    static void Main(string[] args)
    {
        string path = args.Length > 0 ? args[0] : Path.Combine(Path.GetTempPath(), "powwatch.log");
        int minutes = args.Length > 1 ? int.Parse(args[1]) : 20;
        log = new StreamWriter(path, true); log.AutoFlush = true;
        L("=== powwatch start (pid " + System.Diagnostics.Process.GetCurrentProcess().Id + ") ===");

        proc = new WndProcDelegate(Wnd);
        WNDCLASSEX wc = new WNDCLASSEX();
        wc.cbSize = (uint)Marshal.SizeOf(typeof(WNDCLASSEX));
        wc.lpfnWndProc = Marshal.GetFunctionPointerForDelegate(proc);
        wc.hInstance = GetModuleHandle(null);
        wc.lpszClassName = "PowWatchCls";
        RegisterClassEx(ref wc);
        IntPtr hwnd = CreateWindowEx(0, "PowWatchCls", "PowWatch", 0, 0, 0, 0, 0, IntPtr.Zero, IntPtr.Zero, wc.hInstance, IntPtr.Zero);

        Guid[] gs = { LID, DISPLAY, ACDC, SESSION };
        for (int gi = 0; gi < gs.Length; gi++)
        {
            Guid g = gs[gi];   // copy: ref on a foreach variable fails (CS1657)
            IntPtr h = RegisterPowerSettingNotification(hwnd, ref g, 0);
            L("registered " + Name(g) + " -> 0x" + h.ToInt64().ToString("X") + " err=" + Marshal.GetLastWin32Error());
        }

        Thread t = new Thread(delegate() { Thread.Sleep(minutes * 60 * 1000); L("=== timeout ==="); Environment.Exit(0); });
        t.IsBackground = true; t.Start();

        MSG msg;
        while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) { DispatchMessage(ref msg); }
    }

    static string Name(Guid g)
    {
        if (g == LID) return "LID";
        if (g == DISPLAY) return "DISPLAY";
        if (g == ACDC) return "ACDC";
        if (g == SESSION) return "SESSIONSWITCH";
        return g.ToString();
    }

    static IntPtr Wnd(IntPtr h, uint m, IntPtr w, IntPtr l)
    {
        if (m == 0x0218 && w.ToInt32() == 0x8013)   // WM_POWERBROADCAST / PBT_POWERSETTINGCHANGE
        {
            POWERBROADCAST_SETTING pbs = (POWERBROADCAST_SETTING)Marshal.PtrToStructure(l, typeof(POWERBROADCAST_SETTING));
            int v = pbs.Data;
            string n = Name(pbs.PowerSetting);
            string meaning = "";
            if (n == "LID") meaning = v == 0 ? "CLOSED" : "OPEN";
            else if (n == "DISPLAY") meaning = v == 0 ? "OFF" : (v == 1 ? "ON" : "DIM");
            else if (n == "ACDC") meaning = v == 0 ? "AC" : "DC";
            else if (n == "SESSIONSWITCH") meaning = v == 0 ? "console display: off" : "console display: on";
            L(n + " = " + v + " (" + meaning + ")");
        }
        return DefWindowProc(h, m, w, l);
    }
}
