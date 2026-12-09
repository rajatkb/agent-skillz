// hid-report-reader.cs — logs every HID input report with a timestamp, independent of
// focus, desktop or lock state (the HID class driver fans reports out to every open handle).
//
// Build (no SDK needed, .NET Framework compiler ships with Windows):
//   C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /target:exe ^
//       /out:"%TEMP%\HidRep.exe" "%TEMP%\HidRep.cs"
//   From PowerShell use:  & $csc /nologo /target:exe "/out:$exe" "$src"
//   (`/out:(Join-Path ...)` fails with CS2005 and leaves the OLD exe in place — which then
//    reproduces the previous bug and looks like the fix didn't work.)
// Run (elevated, hidden):
//   Start-Process "%TEMP%\HidRep.exe" -ArgumentList '"%TEMP%\hidrep.log"','15' -WindowStyle Hidden
//   (arg1 = log path, arg2 = minutes to run)
//
// Path rules that matter (see references/wake-forensics-deep-probes.md):
//   * enumerate HKLM\SYSTEM\CurrentControlSet\Control\DeviceClasses\{4d1e55b2-...}
//   * convert only the "##?#" prefix to \\?\  — KEEP the '#' separators
//   * err=3  -> malformed path (doubled backslash / '#' turned into '\')
//   * err=5/32 -> collection held exclusively (e.g. AsusPTPService owns the touchpad)
//   * ASUS VID_0B05&PID_19B6: keys arrive as 33-byte 0x5D frames on vendor collection Col06
//     (plus a 2-byte '05 00' on Col02). There is NO 8-byte boot-style report, so 'no standard
//     keyboard report' proves nothing — compare the awake signature against the dark one.
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32;

class HidRep
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(IntPtr h, byte[] buf, int n, out int read, IntPtr ov);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);

    const uint GENERIC_READ = 0x80000000;
    const uint FILE_SHARE_RW = 3;
    const uint OPEN_EXISTING = 3;

    static StreamWriter log;
    static readonly object lk = new object();
    static void W(string s) { lock (lk) { log.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "  " + s); } }

    static void Main(string[] args)
    {
        string outPath = args.Length > 0 ? args[0] : Path.Combine(Path.GetTempPath(), "hidrep.log");
        int minutes = args.Length > 1 ? int.Parse(args[1]) : 15;
        log = new StreamWriter(outPath, true); log.AutoFlush = true;
        W("=== hid report reader start (pid " + System.Diagnostics.Process.GetCurrentProcess().Id + ") ===");

        // filter: edit for the devices you care about
        string[] want = { "asce1206", "vid_0b05", "vid_258a", "vid_046d" };

        string key = @"SYSTEM\CurrentControlSet\Control\DeviceClasses\{4d1e55b2-f16f-11cf-88cb-001111000030}";
        List<string> paths = new List<string>();
        using (RegistryKey k = Registry.LocalMachine.OpenSubKey(key))
        {
            if (k != null)
                foreach (string n in k.GetSubKeyNames())
                {
                    char bs = (char)92;
                    // "##?#" -> "\\?\"  and keep '#' untouched afterwards
                    string p = new string(new char[] { bs, bs, (char)63, bs }) + n.Substring(4);
                    string low = p.ToLowerInvariant();
                    foreach (string w in want) if (low.Contains(w)) { paths.Add(p); break; }
                }
        }
        W("candidate hid interfaces: " + paths.Count);
        foreach (string p in paths) W("  found " + p);

        foreach (string p in paths)
        {
            string pp = p;
            Thread t = new Thread(() => Reader(pp)); t.IsBackground = true; t.Start();
        }
        Thread.Sleep(minutes * 60 * 1000);
        W("=== timeout, exiting ===");
        Environment.Exit(0);
    }

    static void Reader(string path)
    {
        IntPtr h = CreateFileW(path, GENERIC_READ, FILE_SHARE_RW, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
        if (h == (IntPtr)(-1)) { W("OPEN FAIL " + path + " err=" + Marshal.GetLastWin32Error()); return; }
        W("OPEN OK " + Tag(path));
        byte[] buf = new byte[1024];
        while (true)
        {
            int read;
            if (!ReadFile(h, buf, buf.Length, out read, IntPtr.Zero)) { W("READ FAIL " + Tag(path) + " err=" + Marshal.GetLastWin32Error()); break; }
            if (read > 0)
            {
                StringBuilder sb = new StringBuilder();
                for (int i = 0; i < Math.Min(read, 20); i++) sb.Append(buf[i].ToString("X2")).Append(' ');
                W("REPORT " + Tag(path) + " len=" + read + " " + sb.ToString().Trim());
            }
        }
        CloseHandle(h);
    }

    static string Tag(string p)
    {
        int i = p.IndexOf("HID#", StringComparison.OrdinalIgnoreCase); if (i < 0) i = 0;
        int j = p.IndexOf("#{", i, StringComparison.OrdinalIgnoreCase);
        string s = j > i ? p.Substring(i, j - i) : p.Substring(i);
        return s.Length > 70 ? s.Substring(0, 70) : s;
    }
}
