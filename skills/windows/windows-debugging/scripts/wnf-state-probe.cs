// wnf-state-probe.cs — read a WNF state's live value from user mode (read-only, no admin needed
// for most power states; SYSTEM-only states return 0xC0000022).
//
// Build (no SDK required):
//   C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /target:exe /platform:x64 \
//       /out:C:\Tools\wnf\wnfprobe.exe wnf-state-probe.cs
//
// Run:  wnfprobe.exe [stateNameHex] [seconds]
//   default state = 0x41C6013DA3BD3075  (WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX)
//   default duration = 60s, sampled every 250 ms
//
// Why this exists: Modern Standby suspends user-mode processes and Win32k 700 only lands in the
// event log AFTER the fact. This gives an instant readout of the value the gate publishes, so a
// candidate fix can be validated in one display timeout instead of by log archaeology.
//
// Interpreting WNF_PO_INPUT_SUPPRESS_NOTIFICATION_EX:
//   byte0 = 0 -> not suppressed        (input should wake the panel)
//   byte0 = 1 -> suppressed            (input dropped before it becomes a wake)
//   byte0 = 2 -> policy-disabled       (input passes, display-on request still withheld)
//   byte1     -> veto flag compared by nt's gate (stays 0 on GA403WR even with HDMI attached,
//                 which is why "external display present" never protects this machine)
//
// Measured example (GA403WR, 26H2, AC):
//   18:44:15  state 0   screen on
//   18:49:29  state 1   <- 5m14s = the 300 s video-idle timeout, to the second
//   18:49:46  state 0   <- power button only; a mouse click during the dark window changed nothing

using System;
using System.Runtime.InteropServices;
using System.Threading;

class WnfProbe
{
    [DllImport("ntdll.dll")]
    static extern int NtQueryWnfStateData(ref ulong StateName, IntPtr TypeId, IntPtr Scope,
                                          out uint ChangeStamp, byte[] Buffer, ref uint BufferSize);

    static string Decode(int v)
    {
        switch (v)
        {
            case 0: return "0  = NO SUPPRESSION (input should wake the panel)";
            case 1: return "1  = SUPPRESSED (input dropped before becoming a wake)";
            case 2: return "2  = suppressed but policy-disabled (input passes, display blocked)";
            default: return v + " = unknown (decode per the state's own schema)";
        }
    }

    static int Main(string[] args)
    {
        ulong name = args.Length > 0
            ? Convert.ToUInt64(args[0].Replace("0x", ""), 16)
            : 0x41C6013DA3BD3075UL;
        int seconds = args.Length > 1 ? int.Parse(args[1]) : 60;

        Console.WriteLine("WNF probe: 0x{0:X16}  sampling {1}s / 250 ms", name, seconds);
        Console.WriteLine();

        byte[] buf = new byte[16];
        uint size, stamp;
        int last = -999; string lastRaw = "";
        DateTime end = DateTime.Now.AddSeconds(seconds);

        while (DateTime.Now < end)
        {
            size = (uint)buf.Length; stamp = 0;
            int st = NtQueryWnfStateData(ref name, IntPtr.Zero, IntPtr.Zero, out stamp, buf, ref size);
            if (st != 0)
            {
                Console.WriteLine("[{0:HH:mm:ss.fff}] query failed NTSTATUS=0x{1:X8}{2}",
                    DateTime.Now, st,
                    st == unchecked((int)0xC0000022) ? "  ACCESS_DENIED (state is SYSTEM-only)" : "");
                Thread.Sleep(1000);
                continue;
            }

            string raw = BitConverter.ToString(buf, 0, (int)Math.Min(size, 8));
            int v = buf[0];
            if (v != last || raw != lastRaw)
            {
                int veto = size > 1 ? buf[1] : -1;
                Console.WriteLine("[{0:HH:mm:ss.fff}] state = {1}", DateTime.Now, Decode(v));
                Console.WriteLine("                veto={0}  raw={1}  size={2}  stamp={3}", veto, raw, size, stamp);
                last = v; lastRaw = raw;
            }
            Thread.Sleep(250);
        }
        Console.WriteLine("done.");
        return 0;
    }
}
