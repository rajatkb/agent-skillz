// hid-report-reader-registry-paths.cs
// Logs HID input reports at device level — works while the panel is off / session locked.
// Compile (no SDK needed):
//   csc.exe is at C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe
//   & $csc /nologo /target:exe "/out:<dir>\HidRep.exe" "<dir>\HidRep.cs"
// Run:  HidRep.exe "<log path>" <minutes>
//
// CRITICAL: device-interface subkeys look like  ##?#HID#ASCE1206&Col01#4&b24e9bc&0&0000#{guid}
// Convert ONLY the "##?#" prefix to "\\?\". Keep the remaining '#' separators.
// Replacing every '#' with '\' makes CreateFile fail with err=3 (ERROR_PATH_NOT_FOUND).
// err=5 / err=32 on open = collection held exclusively (e.g. touchpad while AsusPTPService runs).

using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Collections.Generic;
using Microsoft.Win32;
using System.Runtime.InteropServices;

class HidRep
{
    [DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
    static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(IntPtr h, byte[] buf, int n, out int read, IntPtr ov);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);

    static StreamWriter log;
    static readonly object lk = new object();
    static void W(string s) { lock (lk) { log.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + "  " + s); } }

    static void Main(string[] args)
    {
        string outPath = args.Length > 0 ? args[0] : Path.Combine(Path.GetTempPath(), "hidrep.log");
        int minutes = args.Length > 1 ? int.Parse(args[1]) : 15;
        log = new StreamWriter(outPath, true); log.AutoFlush = true;
        W("=== hid report reader start (pid " + System.Diagnostics.Process.GetCurrentProcess().Id + ") ===");

        string ifaceKey = @"SYSTEM\CurrentControlSet\Control\DeviceClasses\{4d1e55b2-f16f-11cf-88cb-001111000030}";
        List<string> paths = new List<string>();
        using (RegistryKey k = Registry.LocalMachine.OpenSubKey(ifaceKey))
        {
            if (k != null)
                foreach (string n in k.GetSubKeyNames())
                {
                    char bs = (char)92;
                    // "\\?\" + name[4:]  — built without backslash literals
                    string p = new string(new char[] { bs, bs, (char)63, bs }) + n.Substring(4);
                    string low = p.ToLowerInvariant();
                    // narrow to the devices you care about
                    if (low.Contains("asce1206") || low.Contains("vid_0b05") ||
                        low.Contains("vid_258a") || low.Contains("vid_046d"))
                        paths.Add(p);
                }
        }
        W("candidate hid interfaces: " + paths.Count);
        foreach (string p in paths) W("  found " + p);

        foreach (string p in paths)
        {
            string pp = p;
            Thread t = new Thread(() => Reader(pp));
            t.IsBackground = true;
            t.Start();
        }
        Thread.Sleep(minutes * 60 * 1000);
        W("=== timeout, exiting ===");
        Environment.Exit(0);
    }

    static void Reader(string path)
    {
        IntPtr h = CreateFile(path, 0x80000000u /*GENERIC_READ*/, 3u /*SHARE_READ|SHARE_WRITE*/,
                              IntPtr.Zero, 3u /*OPEN_EXISTING*/, 0u, IntPtr.Zero);
        if (h == (IntPtr)(-1)) { W("OPEN FAIL " + path + " err=" + Marshal.GetLastWin32Error()); return; }
        W("OPEN OK " + path);
        byte[] buf = new byte[1024];
        while (true)
        {
            int read;
            if (!ReadFile(h, buf, buf.Length, out read, IntPtr.Zero))
            { W("READ FAIL " + path + " err=" + Marshal.GetLastWin32Error()); break; }
            if (read > 0)
            {
                StringBuilder sb = new StringBuilder();
                for (int i = 0; i < Math.Min(read, 20); i++) sb.Append(buf[i].ToString("X2")).Append(' ');
                W("REPORT " + path + " len=" + read + " " + sb.ToString().Trim());
            }
        }
        CloseHandle(h);
    }
}
