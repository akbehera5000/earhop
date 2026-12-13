using System.Buffers.Binary;

namespace EarHop;

/// <summary>USB/IP transfer headers for a loopback Bluetooth radio export.</summary>
public static class UsbIpRadioTransfer
{
    public const int HeaderSize = 48;
    public const int IsoDescriptorSize = 16;
    public const int MaxTransferSize = 65536;
    public const int MaxIsoPackets = 256;
    public const int TransferReset = -104;
    public const int InvalidTransfer = -22;

    public readonly record struct Header(bool Unlink, uint Sequence, uint Device, byte Endpoint, bool Input,
        uint Flags, int Length, uint StartFrame, int IsoPackets, uint Interval, byte[] Setup, uint UnlinkSequence)
    {
        public int PayloadLength => Input ? 0 : Length;
        public int DescriptorLength => IsoPackets * IsoDescriptorSize;
    }

    public static Header? Read(ReadOnlySpan<byte> header, uint expectedDevice)
    {
        if (header.Length != HeaderSize) return null;
        uint command = U32(header), sequence = U32(header[4..]), device = U32(header[8..]);
        if (device != expectedDevice) return null;
        uint direction = U32(header[12..]), endpoint = U32(header[16..]);
        if (command == 2)
            return endpoint == 0 ? new Header(true, sequence, device, 0, false, 0, 0, 0, 0, 0, [], U32(header[20..])) : null;
        if (command != 1 || direction > 1 || endpoint > 15) return null;
        uint length = U32(header[24..]), packets = U32(header[32..]);
        if (packets == uint.MaxValue) packets = 0;
        if (length > MaxTransferSize || packets > MaxIsoPackets || (endpoint == 0 && packets != 0)) return null;
        return new Header(false, sequence, device, (byte)endpoint, direction == 1, U32(header[20..]), (int)length,
            U32(header[28..]), (int)packets, U32(header[36..]), header[40..48].ToArray(), 0);
    }

    public static byte[] SubmitReply(Header request, int status, int transferred, ReadOnlySpan<byte> data,
        ReadOnlySpan<byte> isoDescriptors = default, uint startFrame = 0, int errors = 0)
    {
        if (request.Unlink || transferred < 0 || transferred > request.Length ||
            data.Length != (request.Input ? transferred : 0) || isoDescriptors.Length != request.DescriptorLength ||
            errors < 0 || errors > request.IsoPackets) throw new ArgumentException("Invalid USB transfer result.");
        byte[] reply = new byte[HeaderSize + data.Length + isoDescriptors.Length];
        Put(reply, 3);
        Put(reply.AsSpan(4), request.Sequence);
        Put(reply.AsSpan(20), unchecked((uint)status));
        Put(reply.AsSpan(24), (uint)transferred);
        Put(reply.AsSpan(28), startFrame);
        Put(reply.AsSpan(32), request.IsoPackets == 0 ? uint.MaxValue : (uint)request.IsoPackets);
        Put(reply.AsSpan(36), (uint)errors);
        data.CopyTo(reply.AsSpan(HeaderSize));
        isoDescriptors.CopyTo(reply.AsSpan(HeaderSize + data.Length));
        return reply;
    }

    public static byte[] UnlinkReply(uint sequence, bool removed)
    {
        byte[] reply = new byte[HeaderSize];
        Put(reply, 4);
        Put(reply.AsSpan(4), sequence);
        Put(reply.AsSpan(20), removed ? unchecked((uint)TransferReset) : 0);
        return reply;
    }

    public static bool ValidIsoRequest(Header request, ReadOnlySpan<byte> descriptors)
    {
        if (descriptors.Length != request.DescriptorLength) return false;
        uint next = 0;
        for (int index = 0; index < descriptors.Length; index += IsoDescriptorSize)
        {
            uint offset = U32(descriptors[index..]);
            uint length = U32(descriptors[(index + 4)..]);
            if (offset < next || offset > request.Length || length > request.Length - offset) return false;
            next = offset + length;
        }
        return true;
    }

    private static uint U32(ReadOnlySpan<byte> bytes) => BinaryPrimitives.ReadUInt32BigEndian(bytes);
    private static void Put(Span<byte> destination, uint value) => BinaryPrimitives.WriteUInt32BigEndian(destination, value);
}
