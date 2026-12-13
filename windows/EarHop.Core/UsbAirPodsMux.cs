using System.Buffers.Binary;
using static EarHop.UsbBluetooth;

namespace EarHop;

/// <summary>Shares a Classic ACL link with the Windows host while maintaining a private L2CAP channel.</summary>
public sealed class UsbAirPodsMux
{
    private readonly UsbBluetoothReceive incoming = new(ushort.MaxValue);
    private readonly UsbBluetoothReceive outgoing = new(ushort.MaxValue);
    private readonly HashSet<ushort> windowsCids = [];
    private readonly HashSet<byte> windowsIds = [];
    private readonly HashSet<byte> localIds = [];
    private readonly Queue<bool> credits = new();
    private readonly Queue<byte[]> localPackets = new();
    private ushort? link;
    private ushort packetLimit;
    private ulong target;
    private bool encrypted, hostFlowControl, localOutstanding;
    private int windowsFragmentRemaining;
    private int classicConnections;
    private byte? connectionError;
    private byte? disconnectReason;
    private int connectionAttempts;
    private int targetConnections, encryptedTargetConnections;
    private string lastChannelStage = "idle";
    private UsbAirPodsChannel? channel;

    public bool Ready => channel?.Ready == true;
    public bool Connected => encrypted && link.HasValue;
    public bool CanOpen => encrypted && link is ushort handle && packetLimit != 0 &&
        !hostFlowControl && channel == null && !incoming.HasPartial(handle);
    public string Stage => $"ACL link {link.HasValue}, encrypted {encrypted}, buffer length {packetLimit}, " +
        $"host flow control {hostFlowControl}, Classic attempts {connectionAttempts}, " +
        $"connections {classicConnections}, target {targetConnections}, encrypted target {encryptedTargetConnections}, " +
        $"last connection status {connectionError?.ToString("x2") ?? "-"}, disconnect {disconnectReason?.ToString("x2") ?? "-"}, " +
        $"L2CAP {channel?.Stage ?? lastChannelStage}";
    public event Action<byte[]>? Received;
    public event Action? Changed;

    // The caller serializes all methods and callbacks.
    public void Select(ulong address)
    {
        if (address == 0 || address >> 48 != 0 || target != 0) throw new ArgumentOutOfRangeException(nameof(address));
        target = address;
    }

    public void Open()
    {
        if (!CanOpen) return;
        ushort cid = 0x7f40;
        while (cid <= 0x7fff && windowsCids.Contains(cid)) cid++;
        if (cid > 0x7fff) throw new IOException("No free AirPods L2CAP channel identifier.");
        channel = new UsbAirPodsChannel(cid);
        Queue(ClassicSignaling, channel.Open(AllocateId()));
    }

    public bool Send(byte[] message)
    {
        if (channel is not { Ready: true } active || message.Length > active.RemoteMtu ||
            message.Length + 4 > packetLimit || localPackets.Count >= 32) return false;
        Queue(active.RemoteCid, message);
        return true;
    }

    public void Close()
    {
        if (channel is not { Ready: true } active) return;
        var packet = active.Close(AllocateId());
        if (packet != null) Queue(ClassicSignaling, packet);
    }

    public byte[]? TakeLocal()
    {
        if (!link.HasValue || localOutstanding || windowsFragmentRemaining != 0 ||
            !localPackets.TryDequeue(out var packet)) return null;
        localOutstanding = true;
        credits.Enqueue(false);
        return packet;
    }

    public void HostCommand(ReadOnlySpan<byte> packet)
    {
        if (packet is [0x05, 0x04, 13, ..] && packet.Length == 16) connectionAttempts++;
        if (packet is [0x31, 0x0c, 1, var mode])
        {
            hostFlowControl = (mode & 1) != 0;
            if (hostFlowControl && channel != null)
                throw new IOException("Host flow control changed while the direct AirPods channel was active.");
        }
    }

    // Report one fewer Classic TX buffer to Windows. The remaining slot is EarHop's.
    public byte[] Event(byte[] packet)
    {
        if (packet.Length < 2 || packet[1] == packet.Length - 2) return RouteEvent(packet);
        var lengths = new List<(int Offset, int Length)>();
        int offset = 0;
        while (offset < packet.Length)
        {
            if (packet.Length - offset < 2 || packet[offset + 1] > packet.Length - offset - 2) return packet;
            int length = packet[offset + 1] + 2;
            lengths.Add((offset, length));
            offset += length;
        }
        using var forwarded = new MemoryStream(packet.Length);
        foreach (var part in lengths)
            forwarded.Write(RouteEvent(packet.AsSpan(part.Offset, part.Length).ToArray()));
        return forwarded.ToArray();
    }

