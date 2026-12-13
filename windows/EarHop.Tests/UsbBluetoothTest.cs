using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using EarHop;

static class UsbBluetoothTest
{
    public static bool Multiplexer()
    {
        var mux = new UsbAirPodsMux();
        mux.Select(0x060504030201);
        byte[] Buf(string hex) => Convert.FromHexString(hex);
        byte[] Signal(string hex) => UsbBluetooth.Fragment(8, 1, Buf(hex), 128).Single();
        string Hex(byte[]? b) => b == null ? "" : Convert.ToHexString(b).ToLowerInvariant();
        if (Hex(mux.Event(Buf("0e0b0105100080000005000000"))) != "0e0b0105100080000004000000") return false;
        mux.Event(Buf("030b0008000102030405060100"));
        if (mux.CanOpen) return false;
        mux.Event(Buf("080400080001"));
        if (!mux.CanOpen) return false;
        mux.WindowsAcl(Signal("02ff040001004000"));
        mux.Open();
        if (Hex(mux.TakeLocal()) != "08000c000800010002fe04000110407f") return false;
        if (Hex(mux.Event(Buf("13050108000200"))) != "13050108000100") return false;
        var windows = mux.RadioAcl(Signal("03ff0800420040000000000003fe08004300407f00000000"), 128);
        if (windows.Count != 1 || !Hex(windows[0]).EndsWith("03ff08004200400000000000")) return false;
        if (!Hex(mux.TakeLocal()).EndsWith("04ff08004300000001029b06")) return false;
        if (mux.Event(Buf("13050108000100")).Length != 0) return false;
        if (mux.RadioAcl(Signal("04010400407f000005ff0600407f00000000"), 128).Count != 0 ||
            !mux.Ready || !Hex(mux.TakeLocal()).EndsWith("05010600430000000000")) return false;
        byte[]? received = null;
        mux.Received += report => received = report;
        var packet = UsbBluetooth.Fragment(8, 0x7f40, Buf("0400040006000100"), 6).ToArray();
        byte[] other = UsbBluetooth.Fragment(9, 0x0042, Buf("aabb"), 128).Single();
        var coalesced = mux.RadioAcl([.. packet.SelectMany(fragment => fragment), .. other], 128);
        if (coalesced.Count != 1 || !coalesced[0].SequenceEqual(other)) return false;
        if (AirPodsProtocol.Wear(received ?? []) != Ear.One) return false;
        mux.Event(Buf("050400080013"));
        return !mux.Connected && !mux.Ready && mux.TakeLocal() == null;
    }

    public static bool DescriptorRouting()
    {
        byte[] bytes = Convert.FromHexString("0902400002010080320904000003e00101000705810310000107058202400000070502024000000904010000e00101000904010101e001010007058301090001");
        var config = UsbRadioDescriptors.Parse(bytes);
        var active = new Dictionary<byte, byte> { [0] = 0, [1] = 0 };
        if (config.Configuration != 1 || !config.InterfaceTriples.SequenceEqual(Convert.FromHexString("e00101e00101")) ||
            config.FindEndpoint(0x81, active) is not { Type: 3 } ||
            config.FindEndpoint(0x02, active) is not { Type: 2 } || config.FindEndpoint(0x83, active) != null)
            return false;
        active[1] = 1;
        if (config.FindEndpoint(0x83, active) is not { Type: 1, Interface.Number: 1 }) return false;
        bytes[9] = 0;
        try { UsbRadioDescriptors.Parse(bytes); }
        catch (InvalidDataException) { return true; }
        return false;
    }

    public static bool EarlyPeerConfiguration()
    {
        var channel = new UsbAirPodsChannel(0x7f40);
        _ = channel.Open(0xc0);
        var early = new UsbBluetooth.Signal(4, 1, Convert.FromHexString("407f00000202ffff"));
        if (!channel.Handle(early, () => 0xc1, out var reply) || reply != null) return false;
        var accepted = new UsbBluetooth.Signal(3, 0xc0, Convert.FromHexString("4100407f00000000"));
        if (!channel.Handle(accepted, () => 0xc1, out reply) ||
            reply?.SequenceEqual(Convert.FromHexString("04c108004100000001029b0605010600410000000000")) != true)
            return false;
        var configured = new UsbBluetooth.Signal(5, 0xc1, Convert.FromHexString("407f00000000"));
        return channel.Handle(configured, () => 0xc2, out reply) && reply == null && channel.Ready;
    }

    public static bool Channel()
    {
        var channel = new UsbAirPodsChannel(0x7f40);
        byte next = 0xc1;
        bool Handle(string input, string expected = "")
        {
            var signal = UsbBluetooth.ReadSignals(Convert.FromHexString(input))!.Single();
            return channel.Handle(signal, () => next++, out var reply) &&
                (reply ?? []).SequenceEqual(Convert.FromHexString(expected));
        }

        _ = channel.Open(0xc0);
        if (Handle("03bf08004100407f00000000") ||
            !Handle("03c008004100407f01000000") || channel.Ready ||
            !Handle("03c008004100407f00000000", "04c108004100000001029b06") ||
            Handle("05c10600410000000000") ||
            !Handle("05c10600407f00000000") || channel.Ready)
            return false;
        if (!Handle("04200800407f000001020100", "05200a0041000000010001023000") ||
            !Handle("04210900407f00002101fe8100", "052109004100000003002101fe") ||
            !Handle("04230f00407f00000409030000000000000000", "052311004100000001000409000000000000000000") ||
            !Handle("04220800407f000001020004", "05220600410000000000") ||
            !channel.Ready || channel.RemoteMtu != 1024)
            return false;
        return channel.Close(0xc2)?.SequenceEqual(Convert.FromHexString("06c204004100407f")) == true &&
            !channel.Ready && !Handle("07c204004000407f") && Handle("07c204004100407f") && channel.Closed;
    }

