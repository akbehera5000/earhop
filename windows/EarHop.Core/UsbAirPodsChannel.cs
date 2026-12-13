using static EarHop.UsbBluetooth;

namespace EarHop;

/// <summary>Basic-mode L2CAP signaling for one AirPods control channel on an existing Classic ACL link.</summary>
public sealed class UsbAirPodsChannel(ushort localCid)
{
    private const ushort DefaultMtu = 672;
    private const byte MinimumMtu = 48;
    private byte connectionId;
    private byte configurationId;
    private byte disconnectionId;
    private bool localConfigured;
    private bool remoteConfigured;
    private string? failure;
    private string? peerConfiguration;
    private Signal? earlyConfiguration;

    public ushort LocalCid { get; } = localCid >= 0x0040 ? localCid : throw new ArgumentOutOfRangeException(nameof(localCid));
    public ushort RemoteCid { get; private set; }
    public ushort RemoteMtu { get; private set; } = DefaultMtu;
    public bool Closed { get; private set; }
    public bool Ready => !Closed && disconnectionId == 0 && localConfigured && remoteConfigured;
    internal string Stage => failure ?? (Closed ? "closed" : Ready ? "open" : RemoteCid == 0 ? "connection pending"
        : $"configuring (host {localConfigured}, AirPods {remoteConfigured}, peer {peerConfiguration ?? "none"})");

    public byte[] Open(byte id)
    {
        if (connectionId != 0 || Closed) throw new InvalidOperationException();
        var packet = OpenAirPodsChannel(LocalCid, id);
        connectionId = id;
        return packet;
    }

    public byte[]? Close(byte id)
    {
        if (id == 0) throw new ArgumentOutOfRangeException(nameof(id));
        if (Closed || RemoteCid == 0 || disconnectionId != 0) return null;
        disconnectionId = id;
        return Reply(0x06, id, RemoteCid, LocalCid);
    }

    // The multiplexer reserves signaling IDs for every outbound request and routes
    // unhandled commands back to Windows. A null reply consumes a handled command.
    public bool Handle(Signal signal, Func<byte> nextId, out byte[]? reply)
    {
        reply = null;
        if (Closed || connectionId == 0) return false;
        var body = signal.Body.AsSpan();
        switch (signal.Code)
        {
            case 0x01 when body.Length >= 2 &&
                           (RemoteCid == 0 && signal.Id == connectionId ||
                            !localConfigured && configurationId != 0 && signal.Id == configurationId ||
                            disconnectionId != 0 && signal.Id == disconnectionId):
                failure = $"command rejected ({Read16(body):x4})";
                Closed = true;
                return true;
            case 0x03 when RemoteCid == 0 && signal.Id == connectionId && body.Length == 8 &&
                           Read16(body[2..]) == LocalCid:
                ushort result = Read16(body[4..]);
                if (result == 1) return true;
                if (result != 0 || Read16(body) < 0x0040)
                {
                    failure = $"connection refused ({result:x4})";
                    Closed = true;
                    return true;
                }
                RemoteCid = Read16(body);
                configurationId = nextId();
                reply = Reply(0x04, configurationId, RemoteCid, 0, 0x0201, 1691);
                if (earlyConfiguration is { } early)
                {
                    reply = [.. reply, .. ConfigurePeer(early.Id, early.Body.AsSpan(2))];
                    earlyConfiguration = null;
                }
                return true;
            case 0x04 when body.Length >= 4 && Read16(body) == LocalCid:
                if (RemoteCid == 0) earlyConfiguration = signal;
                else reply = ConfigurePeer(signal.Id, body[2..]);
                return true;
            case 0x05 when configurationId != 0 && signal.Id == configurationId &&
                           body.Length >= 6 && Read16(body) == LocalCid:
                ushort configurationResult = Read16(body[4..]);
                if (configurationResult == 4) return true;
                localConfigured = Read16(body[2..]) == 0 && configurationResult == 0;
                if (!localConfigured)
                {
                    failure = $"configuration refused ({configurationResult:x4}, flags {Read16(body[2..]):x4})";
                    reply = Close(nextId());
                }
                return true;
            case 0x06 when RemoteCid != 0 && body.Length == 4 &&
                           Read16(body) == LocalCid && Read16(body[2..]) == RemoteCid:
                reply = Reply(0x07, signal.Id, LocalCid, RemoteCid);
                failure = "closed by AirPods";
                Closed = true;
                return true;
            case 0x07 when disconnectionId != 0 && signal.Id == disconnectionId && body.Length == 4 &&
                           Read16(body) == RemoteCid && Read16(body[2..]) == LocalCid:
                Closed = true;
                return true;
            default:
                return false;
        }
    }

    private byte[] ConfigurePeer(byte id, ReadOnlySpan<byte> parameters)
    {
        ushort flags = Read16(parameters);
        peerConfiguration = $"flags {flags:x4}";
        if (flags != 0) return Reply(0x05, id, RemoteCid, 0, 2);
        ushort mtu = DefaultMtu;
        bool peerRequiresEnhancedMode = false;
        var unknown = new List<byte>();
        for (var options = parameters[2..]; !options.IsEmpty;)
        {
            if (options.Length < 2 || options[1] > options.Length - 2)
                return Reply(0x05, id, RemoteCid, 0, 2);
            var option = options[..(2 + options[1])];
            options = options[option.Length..];
            if ((option[0] & 0x7f) == 1 && option.Length == 4)
                mtu = Read16(option[2..]);
            else if ((option[0] & 0x7f) == 4 && option.Length == 11)
                peerRequiresEnhancedMode = option[2] != 0;
            // The peer's flush timeout does not change Basic Mode framing.
            else if ((option[0] & 0x80) == 0 && !(option[0] == 2 && option.Length == 4))
                unknown.AddRange(option.ToArray());
        }
        if (unknown.Count != 0)
        {
            peerConfiguration = $"unrecognized option {unknown[0]:x2}";
            return ConfigReply(id, 3, unknown.ToArray());
        }
        if (peerRequiresEnhancedMode)
        {
            peerConfiguration = "enhanced mode requested";
            return ConfigReply(id, 1, [4, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        }
        if (mtu < MinimumMtu) return ConfigReply(id, 1, [1, 2, MinimumMtu, 0]);
        RemoteMtu = mtu;
        remoteConfigured = true;
        return Reply(0x05, id, RemoteCid, 0, 0);
    }

    private byte[] ConfigReply(byte id, ushort result, byte[] options)
    {
        byte[] packet = [.. Reply(0x05, id, RemoteCid, 0, result), .. options];
        Write16(packet.AsSpan(2), (ushort)(packet.Length - 4));
        return packet;
    }

    private static byte[] Reply(byte code, byte id, params ushort[] words)
    {
        byte[] packet = new byte[4 + words.Length * 2];
        packet[0] = code;
        packet[1] = id;
        Write16(packet.AsSpan(2), (ushort)(packet.Length - 4));
        for (int i = 0; i < words.Length; i++) Write16(packet.AsSpan(4 + i * 2), words[i]);
        return packet;
    }
}