    private byte[] RouteEvent(byte[] packet)
    {
        if (packet.Length < 2 || packet[1] != packet.Length - 2) return packet;
        if (packet is [0x0e, 11, _, 0x05, 0x10, 0, ..])
        {
            ushort length = Read16(packet.AsSpan(6));
            ushort count = Read16(packet.AsSpan(9));
            if (length >= 48 && count >= 2)
            {
                packetLimit = length;
                var reserved = (byte[])packet.Clone();
                Write16(reserved.AsSpan(9), (ushort)(count - 1));
                return reserved;
            }
        }
        else if (packet is [0x0e, _, _, 0x03, 0x0c, 0, ..]) // Reset completed
        {
            ResetLink();
            packetLimit = 0;
            hostFlowControl = false;
        }
        else if (packet is [0x03, 11, 0, _, _, _, _, _, _, _, _, 1, var encryption])
        {
            classicConnections++;
            if (target != 0 && ReadAddress(packet.AsSpan(5, 6)) == target)
            {
                ResetLink();
                targetConnections++;
                link = Read16(packet.AsSpan(3));
                encrypted = encryption != 0;
                if (encrypted) encryptedTargetConnections++;
                Changed?.Invoke();
            }
        }
        else if (packet is [0x03, 11, var status, ..]) connectionError = status;
        else if (link is ushort handle)
        {
            if (packet is [0x05, 4, 0, _, _, var reason] && Read16(packet.AsSpan(3)) == handle)
            {
                disconnectReason = reason;
                ResetLink();
            }
            else if (packet[0] is 0x08 or 0x59 && packet.Length >= 6 && packet[2] == 0 && Read16(packet.AsSpan(3)) == handle)
            {
                if (!encrypted && packet[5] != 0) encryptedTargetConnections++;
                encrypted = packet[5] != 0;
                if (!encrypted && channel != null) throw new IOException("The AirPods Bluetooth link lost encryption.");
                else Changed?.Invoke();
            }
            else if (packet[0] == 0x13)
                return Completed(packet, handle);
        }
        return packet;
    }

    public bool WindowsAcl(byte[] bytes)
    {
        var packets = SplitAcl(bytes);
        bool tracked = false;
        foreach (var packet in packets) tracked |= TrackWindowsAcl(packet);
        return tracked;
    }

    private bool TrackWindowsAcl(byte[] bytes)
    {
        if (ReadAcl(bytes) is not { } packet || packet.Handle != link) return false;
        credits.Enqueue(true);
        if (!packet.Broadcast)
        {
            if (packet.Boundary == 1)
                windowsFragmentRemaining = Math.Max(0, windowsFragmentRemaining - packet.Data.Length);
            else
                windowsFragmentRemaining = packet.Data.Length < 4 ? 0 : Math.Max(0, 4 + Read16(packet.Data) - packet.Data.Length);
        }
        var result = outgoing.Route(packet, (_, cid) => cid == ClassicSignaling);
        if (result.LocalFrame is not { } frame || ReadSignals(frame.Payload) is not { } signals) return true;
        foreach (var signal in signals)
        {
            if (IsRequest(signal.Code))
            {
                if (localIds.Contains(signal.Id)) throw new IOException("Windows reused an in-flight AirPods signaling identifier.");
                windowsIds.Add(signal.Id);
            }
            if (LocalWindowsCid(signal) is ushort cid)
            {
                if (channel?.LocalCid == cid) throw new IOException("Windows reused the AirPods L2CAP channel identifier.");
                windowsCids.Add(cid);
            }
        }
        return true;
    }

    public IReadOnlyList<byte[]> RadioAcl(byte[] bytes, int fragmentLimit)
    {
        var packets = SplitAcl(bytes);
        if (packets.Count == 1) return RouteAcl(packets[0], fragmentLimit);
        var forwarded = new List<byte[]>();
        foreach (var packet in packets) forwarded.AddRange(RouteAcl(packet, fragmentLimit));
        return forwarded;
    }

    private static IReadOnlyList<byte[]> SplitAcl(byte[] bytes)
    {
        if (bytes.Length < 4 || Read16(bytes.AsSpan(2)) == bytes.Length - 4) return [bytes];
        var packets = new List<byte[]>();
        int offset = 0;
        while (offset < bytes.Length)
        {
            if (bytes.Length - offset < 4) return [bytes];
            int length = 4 + Read16(bytes.AsSpan(offset + 2));
            if (length > bytes.Length - offset) return [bytes];
            packets.Add(bytes.AsSpan(offset, length).ToArray());
            offset += length;
        }
        return packets;
    }

