using System.Buffers.Binary;

namespace EarHop;

/// <summary>Bluetooth Classic HCI packet framing for the USB/IP radio proxy.</summary>
public static class UsbBluetooth
{
    public const ushort AirPodsPsm = 0x1001;
    public const ushort ClassicSignaling = 0x0001;

    public readonly record struct Acl(ushort Handle, byte Boundary, bool Broadcast, byte[] Data);
    public readonly record struct Signal(byte Code, byte Id, byte[] Body);

    public static Acl? ReadAcl(ReadOnlySpan<byte> packet)
    {
        if (packet.Length < 4 || Read16(packet[2..]) != packet.Length - 4) return null;
        ushort flags = Read16(packet);
        ushort handle = (ushort)(flags & 0x0fff);
        if (handle > 0x0eff) return null;
        return new Acl(handle, (byte)((flags >> 12) & 3), (flags & 0xc000) != 0, packet[4..].ToArray());
    }

    public static IReadOnlyList<Signal>? ReadSignals(ReadOnlySpan<byte> payload)
    {
        if (payload.IsEmpty) return null;
        var commands = new List<Signal>();
        while (!payload.IsEmpty)
        {
            if (payload.Length < 4 || payload[1] == 0) return null;
            int length = Read16(payload[2..]);
            if (length > payload.Length - 4) return null;
            commands.Add(new Signal(payload[0], payload[1], payload.Slice(4, length).ToArray()));
            payload = payload[(4 + length)..];
        }
        return commands;
    }

    public static byte[] OpenAirPodsChannel(ushort localCid, byte id)
    {
        if (localCid < 0x0040) throw new ArgumentOutOfRangeException(nameof(localCid));
        if (id == 0) throw new ArgumentOutOfRangeException(nameof(id));
        byte[] request = [0x02, id, 4, 0, 0, 0, 0, 0];
        Write16(request.AsSpan(4), AirPodsPsm);
        Write16(request.AsSpan(6), localCid);
        return request;
    }

    /// <summary>Fragment one basic-mode L2CAP frame for the controller's negotiated ACL payload limit.</summary>
    public static IEnumerable<byte[]> Fragment(ushort handle, ushort cid, ReadOnlyMemory<byte> payload, ushort limit)
    {
        if (handle > 0x0eff) throw new ArgumentOutOfRangeException(nameof(handle));
        if (cid == 0) throw new ArgumentOutOfRangeException(nameof(cid));
        if (limit < 4) throw new ArgumentOutOfRangeException(nameof(limit));
        if (payload.Length > ushort.MaxValue) throw new ArgumentOutOfRangeException(nameof(payload));
        byte[] frame = new byte[4 + payload.Length];
        Write16(frame, (ushort)payload.Length);
        Write16(frame.AsSpan(2), cid);
        payload.CopyTo(frame.AsMemory(4));
        for (int offset = 0; offset < frame.Length; offset += limit)
        {
            int length = Math.Min(limit, frame.Length - offset);
            byte[] packet = new byte[4 + length];
            Write16(packet, (ushort)(handle | (offset == 0 ? 0 : 0x1000)));
            Write16(packet.AsSpan(2), (ushort)length);
            frame.AsSpan(offset, length).CopyTo(packet.AsSpan(4));
            yield return packet;
        }
    }

    internal static ushort Read16(ReadOnlySpan<byte> data) => BinaryPrimitives.ReadUInt16LittleEndian(data);
    internal static void Write16(Span<byte> data, ushort value) => BinaryPrimitives.WriteUInt16LittleEndian(data, value);
}

/// <summary>Tracks controller completion credits for Windows and the AirPods control channel in submission order.</summary>
public sealed class UsbBluetoothCredits(int capacity)
{
    private readonly Dictionary<ushort, Queue<bool>> outstanding = new();
    public int Available { get; private set; } = capacity > 0 ? capacity : throw new ArgumentOutOfRangeException(nameof(capacity));

    public bool Submit(ushort handle, bool windows)
    {
        if (Available == 0) return false;
        if (!outstanding.TryGetValue(handle, out var queue)) outstanding[handle] = queue = new Queue<bool>();
        queue.Enqueue(windows);
        Available--;
        return true;
    }

