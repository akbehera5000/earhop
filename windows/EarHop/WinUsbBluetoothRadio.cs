using System.Buffers.Binary;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace EarHop.Win;

/// <summary>USB/IP transfer backend for an exclusively opened, WinUSB-bound Bluetooth controller.</summary>
sealed class WinUsbBluetoothRadio : IDisposable
{
    private const int Pending = 997;
    private const int PipeError = -32;
    private const int Unsupported = -95;
    private readonly SafeFileHandle file;
    private readonly Dictionary<byte, IntPtr> interfaces = new();
    private readonly Dictionary<byte, byte> alternates = new();
    private IntPtr primary;
    private readonly byte[] device;
    private readonly UsbRadioDescriptors config;
    private readonly uint speed;

    public ushort Vendor => BinaryPrimitives.ReadUInt16LittleEndian(device.AsSpan(8));
    public ushort Product => BinaryPrimitives.ReadUInt16LittleEndian(device.AsSpan(10));

    public WinUsbBluetoothRadio(string path)
    {
        // FILE_FLAG_OVERLAPPED is required by WinUSB. Sharing is disabled so a second proxy cannot open the radio.
        file = CreateFileW(path, 0xc0000000, 0, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
        if (file.IsInvalid)
        {
            var error = LastError("Open the physical WinUSB interface");
            file.Dispose();
            throw error;
        }
        try
        {
            if (!WinUsb_Initialize(file, out primary)) throw LastError("Initialize WinUSB");
            device = Descriptor(primary, 1, 18);
            if (device.Length != 18 || device[0] != 18 || device[1] != 1 || device[17] != 1)
                throw new InvalidDataException("Expected a USB device with one configuration.");
            byte[] configHeader = Descriptor(primary, 2, 9);
            if (configHeader.Length != 9) throw new InvalidDataException("Incomplete USB configuration header.");
            int configLength = BinaryPrimitives.ReadUInt16LittleEndian(configHeader.AsSpan(2));
            if (configLength is < 9 or > 4096) throw new InvalidDataException("Invalid Bluetooth USB configuration length.");
            config = UsbRadioDescriptors.Parse(Descriptor(primary, 2, configLength));
            uint size = 1;
            if (!WinUsb_QueryDeviceInformation(primary, 1, ref size, out byte winSpeed)) throw LastError("Read WinUSB link speed");
            // WinUSB returns 1 for full-speed or lower and 3 for high-speed or higher.
            // This backend covers USB 2 Bluetooth radios, which use bulk transfers and cannot run at low speed.
            if (device[3] >= 3 || winSpeed is not (1 or 3)) throw new NotSupportedException("Expected a USB 2 Bluetooth radio.");
            speed = winSpeed == 1 ? 2u : 3u;
            AddInterface(primary);
            for (byte i = 0; i < config.DefaultInterfaces.Count() - 1; i++)
            {
                if (!WinUsb_GetAssociatedInterface(primary, i, out var handle)) throw LastError("Open the associated WinUSB interface");
                try { AddInterface(handle); }
                catch { WinUsb_Free(handle); throw; }
            }
        }
        catch { Dispose(); throw; }
    }

    private void AddInterface(IntPtr handle)
    {
        byte[] settings = new byte[9];
        if (!WinUsb_QueryInterfaceSettings(handle, 0, settings) ||
            !WinUsb_GetCurrentAlternateSetting(handle, out byte alternate)) throw LastError("Read WinUSB interface settings");
        byte number = settings[2];
        if (!config.HasAlternate(number, alternate) || interfaces.ContainsKey(number))
            throw new InvalidDataException("WinUSB interface does not match the configuration descriptor.");
        interfaces.Add(number, handle);
        alternates.Add(number, alternate);
    }

    public UsbIpRadioSession Export(Action<UsbIpRadioSession.Request, UsbIpRadioSession.Result>? observe = null,
        Func<UsbIpRadioSession.Request, CancellationToken, Task<UsbIpRadioSession.Result>>? relay = null) =>
        new(device, config.Configuration, speed, config.InterfaceTriples, async (request, token) =>
        {
            var result = await (relay ?? Transfer)(request, token).ConfigureAwait(false);
            observe?.Invoke(request, result);
            return result;
        });

    internal Task<UsbIpRadioSession.Result> Transfer(UsbIpRadioSession.Request request, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var header = request.Header;
        byte address = (byte)(header.Endpoint | (header.Input ? 0x80 : 0));
        if (header.IsoPackets > 0) return Task.FromResult(Failure(request, Unsupported));
        if (header.Endpoint == 0) return Control(request, token);
        var endpoint = config.FindEndpoint(address, alternates);
        if (endpoint is not { Type: 2 or 3 } pipe) return Task.FromResult(Failure(request, PipeError));
        return TransferAsync(request, interfaces[pipe.Interface.Number], address, default, token);
    }

    internal byte ClassicEndpoint(bool input, byte type)
    {
        // The Bluetooth HCI USB transport has interrupt events and two ACL bulk pipes on one interface.
        var hci = config.DefaultInterfaces.Single(i => i is { Class: 0xe0, Subclass: 1, Protocol: 1 } &&
            Enumerable.Range(1, 15).Any(n => config.FindEndpoint((byte)n, alternates) is { Type: 2 } ep && ep.Interface == i));
        return Enumerable.Range(1, 15).Select(n => (byte)(n | (input ? 0x80 : 0)))
            .Single(address => config.FindEndpoint(address, alternates) is { } ep && ep.Type == type && ep.Interface == hci);
    }

    private Task<UsbIpRadioSession.Result> Control(UsbIpRadioSession.Request request, CancellationToken token)
    {
        var header = request.Header;
        var setup = new Setup(header.Setup);
        if (setup.Length != header.Length || ((setup.Type & 0x80) != 0) != header.Input || header.Length > 4096)
            return Task.FromResult(Failure(request, UsbIpRadioTransfer.InvalidTransfer));
        IntPtr handle = primary;
        byte index = (byte)setup.Index;
        switch (setup.Type & 0x1f)
        {
            case 1:
                if (!interfaces.TryGetValue(index, out handle)) return Task.FromResult(Failure(request, PipeError));
                break;
            case 2:
                if (config.FindEndpoint(index, alternates) is not { } pipe) return Task.FromResult(Failure(request, PipeError));
                handle = interfaces[pipe.Interface.Number];
                break;
        }
        if (setup is { Type: 0, Request: 9, Index: 0, Length: 0 }) // SET_CONFIGURATION
            return Task.FromResult(Failure(request, setup.Value == config.Configuration ? 0 : Unsupported));
        if (setup is { Type: 1, Request: 11, Length: 0 }) // SET_INTERFACE
        {
            if (setup.Value > byte.MaxValue || !config.HasAlternate(index, (byte)setup.Value) ||
                !WinUsb_SetCurrentAlternateSetting(handle, (byte)setup.Value))
                return Task.FromResult(Failure(request, PipeError));
            alternates[index] = (byte)setup.Value;
            return Task.FromResult(Failure(request, 0));
        }
        if (setup is { Type: 2, Request: 1, Value: 0, Length: 0 }) // CLEAR_FEATURE(ENDPOINT_HALT)
            return Task.FromResult(Failure(request, WinUsb_ResetPipe(handle, index) ? 0 : PipeError));
        return TransferAsync(request, handle, 0, setup, token);
    }

    private async Task<UsbIpRadioSession.Result> TransferAsync(UsbIpRadioSession.Request request, IntPtr handle,
        byte address, Setup setup, CancellationToken token)
    {
        var header = request.Header;
        byte[] buffer = header.Input ? new byte[header.Length] : request.Payload;
        using var completion = new EventWaitHandle(false, EventResetMode.ManualReset);
        var pinned = GCHandle.Alloc(buffer, GCHandleType.Pinned);
        IntPtr overlapped = IntPtr.Zero;
        try
        {
            overlapped = Marshal.AllocHGlobal(Marshal.SizeOf<Overlapped>());
            Marshal.StructureToPtr(new Overlapped { Event = completion.SafeWaitHandle.DangerousGetHandle() }, overlapped, false);
            IntPtr bytes = pinned.AddrOfPinnedObject();
            uint length = (uint)buffer.Length;
            bool done = header.Endpoint == 0 ? WinUsb_ControlTransfer(handle, setup, bytes, length, out uint count, overlapped)
                : header.Input ? WinUsb_ReadPipe(handle, address, bytes, length, out count, overlapped)
                : WinUsb_WritePipe(handle, address, bytes, length, out count, overlapped);
            int error = done ? 0 : Marshal.GetLastWin32Error();
            if (error == Pending)
            {
                var signal = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                var wait = ThreadPool.RegisterWaitForSingleObject(completion, (_, _) => signal.TrySetResult(), null,
                    Timeout.Infinite, executeOnlyOnce: true);
                var io = overlapped;
                try
                {
                    using var cancel = token.Register(() => CancelIoEx(file, io));
                    // CancelIoEx requests cancellation. The kernel still owns both buffers until completion.
                    await signal.Task.ConfigureAwait(false);
                    done = WinUsb_GetOverlappedResult(handle, io, out count, false);
                    error = done ? 0 : Marshal.GetLastWin32Error();
                }
                finally { wait.Unregister(null); }
            }
            token.ThrowIfCancellationRequested();
            if (error != 0 || count > length) return Failure(request, error switch { 1167 => -19, 121 => -110, 995 => -104, _ => PipeError });
            return new(0, (int)count, header.Input ? buffer[..(int)count] : [], []);
        }
        finally
        {
            Marshal.FreeHGlobal(overlapped);
            pinned.Free();
        }
    }

    private static UsbIpRadioSession.Result Failure(UsbIpRadioSession.Request request, int error)
    {
        byte[] descriptors = request.IsoDescriptors.ToArray();
        for (int offset = 0; offset < descriptors.Length; offset += UsbIpRadioTransfer.IsoDescriptorSize)
        {
            BinaryPrimitives.WriteUInt32BigEndian(descriptors.AsSpan(offset + 8), 0);
            BinaryPrimitives.WriteInt32BigEndian(descriptors.AsSpan(offset + 12), error);
        }
        return new(error, 0, [], descriptors, request.Header.StartFrame, request.Header.IsoPackets);
    }

    private static byte[] Descriptor(IntPtr handle, byte type, int size)
    {
        byte[] buffer = new byte[size];
        if (!WinUsb_GetDescriptor(handle, type, 0, 0, buffer, (uint)size, out uint length))
            throw LastError($"Read USB descriptor {type}");
        return buffer[..(int)length];
    }

    private static Win32Exception LastError(string operation)
    {
        var error = new Win32Exception();
        return new(error.NativeErrorCode, $"{operation}: {error.Message} ({error.NativeErrorCode})");
    }

    public void Dispose()
    {
        // The export drains its transfers before its caller disposes the radio.
        foreach (var handle in interfaces.Values) if (handle != primary) WinUsb_Free(handle);
        interfaces.Clear();
        if (primary != IntPtr.Zero) WinUsb_Free(primary);
        primary = IntPtr.Zero;
        file.Dispose();
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private readonly struct Setup(byte[] data)
    {
        public readonly byte Type = data[0];
        public readonly byte Request = data[1];
        public readonly ushort Value = BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(2));
        public readonly ushort Index = BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(4));
        public readonly ushort Length = BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(6));
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Overlapped
    {
        public IntPtr Internal, InternalHigh;
        public uint Offset, OffsetHigh;
        public IntPtr Event;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool CancelIoEx(SafeFileHandle file, IntPtr overlapped);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_Initialize(SafeFileHandle file, out IntPtr handle);
    [DllImport("winusb.dll")] private static extern bool WinUsb_Free(IntPtr handle);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_GetDescriptor(IntPtr handle, byte type, byte index, ushort language, [Out] byte[] buffer, uint length, out uint returned);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_QueryDeviceInformation(IntPtr handle, uint type, ref uint size, out byte value);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_QueryInterfaceSettings(IntPtr handle, byte index, [Out] byte[] descriptor);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_GetCurrentAlternateSetting(IntPtr handle, out byte alternate);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_GetAssociatedInterface(IntPtr handle, byte index, out IntPtr associated);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_SetCurrentAlternateSetting(IntPtr handle, byte alternate);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_ResetPipe(IntPtr handle, byte address);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_ControlTransfer(IntPtr handle, Setup setup, IntPtr buffer, uint length, out uint count, IntPtr overlapped);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_ReadPipe(IntPtr handle, byte address, IntPtr buffer, uint length, out uint count, IntPtr overlapped);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_WritePipe(IntPtr handle, byte address, IntPtr buffer, uint length, out uint count, IntPtr overlapped);
    [DllImport("winusb.dll", SetLastError = true)] private static extern bool WinUsb_GetOverlappedResult(IntPtr handle, IntPtr overlapped, out uint count, bool wait);
}
