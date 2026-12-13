using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Text;

namespace EarHop;

/// <summary>One USB/IP export on an ephemeral loopback port. Physical transfers are supplied by the radio backend.</summary>
public sealed class UsbIpRadioSession : IDisposable
{
    private const uint DeviceId = 0x00010001;
    private const string Bus = "1-1";
    private const int MaxPending = 128;
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly byte[] device;
    private readonly byte[] interfaces;
    private readonly Func<Request, CancellationToken, Task<Result>> transfer;

    public sealed record Request(UsbIpRadioTransfer.Header Header, byte[] Payload, byte[] IsoDescriptors);
    public sealed record Result(int Status, int Length, byte[] Data, byte[] IsoDescriptors,
        uint StartFrame = 0, int ErrorCount = 0);
    private sealed record Pending(CancellationTokenSource Stop)
    {
        public Task? Completion { get; set; }
    }

    public UsbIpRadioSession(byte[] usbDeviceDescriptor, byte configuration, uint speed, byte[] interfaceTriples,
        Func<Request, CancellationToken, Task<Result>> transfer)
    {
        if (usbDeviceDescriptor.Length != 18 || usbDeviceDescriptor[0] != 18 || usbDeviceDescriptor[1] != 1)
            throw new ArgumentException("An 18-byte USB device descriptor is required.", nameof(usbDeviceDescriptor));
        if (interfaceTriples.Length == 0 || interfaceTriples.Length % 3 != 0 || interfaceTriples.Length / 3 > 255)
            throw new ArgumentException("Supply class, subclass, and protocol for each interface.", nameof(interfaceTriples));
        this.transfer = transfer;
        device = new byte[312];
        Encoding.ASCII.GetBytes("/earhop/usb/1-1").CopyTo(device, 0);
        Encoding.ASCII.GetBytes(Bus).CopyTo(device, 256);
        Put32(device.AsSpan(288), 1);
        Put32(device.AsSpan(292), 1);
        Put32(device.AsSpan(296), speed);
        for (int n = 0; n < 3; n++)
            Put16(device.AsSpan(300 + n * 2), BinaryPrimitives.ReadUInt16LittleEndian(usbDeviceDescriptor.AsSpan(8 + n * 2)));
        usbDeviceDescriptor.AsSpan(4, 3).CopyTo(device.AsSpan(306));
        device[309] = configuration;
        device[310] = usbDeviceDescriptor[17];
        device[311] = (byte)(interfaceTriples.Length / 3);
        interfaces = new byte[device[311] * 4];
        for (int n = 0; n < device[311]; n++) interfaceTriples.AsSpan(n * 3, 3).CopyTo(interfaces.AsSpan(n * 4));
        listener.Start(1);
    }

    public int Port => ((IPEndPoint)listener.LocalEndpoint).Port;

