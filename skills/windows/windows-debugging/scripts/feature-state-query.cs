// feature-state-query.cs — read the LIVE Windows feature store (no reboot, no admin).
//
// Answers "is this feature flag actually on, and does it even exist in this build?"
// using the same ntdll API ViVeTool uses (RtlQueryFeatureConfiguration /
// RtlQueryAllFeatureConfigurations), instead of inferring from registry overrides.
//
// Build (Windows, works from WSL):
//   csc /nologo /target:exe /platform:x64 /out:C:\Tools\wnf\featstate.exe feature-state-query.cs
//   (csc lives at C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe)
//
// Run:
//   featstate.exe                 -> full enumeration, lines: "ALL <id> <state> <priority> <variant>"
//   featstate.exe 43507710 62753472 -> single lookups with NTSTATUS
//
// Reading the result:
//   state 2 = ENABLED, 1 = disabled, 0 = default (falls back to build default)
//   NTSTATUS 0xC0000225 (STATUS_NOT_FOUND) = the feature does NOT exist in this build.
//   That last case is the important one: a name can still appear in
//   featurestaging-ext-*.dll / public ID lists while the running build never
//   registers it. Writing an Overrides key for it is a silent no-op, so ALWAYS
//   run this check BEFORE asking for a reboot to flip a feature.
//
// Struct layout verified against ViVe/NativeStructs.cs (RTL_FEATURE_CONFIGURATION):
//   uint FeatureId; uint CompactState; uint VariantPayload;
//   EnabledState = (CompactState & 0x30) >> 4
//   Priority     =  CompactState & 0x0F
//   RTL_FEATURE_CONFIGURATION_TYPE: Boot = 0, Runtime = 1

using System;
using System.Runtime.InteropServices;

class FeatState
{
    [StructLayout(LayoutKind.Sequential)]
    public struct CFG
    {
        public uint FeatureId;
        public uint CompactState;
        public uint VariantPayload;
    }

    [DllImport("ntdll.dll")]
    static extern int RtlQueryFeatureConfiguration(uint featureId, uint type, ref ulong changeStamp, out CFG cfg);

    [DllImport("ntdll.dll")]
    static extern int RtlQueryAllFeatureConfigurations(uint type, IntPtr changeStamp, IntPtr buffer, out int count);

    static string St(uint cs)
    {
        uint s = (cs & 0x30) >> 4;
        string name = s == 2 ? "ENABLED" : (s == 1 ? "disabled" : "default");
        return s + " (" + name + ")  priority=" + (cs & 0xF);
    }

    static void Main(string[] args)
    {
        const uint TYPE_RUNTIME = 1;

        if (args.Length > 0)
        {
            Console.WriteLine("=== single feature queries (Runtime) ===");
            foreach (string a in args)
            {
                uint id;
                if (!uint.TryParse(a, out id)) { Console.WriteLine("  bad id: " + a); continue; }
                ulong stamp = 0; CFG c;
                int r = RtlQueryFeatureConfiguration(id, TYPE_RUNTIME, ref stamp, out c);
                if (r != 0)
                    Console.WriteLine(string.Format("  id={0,-10} NTSTATUS=0x{1:X8}{2}",
                        id, r, r == unchecked((int)0xC0000225) ? "  (STATUS_NOT_FOUND - feature absent in this build)" : ""));
                else
                    Console.WriteLine(string.Format("  id={0,-10} state={1}", id, St(c.CompactState)));
            }
            return;
        }

        int count = 0;
        int rc = RtlQueryAllFeatureConfigurations(TYPE_RUNTIME, IntPtr.Zero, IntPtr.Zero, out count);
        if (count <= 0) { Console.WriteLine("enumerate failed rc=0x" + rc.ToString("X8") + " count=" + count); return; }

        int sz = Marshal.SizeOf(typeof(CFG));
        IntPtr buf = Marshal.AllocHGlobal(sz * count);
        try
        {
            int rc2 = RtlQueryAllFeatureConfigurations(TYPE_RUNTIME, IntPtr.Zero, buf, out count);
            if (rc2 != 0) { Console.WriteLine("second call failed rc=0x" + rc2.ToString("X8")); return; }
            for (int i = 0; i < count; i++)
            {
                CFG c = (CFG)Marshal.PtrToStructure(new IntPtr(buf.ToInt64() + i * sz), typeof(CFG));
                uint s = (c.CompactState & 0x30) >> 4;
                Console.WriteLine("ALL " + c.FeatureId + " " + s + " " + (c.CompactState & 0xF) + " " + c.VariantPayload);
            }
        }
        finally { Marshal.FreeHGlobal(buf); }
    }
}
