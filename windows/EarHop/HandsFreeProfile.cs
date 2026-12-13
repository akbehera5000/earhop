using System.ComponentModel;
using System.Runtime.InteropServices;

namespace EarHop.Win;

static class HandsFreeProfile
{
    private static readonly Guid Service = new("0000111E-0000-1000-8000-00805F9B34FB");

    public static bool Read(ulong address) => WithRadio(address, Read);

    public static bool Set(ulong address, bool enabled) => WithRadio(address, (radio, device) =>
    {
        if (Read(radio, device) == enabled) return enabled;
        uint error = BluetoothSetServiceState(radio, in device, in Service, enabled ? 1u : 0u);
        bool actual = Read(radio, device);
        if (actual != enabled) throw new Win32Exception((int)error, "Windows did not apply the Hands-Free profile change.");
        return actual;
    });

    private static bool Read(IntPtr radio, Device device)
    {
        uint count = 0;
        uint error = BluetoothEnumerateInstalledServices(radio, in device, ref count, null);
        if (error == 1168) return false;
        if (error is not (0 or 234)) throw new Win32Exception((int)error);
        if (count == 0) return false;
        var services = new Guid[count];
        error = BluetoothEnumerateInstalledServices(radio, in device, ref count, services);
        if (error != 0) throw new Win32Exception((int)error);
        return Array.IndexOf(services, Service, 0, (int)count) >= 0;
    }

    private static bool WithRadio(ulong address, Func<IntPtr, Device, bool> run)
    {
        uint size = sizeof(uint);
        IntPtr search = BluetoothFindFirstRadio(in size, out var radio);
        if (search == IntPtr.Zero) throw new InvalidOperationException("No Windows Bluetooth radio was found.");
        try
        {
            do
            {
                try
                {
                    var device = new Device { Size = (uint)Marshal.SizeOf<Device>(), Address = address };
                    if (BluetoothGetDeviceInfo(radio, ref device) == 0 && device.Remembered != 0)
                        return run(radio, device);
                }
                finally { CloseHandle(radio); }
            } while (BluetoothFindNextRadio(search, out radio));
        }
        finally { BluetoothFindRadioClose(search); }
        throw new InvalidOperationException("Windows could not find the paired earbuds.");
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Device
    {
        public uint Size;
        public ulong Address;
        public uint DeviceClass, Connected, Remembered, Authenticated;
        public SystemTime LastSeen, LastUsed;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 248)] public string Name;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SystemTime { public ushort Year, Month, DayOfWeek, Day, Hour, Minute, Second, Milliseconds; }

    [DllImport("bthprops.cpl")] private static extern IntPtr BluetoothFindFirstRadio(in uint size, out IntPtr radio);
    [DllImport("bthprops.cpl")] private static extern bool BluetoothFindNextRadio(IntPtr search, out IntPtr radio);
    [DllImport("bthprops.cpl")] private static extern bool BluetoothFindRadioClose(IntPtr search);
    [DllImport("bthprops.cpl")] private static extern uint BluetoothGetDeviceInfo(IntPtr radio, ref Device device);
    [DllImport("bthprops.cpl")] private static extern uint BluetoothSetServiceState(IntPtr radio, in Device device, in Guid service, uint flags);
    [DllImport("bthprops.cpl")] private static extern uint BluetoothEnumerateInstalledServices(IntPtr radio, in Device device, ref uint count, [Out] Guid[]? services);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);
}