    public static bool Packets()
    {
        static byte[] Bytes(string hex) => Convert.FromHexString(hex);
        byte[] channel = UsbBluetooth.OpenAirPodsChannel(0x7f40, 0xc0);
        if (!channel.SequenceEqual(Bytes("02c004000110407f")) ||
            UsbBluetooth.ReadSignals(channel) is not [{ Code: 2, Id: 0xc0 }] ||
            UsbBluetooth.ReadSignals(Bytes("02c0040001")) != null) return false;
        var route = new UsbBluetoothReceive(32);
        byte[] payload = Bytes("0400040006000100");
        var local = UsbBluetooth.Fragment(8, 0x7f40, payload, 6)
            .Select(b => route.Route(UsbBluetooth.ReadAcl(b)!.Value, (handle, cid) => handle == 8 && cid == 0x7f40)).ToArray();
        if (local.Length != 2 || local.Any(r => r.ForwardToWindows) ||
            local[^1].LocalFrame?.Payload.SequenceEqual(payload) != true) return false;
        var windows = UsbBluetooth.Fragment(8, 0x0040, payload, 6)
            .Select(b => route.Route(UsbBluetooth.ReadAcl(b)!.Value, (_, cid) => cid == 0x7f40));
        if (windows.Any(p => !p.ForwardToWindows || p.LocalFrame != null)) return false;
        var oversized = UsbBluetooth.Fragment(8, 0x7f40, new byte[35], 10)
            .Select(b => route.Route(UsbBluetooth.ReadAcl(b)!.Value, (_, cid) => cid == 0x7f40));
        if (oversized.Any(p => p.ForwardToWindows || p.LocalFrame != null)) return false;
        var credits = new UsbBluetoothCredits(3);
        if (!credits.Submit(8, true) || !credits.Submit(8, false) || !credits.Submit(9, true) || credits.Submit(8, true)) return false;
        if (credits.Complete(Bytes("13050108000300")) != null || credits.Available != 0) return false;
        var complete = credits.Complete(Bytes("1309020800020009000100"));
        return credits.Available == 3 && complete?.SequenceEqual(Bytes("1309020800010009000100")) == true;
    }

    public static async Task<bool> Loopback()
    {
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var canceled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var session = new UsbIpRadioSession(Convert.FromHexString("12010002e001014087802900000101020301"),
            1, 2, [0xe0, 1, 1], async (request, token) =>
            {
                if (request.Header.Endpoint == 3)
                {
                    try { await Task.Delay(Timeout.Infinite, token); }
                    finally { canceled.TrySetResult(); }
                }
                byte[] data = request.Header.Input ? new byte[] { 0x0e, 0x00 } : [];
                int count = request.Header.Input ? data.Length : request.Payload.Length;
                return new UsbIpRadioSession.Result(0, count, data, []);
            });
        Task server = session.RunAsync(stop.Token);
        try
        {
            using var client = new TcpClient();
            await client.ConnectAsync(IPAddress.Loopback, session.Port, stop.Token);
            var stream = client.GetStream();
            byte[] import = new byte[40];
            Convert.FromHexString("0111800300000000312d31").CopyTo(import, 0);
            await stream.WriteAsync(import, stop.Token);
            byte[] reply = new byte[320];
            await stream.ReadExactlyAsync(reply, stop.Token);
            if (!reply.AsSpan(0, 8).SequenceEqual(Convert.FromHexString("0111000300000000")) ||
                !reply.AsSpan(308, 4).SequenceEqual(Convert.FromHexString("80870029"))) return false;

            byte[] Read(uint sequence, uint endpoint)
            {
                byte[] header = new byte[48];
                void Write(int offset, uint value) => BinaryPrimitives.WriteUInt32BigEndian(header.AsSpan(offset), value);
                Write(0, 1); Write(4, sequence); Write(8, 0x00010001); Write(12, 1); Write(16, endpoint); Write(24, 64);
                Write(32, uint.MaxValue);
                return header;
            }

            await stream.WriteAsync(Read(1, 1), stop.Token);
            byte[] bulk = new byte[50];
            await stream.ReadExactlyAsync(bulk, stop.Token);
            if (bulk[3] != 3 || bulk[7] != 1 || bulk[27] != 2 || bulk[48] != 0x0e) return false;

            await stream.WriteAsync(Read(2, 3), stop.Token);
            byte[] unlink = Convert.FromHexString("000000020000000300010001000000000000000000000002000000000000000000000000000000000000000000000000");
            await stream.WriteAsync(unlink, stop.Token);
            byte[] response = new byte[48];
            await stream.ReadExactlyAsync(response, stop.Token);
            await canceled.Task.WaitAsync(stop.Token);
            return response[3] == 4 && response[7] == 3 &&
                BinaryPrimitives.ReadInt32BigEndian(response.AsSpan(20)) == UsbIpRadioTransfer.TransferReset;
        }
        finally
        {
            stop.Cancel();
            try { await server; } catch (OperationCanceledException) { }
        }
    }
}
