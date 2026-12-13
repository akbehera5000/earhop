using System.Threading.Channels;

namespace EarHop.Win;

/// <summary>Dispatches USB/I/O on a radio shared by the Windows stack and one AirPods AACP client.</summary>
sealed class DirectUsbRadio
{
    private readonly WinUsbBluetoothRadio radio;
    private readonly CancellationToken lifetime;
    private readonly UsbAirPodsMux mux = new();
    private readonly SemaphoreSlim output = new(1);
    private readonly SemaphoreSlim aclIn = new(1);
    private readonly SemaphoreSlim eventIn = new(1);
    private readonly Queue<byte[]> pendingInput = new();
    private TaskCompletionSource<ChannelReader<byte[]>> nextLink = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private Channel<byte[]>? activeLink;
    private readonly byte eventEndpoint, aclInEndpoint, aclOutEndpoint;

    public DirectUsbRadio(WinUsbBluetoothRadio radio, ulong address, CancellationToken lifetime)
    {
        this.radio = radio;
        this.lifetime = lifetime;
        eventEndpoint = (byte)(radio.ClassicEndpoint(true, 3) & 15);
        aclInEndpoint = (byte)(radio.ClassicEndpoint(true, 2) & 15);
        aclOutEndpoint = radio.ClassicEndpoint(false, 2);
        mux.Select(address);
        mux.Received += packet => activeLink?.Writer.TryWrite(packet);
        mux.Changed += () =>
        {
            if (mux.Ready && activeLink == null)
            {
                activeLink = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(64)
                {
                    FullMode = BoundedChannelFullMode.DropOldest,
                    SingleReader = true
                });
                nextLink.TrySetResult(activeLink.Reader);
            }
            else if (!mux.Ready && activeLink != null)
            {
                activeLink.Writer.TryComplete();
                activeLink = null;
                nextLink = new(TaskCreationOptions.RunContinuationsAsynchronously);
            }
        };
    }

    public async Task<bool> Send(byte[] packet)
    {
        lock (mux) if (!mux.Send(packet)) return false;
        await Drain();
        return true;
    }

    public Task<ChannelReader<byte[]>> Opened(CancellationToken stop)
    {
        lock (mux) return nextLink.Task.WaitAsync(stop);
    }
    public string Stage { get { lock (mux) return mux.Stage; } }

    public async Task<UsbIpRadioSession.Result> Transfer(UsbIpRadioSession.Request request, CancellationToken stop)
    {
        var h = request.Header;
        if (h.Endpoint == 0 && !h.Input && (h.Setup[0] & 0x60) == 0x20)
        {
            lock (mux) mux.HostCommand(request.Payload);
        }
        if (!h.Input && h.Endpoint == aclOutEndpoint && h.IsoPackets == 0)
        {
            await output.WaitAsync(stop);
            bool tracked = false;
            try
            {
                lock (mux) tracked = mux.WindowsAcl(request.Payload);
                var result = await radio.Transfer(request, stop);
                if (tracked && (result.Status != 0 || result.Length != request.Payload.Length))
                    throw new IOException("A shared Bluetooth ACL write did not complete.");
                return result;
            }
            catch (OperationCanceledException) when (tracked)
            {
                throw new IOException("A shared Bluetooth ACL write was canceled.");
            }
            finally { output.Release(); }
        }

        if (!h.Input || h.IsoPackets != 0 || (h.Endpoint != aclInEndpoint && h.Endpoint != eventEndpoint))
            return await radio.Transfer(request, stop);
        // Serialize reads for each endpoint so L2CAP fragments and controller events stay in wire order.
        bool acl = h.Endpoint == aclInEndpoint;
        var gate = acl ? aclIn : eventIn;
        await gate.WaitAsync(stop);
        try
        {
            while (true)
            {
                if (acl && pendingInput.TryDequeue(out var queued))
                {
                    if (queued.Length > h.Length) throw new IOException("Windows changed the USB ACL read size mid-frame.");
                    return new(0, queued.Length, queued, []);
                }
                var result = await radio.Transfer(request, stop);
                if (result.Status != 0 || result.Length == 0) return result;
                byte[]? data = null;
                lock (mux)
                {
                    if (acl)
                    {
                        foreach (byte[] packet in mux.RadioAcl(result.Data, h.Length - 4)) pendingInput.Enqueue(packet);
                    }
                    else data = mux.Event(result.Data);
                    mux.Open();
                }
                await Drain();
                if (!acl && data is { Length: > 0 }) return result with { Data = data, Length = data.Length };
            }
        }
        finally { gate.Release(); }
    }

    private async Task Drain()
    {
        await output.WaitAsync(lifetime);
        try
        {
            byte[]? bytes;
            lock (mux) bytes = mux.TakeLocal();
            if (bytes == null) return;
            var header = new UsbIpRadioTransfer.Header(false, 0, 0, aclOutEndpoint, false, 0, bytes.Length, 0, 0, 0, [], 0);
            var sent = await radio.Transfer(new(header, bytes, []), lifetime);
            if (sent.Status != 0 || sent.Length != bytes.Length)
                throw new IOException("Could not transmit the independent AirPods packet.");
        }
        finally { output.Release(); }
    }
}
