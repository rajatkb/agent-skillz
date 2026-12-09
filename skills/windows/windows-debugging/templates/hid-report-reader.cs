// HID report reader — logs every input report from selected HID collections with timestamps.
// Compile: C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /target:exe /out:HidRep.exe HidRep.cs
// Run elevated:  HidRep.exe "C:\Users\<u>\AppData\Local\Temp\hidrep.log" 15     (15 = minutes)
//
// WHY THIS EXISTS: hooks and Raw Input only see the *current desktop*, so on a locked/secure-desktop
// session (the exact state during "screen off, machine awake") they log nothing and prove nothing.
// Reading a HID device handle works regardless of focus/desktop, and tells you whether a device still
// reports while the panel is dark.
//
// CRITICAL PATH RULE (this cost two failed runs):
//   Enumerate interface paths from HKLM\SYSTEM\CurrentControlSet\Control\DeviceClasses\
//     {4d1e55b2-f16f-11cf-88cb-001111000030}
//   Subkey names look like  ##?#HID#VID_0B05&PID_19B6&Col04#7&...#{guid}
//   Transform ONLY the "##?#" prefix into \\?\ and KEEP the '#' separators.
//   - converting every '#' to '\'  -> CreateFile err=3 (ERROR_PATH_NOT_FOUND)
//   - using a doubled prefix        -> CreateFile err=3 as well
//   Build the prefix from char codes (92 = '\') so C# escaping cannot corrupt it.
//
// EXPECTED OPEN FAILURES (not a bug in this code):
//   err=5 / err=32 on  HID\...COL04 (HID Keyboard Device) and  ASCE1206 Col01 (touchpad mouse
//   collection) — the OS holds those exclusively. WHAT STILL OPENS ARE THE VENDOR COLLECTIONS
//   (ASUS Col02/Col06, 0x5D-prefixed 33-byte frames). Those are NOT keystrokes: a capture of vendor
//   chatter does not prove user input reached the OS. State that limitation explicitly.
//
// Interpretation: compare a dark-window capture against an awake capture of the same real typing.
// Divergence => input is not being delivered in the dark; identical => the deliverable path is alive
// and the fault is downstream (display-on request).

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
                    // prefix \\?\ + rest with '#' kept intact
                    string p = new string(new char[] { bs, bs, (char)63, bs }) + n.Substring(4);
                    string low = p.ToLowerInvariant();
                    if (low.Contains("asce1206") || low.Contains("vid_0b05") || low.Contains("vid_258a") || low.Contains("vid_046d"))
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
        // GENERIC_READ, FILE_SHARE_READ|WRITE, OPEN_EXISTING
        IntPtr h = CreateFile(path, 0x80000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
        if (h == (IntPtr)(-1)) { W("OPEN FAIL " + Tag(path) + " err=" + Marshal.GetLastWin32Error()); return; }
        W("OPEN OK " + Tag(path));
        byte[] buf = new byte[1024];
        while (true)
        {
            int read;
            if (!ReadFile(h, buf, buf.Length, out read, IntPtr.Zero))
            {
                W("READ FAIL " + Tag(path) + " err=" + Marshal.GetLastWin32Error());
                break;
            }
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
        int i = p.IndexOf("hid#", StringComparison.OrdinalIgnoreCase);
        if (i < 0) i = 0;
        int j = p.IndexOf("#{", i, StringComparison.OrdinalIgnoreCase);
        string s = j > i ? p.Substring(i, j - i) : p.Substring(i);
        return s.Length > 70 ? s.Substring(0, 70) : s;
    }
}
