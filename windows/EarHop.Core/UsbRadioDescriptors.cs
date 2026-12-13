using System.Buffers.Binary;

namespace EarHop;

/// <summary>The configuration and active alternate settings for a USB Bluetooth controller.</summary>
public sealed class UsbRadioDescriptors
{
    public readonly record struct Interface(byte Number, byte Alternate, byte Class, byte Subclass, byte Protocol);
    public readonly record struct Endpoint(byte Address, byte Type, Interface Interface);
    private readonly Dictionary<(byte Number, byte Alternate), Interface> interfaces = new();
    private readonly List<Endpoint> endpoints = new();

    public byte Configuration { get; private init; }
    public byte[] InterfaceTriples => DefaultInterfaces.SelectMany(i => new[] { i.Class, i.Subclass, i.Protocol }).ToArray();
    public IEnumerable<Interface> DefaultInterfaces => interfaces.Values.Where(i => i.Alternate == 0);
    public bool HasAlternate(byte number, byte alternate) => interfaces.ContainsKey((number, alternate));
    public Endpoint? FindEndpoint(byte address, IReadOnlyDictionary<byte, byte> active)
    {
        foreach (var endpoint in endpoints)
            if (endpoint.Address == address && active.TryGetValue(endpoint.Interface.Number, out byte alt) &&
                alt == endpoint.Interface.Alternate) return endpoint;
        return null;
    }

    public static UsbRadioDescriptors Parse(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length < 9 || bytes[0] != 9 || bytes[1] != 2 || bytes[5] == 0 ||
            BinaryPrimitives.ReadUInt16LittleEndian(bytes[2..]) != bytes.Length)
            throw new InvalidDataException("Invalid USB configuration descriptor.");
        int interfaceCount = bytes[4];
        var table = new UsbRadioDescriptors { Configuration = bytes[5] };
        Interface? current = null;
        int remainingEndpoints = 0;
        for (var descriptors = bytes[9..]; !descriptors.IsEmpty;)
        {
            if (descriptors.Length < 2 || descriptors[0] < 2 || descriptors[0] > descriptors.Length)
                throw new InvalidDataException("Truncated USB descriptor.");
            var descriptor = descriptors[..descriptors[0]];
            descriptors = descriptors[descriptor.Length..];
            if (descriptor[1] == 4)
            {
                if (descriptor.Length < 9 || remainingEndpoints != 0)
                    throw new InvalidDataException("Invalid USB interface descriptor.");
                var entry = new Interface(descriptor[2], descriptor[3], descriptor[5], descriptor[6], descriptor[7]);
                if (!table.interfaces.TryAdd((entry.Number, entry.Alternate), entry))
                    throw new InvalidDataException("Duplicate USB interface setting.");
                remainingEndpoints = descriptor[4];
                current = entry;
            }
            else if (descriptor[1] == 5)
            {
                if (descriptor.Length < 7 || current is not { } entry || remainingEndpoints <= 0)
                    throw new InvalidDataException("Invalid USB endpoint descriptor.");
                byte address = descriptor[2];
                if ((address & 0x70) != 0 || (address & 0x0f) == 0 ||
                    table.endpoints.Any(e => e.Interface == entry && e.Address == address))
                    throw new InvalidDataException("Invalid USB endpoint address.");
                table.endpoints.Add(new Endpoint(address, (byte)(descriptor[3] & 3), entry));
                remainingEndpoints--;
            }
        }
        if (remainingEndpoints != 0 || table.DefaultInterfaces.Count() != interfaceCount ||
            table.interfaces.Values.Any(i => !table.HasAlternate(i.Number, 0)) ||
            !table.DefaultInterfaces.Any(i => i is { Class: 0xe0, Subclass: 1, Protocol: 1 }))
            throw new InvalidDataException("USB configuration does not describe a Bluetooth controller.");
        return table;
    }
}