    /// <summary>Returns null for a controller report that does not match the submission history.</summary>
    public byte[]? Complete(ReadOnlySpan<byte> packet)
    {
        if (packet.Length < 3 || packet[0] != 0x13 || packet[1] != packet.Length - 2 ||
            packet.Length != 3 + 4 * packet[2]) return null;
        var seen = new HashSet<ushort>();
        for (int offset = 3; offset < packet.Length; offset += 4)
        {
            ushort handle = UsbBluetooth.Read16(packet[offset..]);
            int count = UsbBluetooth.Read16(packet[(offset + 2)..]);
            if (!seen.Add(handle) || count > (outstanding.GetValueOrDefault(handle)?.Count ?? 0)) return null;
        }
        var filtered = new List<byte> { 0x13, 1, 0 };
        for (int offset = 3; offset < packet.Length; offset += 4)
        {
            ushort handle = UsbBluetooth.Read16(packet[offset..]);
            int count = UsbBluetooth.Read16(packet[(offset + 2)..]);
            if (count == 0) continue;
            var queue = outstanding[handle];
            int windows = 0;
            for (int i = 0; i < count; i++) if (queue.Dequeue()) windows++;
            Available += count;
            if (queue.Count == 0) outstanding.Remove(handle);
            if (windows == 0) continue;
            filtered.Add((byte)handle);
            filtered.Add((byte)(handle >> 8));
            filtered.Add((byte)windows);
            filtered.Add((byte)(windows >> 8));
            filtered[2]++;
        }
        if (filtered[2] == 0) return [];
        filtered[1] = (byte)(filtered.Count - 2);
        return filtered.ToArray();
    }

    public void Disconnect(ushort handle)
    {
        if (outstanding.Remove(handle, out var queue)) Available += queue.Count;
    }
}

/// <summary>Reassembles owned L2CAP channels while leaving Windows' ACL fragments untouched.</summary>
public sealed class UsbBluetoothReceive
{
    public readonly record struct Frame(ushort Cid, byte[] Payload);
    public readonly record struct Result(bool ForwardToWindows, Frame? LocalFrame);
    private sealed record Pending(ushort Cid, int Length, MemoryStream Buffer);
    private readonly Dictionary<ushort, Pending> pending = new();
    private readonly HashSet<ushort> discard = new();
    private readonly int maxFrame;
    public bool HasPartial(ushort handle) => pending.ContainsKey(handle);

    public UsbBluetoothReceive(int maxFrame = 2048) =>
        this.maxFrame = maxFrame is > 0 and <= ushort.MaxValue ? maxFrame : throw new ArgumentOutOfRangeException(nameof(maxFrame));

    public Result Route(UsbBluetooth.Acl packet, Func<ushort, ushort, bool> ownsChannel)
    {
        if (packet.Broadcast) return new(true, null);
        if (packet.Boundary == 1)
        {
            if (discard.Contains(packet.Handle)) return new(false, null);
            if (!pending.TryGetValue(packet.Handle, out var assembly)) return new(true, null);
            return Append(packet.Handle, assembly, packet.Data);
        }
        pending.Remove(packet.Handle);
        discard.Remove(packet.Handle);
        if (packet.Boundary is not (0 or 2) || packet.Data.Length < 4) return new(true, null);
        var data = packet.Data.AsSpan();
        ushort cid = UsbBluetooth.Read16(data[2..]);
        if (!ownsChannel(packet.Handle, cid)) return new(true, null);
        int size = UsbBluetooth.Read16(data);
        if (size > maxFrame) { discard.Add(packet.Handle); return new(false, null); }
        return Append(packet.Handle, new Pending(cid, size, new MemoryStream(size)), data[4..]);
    }

    private Result Append(ushort handle, Pending frame, ReadOnlySpan<byte> data)
    {
        if (data.Length > frame.Length - frame.Buffer.Length)
        {
            pending.Remove(handle);
            discard.Add(handle);
            return new(false, null);
        }
        frame.Buffer.Write(data);
        if (frame.Buffer.Length < frame.Length)
        {
            pending[handle] = frame;
            return new(false, null);
        }
        pending.Remove(handle);
        return new(false, new Frame(frame.Cid, frame.Buffer.ToArray()));
    }

    public void Disconnect(ushort handle)
    {
        pending.Remove(handle);
        discard.Remove(handle);
    }
}
