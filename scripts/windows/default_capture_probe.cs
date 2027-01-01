// Default capture endpoint probe (Windows, via csc.exe — no PowerShell/Python on Windows).
//
//   csc.exe /nologo /out:dc.exe default_capture_probe.cs
//   ./dc.exe
//
// Prints the default capture device for all 3 roles (console/multimedia/communications),
// lists active capture endpoints, and the default endpoint's master volume % + mute.
// WSLg's RDPSource follows the Windows default capture device — if it flips to
// "Steam Streaming Microphone" (or a muted endpoint), WSL voice capture goes silent.
using System;
using System.Runtime.InteropServices;

class DefaultCaptureProbe
{
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    class MMDeviceEnumeratorComObject { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceEnumerator
    {
        int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
        int GetDevice(string id, out IMMDevice device);
        int RegisterEndpointNotificationCallback(IntPtr client);
        int UnregisterEndpointNotificationCallback(IntPtr client);
    }

    [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDeviceCollection
    {
        int GetCount(out int count);
        int Item(int index, out IMMDevice device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IMMDevice
    {
        int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
        int OpenPropertyStore(int stgmAccess, out IPropertyStore props);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        int GetState(out int state);
    }

    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore
    {
        int GetCount(out int count);
        int GetAt(int index, out PROPERTYKEY key);
        int GetValue(ref PROPERTYKEY key, out PROPVARIANT value);
        int SetValue(ref PROPERTYKEY key, ref PROPVARIANT value);
        int Commit();
    }

    [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IAudioEndpointVolume
    {
        int RegisterControlChangeNotify(IntPtr notify);
        int UnregisterControlChangeNotify(IntPtr notify);
        int GetChannelCount(out int count);
        int SetMasterVolumeLevel(float levelDb, ref Guid ctx);
        int SetMasterVolumeLevelScalar(float level, ref Guid ctx);
        int GetMasterVolumeLevel(out float levelDb);
        int GetMasterVolumeLevelScalar(out float level);
        int SetChannelVolumeLevel(int ch, float levelDb, ref Guid ctx);
        int SetChannelVolumeLevelScalar(int ch, float level, ref Guid ctx);
        int GetChannelVolumeLevel(int ch, out float levelDb);
        int GetChannelVolumeLevelScalar(int ch, out float level);
        int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid ctx);
        int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
    }

    struct PROPERTYKEY { public Guid fmtid; public int pid; }

    [StructLayout(LayoutKind.Sequential)]
    struct PROPVARIANT
    {
        public ushort vt; public ushort w1, w2, w3;
        public IntPtr ptr; public IntPtr ptr2;
    }

    static string FriendlyName(IMMDevice dev)
    {
        IPropertyStore ps;
        dev.OpenPropertyStore(0, out ps);
        PROPERTYKEY key = new PROPERTYKEY();
        key.fmtid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0");
        key.pid = 14; // PKEY_Device_FriendlyName
        PROPVARIANT pv;
        ps.GetValue(ref key, out pv);
        if (pv.vt == 31 && pv.ptr != IntPtr.Zero) return Marshal.PtrToStringUni(pv.ptr);
        return "(no name) vt=" + pv.vt;
    }

    static void Main()
    {
        var en = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
        string[] roles = { "console", "multimedia", "communications" };
        IMMDevice def = null;
        for (int role = 0; role < 3; role++)
        {
            IMMDevice d;
            int hr = en.GetDefaultAudioEndpoint(1, role, out d);
            if (hr == 0 && d != null)
            {
                Console.WriteLine("default-capture[" + roles[role] + "]: " + FriendlyName(d));
                if (def == null) def = d;
            }
            else Console.WriteLine("default-capture[" + roles[role] + "]: (none) hr=0x" + hr.ToString("X"));
        }
        if (def != null)
        {
            Guid iid = typeof(IAudioEndpointVolume).GUID;
            object o;
            int hr = def.Activate(ref iid, 23 /*CLSCTX_ALL*/, IntPtr.Zero, out o);
            if (hr == 0 && o != null)
            {
                var v = (IAudioEndpointVolume)o;
                float level; v.GetMasterVolumeLevelScalar(out level);
                bool mute; v.GetMute(out mute);
                Console.WriteLine("default-capture volume=" + (level * 100).ToString("F0") + "% mute=" + mute);
            }
        }
        IMMDeviceCollection col;
        en.EnumAudioEndpoints(1, 1 /*DEVICE_STATE_ACTIVE*/, out col);
        int n; col.GetCount(out n);
        Console.WriteLine("active capture endpoints: " + n);
        for (int i = 0; i < n; i++)
        {
            IMMDevice d; col.Item(i, out d);
            string id; d.GetId(out id);
            int st; d.GetState(out st);
            Console.WriteLine("  - " + FriendlyName(d) + "  [state=" + st + "]  " + id);
        }
    }
}