    private IReadOnlyList<byte[]> RouteAcl(byte[] bytes, int fragmentLimit)
    {
        if (ReadAcl(bytes) is not { } packet || packet.Handle != link) return [bytes];
        var result = incoming.Route(packet, (_, cid) => cid == ClassicSignaling || cid == channel?.LocalCid);
        if (result.ForwardToWindows) return [bytes];
        if (result.LocalFrame is not { } frame) return channel == null ? [bytes] : [];
        if (frame.Cid != ClassicSignaling)
        {
            if (Ready) Received?.Invoke(frame.Payload);
            return [];
        }
        var signals = ReadSignals(frame.Payload);
        if (signals == null) return channel == null ? [bytes] : ToWindows(packet.Handle, frame.Payload, fragmentLimit);
        bool wasReady = Ready;
        using var windows = new MemoryStream();
        foreach (var signal in signals)
        {
            bool pending = IsPending(signal);
            if (channel?.Handle(signal, AllocateId, out byte[]? reply) == true)
            {
                if (!IsRequest(signal.Code) && !pending) localIds.Remove(signal.Id);
                if (reply != null) Queue(ClassicSignaling, reply);
                continue;
            }
            if (!IsRequest(signal.Code) && !pending) windowsIds.Remove(signal.Id);
            byte[] header = [signal.Code, signal.Id, 0, 0];
            Write16(header.AsSpan(2), (ushort)signal.Body.Length);
            windows.Write(header);
            windows.Write(signal.Body);
        }
        if (wasReady != Ready || channel?.Closed == true) Changed?.Invoke();
        if (channel == null) return [bytes];
        return windows.Length == 0 ? [] : ToWindows(packet.Handle, windows.ToArray(), fragmentLimit);
    }

    private static byte[][] ToWindows(ushort handle, byte[] message, int fragmentLimit)
    {
        var packets = Fragment(handle, ClassicSignaling, message, (ushort)Math.Clamp(fragmentLimit, 4, ushort.MaxValue)).ToArray();
        // Controller-to-host start fragments use the BR/EDR start flag, unlike host-to-controller non-flushable starts.
        packets[0][1] |= 0x20;
        return packets;
    }

    private byte[] Completed(byte[] report, ushort handle)
    {
        if (report.Length < 3 || report.Length != 3 + 4 * report[2]) return report;
        var output = new List<byte> { 0x13, 1, 0 };
        for (int offset = 3; offset < report.Length; offset += 4)
        {
            ushort completedHandle = Read16(report.AsSpan(offset));
            ushort count = Read16(report.AsSpan(offset + 2));
            if (completedHandle == handle)
            {
                if (count > credits.Count && localOutstanding)
                    throw new IOException("Bluetooth completion credits did not match the transmitted ACL packets.");
                int tracked = Math.Min(count, credits.Count);
                for (int i = 0; i < tracked; i++)
                    if (!credits.Dequeue()) { count--; localOutstanding = false; }
            }
            if (count == 0) continue;
            output.AddRange([(byte)completedHandle, (byte)(completedHandle >> 8), (byte)count, (byte)(count >> 8)]);
            output[2]++;
        }
        output[1] = (byte)(output.Count - 2);
        return output[2] == 0 ? [] : output.ToArray();
    }

    private byte AllocateId()
    {
        for (int id = 255; id > 0; id--)
            if (!windowsIds.Contains((byte)id) && localIds.Add((byte)id)) return (byte)id;
        throw new IOException("No free AirPods L2CAP signaling identifier.");
    }

    private void Queue(ushort cid, byte[] message)
    {
        if (link is not ushort handle || message.Length + 4 > packetLimit || localPackets.Count >= 64)
            throw new IOException("The Bluetooth channel could not queue the outgoing L2CAP message.");
        foreach (var packet in Fragment(handle, cid, message, packetLimit)) localPackets.Enqueue(packet);
    }

    private void ResetLink()
    {
        bool changed = link.HasValue;
        if (link is ushort handle) { incoming.Disconnect(handle); outgoing.Disconnect(handle); }
        link = null;
        encrypted = false;
        localOutstanding = false;
        windowsFragmentRemaining = 0;
        if (channel != null) lastChannelStage = channel.Stage;
        channel = null;
        windowsCids.Clear();
        windowsIds.Clear();
        localIds.Clear();
        credits.Clear();
        localPackets.Clear();
        if (changed) Changed?.Invoke();
    }

    private static bool IsRequest(byte code) => code is 2 or 4 or 6 or 8 or 10 or 12 or 14 or 16 or 18 or 20 or 22 or 23 or 25;
    private static bool IsPending(Signal signal) =>
        signal is { Code: 3, Body.Length: 8 } && Read16(signal.Body.AsSpan(4)) == 1 ||
        signal is { Code: 5, Body.Length: >= 6 } && Read16(signal.Body.AsSpan(4)) == 4;
    private static ushort? LocalWindowsCid(Signal signal) => signal switch
    {
        { Code: 2, Body.Length: 4 } => Read16(signal.Body.AsSpan(2)),
        { Code: 3, Body.Length: 8 } => Read16(signal.Body),
        _ => null
    };

    private static ulong ReadAddress(ReadOnlySpan<byte> bytes) =>
        BinaryPrimitives.ReadUInt32LittleEndian(bytes) | ((ulong)Read16(bytes[4..]) << 32);
}