    /// <summary>Processes sequential clients. Only one client can import the export at a time.</summary>
    public async Task RunAsync(CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            using var client = await listener.AcceptTcpClientAsync(stop);
            try
            {
                var stream = client.GetStream();
                using var handshake = CancellationTokenSource.CreateLinkedTokenSource(stop);
                handshake.CancelAfter(TimeSpan.FromSeconds(5));
                byte[] greeting = new byte[8];
                await stream.ReadExactlyAsync(greeting, handshake.Token);
                if (BinaryPrimitives.ReadUInt16BigEndian(greeting) != 0x0111 ||
                    BinaryPrimitives.ReadUInt32BigEndian(greeting.AsSpan(4)) != 0) continue;
                ushort operation = BinaryPrimitives.ReadUInt16BigEndian(greeting.AsSpan(2));
                if (operation == 0x8005)
                {
                    await stream.WriteAsync(ListReply(), handshake.Token);
                    continue;
                }
                if (operation != 0x8003) continue;
                byte[] bus = new byte[32];
                await stream.ReadExactlyAsync(bus, handshake.Token);
                bool accepted = bus.AsSpan().SequenceEqual(device.AsSpan(256, 32));
                byte[] response = new byte[accepted ? 320 : 8];
                Put16(response, 0x0111);
                Put16(response.AsSpan(2), 3);
                Put32(response.AsSpan(4), accepted ? 0u : 1u);
                if (accepted) device.CopyTo(response, 8);
                await stream.WriteAsync(response, handshake.Token);
                if (accepted) await ImportAsync(stream, stop);
            }
            catch (IOException) { }
            catch (OperationCanceledException) when (!stop.IsCancellationRequested) { }
        }
    }

    private byte[] ListReply()
    {
        byte[] reply = new byte[12 + device.Length + interfaces.Length];
        Put16(reply, 0x0111);
        Put16(reply.AsSpan(2), 5);
        Put32(reply.AsSpan(8), 1);
        device.CopyTo(reply, 12);
        interfaces.CopyTo(reply, 12 + device.Length);
        return reply;
    }

    private async Task ImportAsync(NetworkStream stream, CancellationToken stop)
    {
        using var end = CancellationTokenSource.CreateLinkedTokenSource(stop);
        using var write = new SemaphoreSlim(1);
        var pending = new Dictionary<uint, Pending>();
        var workers = new HashSet<Task>();
        byte[] bytes = new byte[UsbIpRadioTransfer.HeaderSize];

        async Task Complete(Request request, Pending entry)
        {
            try
            {
                Result result = await transfer(request, entry.Stop.Token);
                await write.WaitAsync(end.Token);
                try
                {
                    lock (pending)
                    {
                        if (!pending.TryGetValue(request.Header.Sequence, out var active) || active != entry) return;
                        pending.Remove(request.Header.Sequence);
                    }
                    await stream.WriteAsync(UsbIpRadioTransfer.SubmitReply(request.Header, result.Status, result.Length,
                        result.Data, result.IsoDescriptors, result.StartFrame, result.ErrorCount), end.Token);
                }
                finally { write.Release(); }
            }
            catch (OperationCanceledException) when (entry.Stop.IsCancellationRequested || end.IsCancellationRequested) { }
            catch (Exception e) when (e is IOException or InvalidOperationException or ArgumentException) { end.Cancel(); }
        }

        void Reap()
        {
            foreach (var finished in workers.Where(t => t.IsCompleted).ToArray()) workers.Remove(finished);
        }

        try
        {
            while (!end.IsCancellationRequested)
            {
                await stream.ReadExactlyAsync(bytes, end.Token);
                var header = UsbIpRadioTransfer.Read(bytes, DeviceId) ?? throw new IOException("Invalid USB/IP transfer header.");
                if (header.Unlink)
                {
                    await write.WaitAsync(end.Token);
                    try
                    {
                        Pending? removed;
                        lock (pending) pending.Remove(header.UnlinkSequence, out removed);
                        if (removed != null) removed.Stop.Cancel();
                        await stream.WriteAsync(UsbIpRadioTransfer.UnlinkReply(header.Sequence, removed != null), end.Token);
                    }
                    finally { write.Release(); }
                    continue;
                }
                Reap();
                if (workers.Count >= MaxPending) throw new IOException("Too many pending USB/IP transfers.");
                byte[] payload = new byte[header.PayloadLength];
                byte[] descriptors = new byte[header.DescriptorLength];
                await stream.ReadExactlyAsync(payload, end.Token);
                await stream.ReadExactlyAsync(descriptors, end.Token);
                if (!UsbIpRadioTransfer.ValidIsoRequest(header, descriptors))
                    throw new IOException("Invalid USB/IP isochronous descriptors.");
                var entry = new Pending(CancellationTokenSource.CreateLinkedTokenSource(end.Token));
                lock (pending)
                {
                    if (!pending.TryAdd(header.Sequence, entry))
                    {
                        entry.Stop.Dispose();
                        throw new IOException("Duplicate USB/IP transfer sequence.");
                    }
                }
                async Task Track()
                {
                    await Complete(new Request(header, payload, descriptors), entry);
                    await write.WaitAsync();
                    try { entry.Stop.Dispose(); }
                    finally { write.Release(); }
                }
                workers.Add(Track());
            }
        }
        finally
        {
            end.Cancel();
            await Task.WhenAll(workers);
        }
    }

    private static void Put16(Span<byte> bytes, ushort value) => BinaryPrimitives.WriteUInt16BigEndian(bytes, value);
    private static void Put32(Span<byte> bytes, uint value) => BinaryPrimitives.WriteUInt32BigEndian(bytes, value);

    public void Dispose() => listener.Stop();
}
