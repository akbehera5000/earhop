using System.Globalization;
using System.Text;

namespace EarHop;

public readonly record struct EdgeRoute(bool Left, double Height)
{
    public override string ToString() => $"edge:{(Left ? "L" : "R")}:{Height.ToString("0.########", CultureInfo.InvariantCulture)}";

    public static bool TryParse(string? value, out EdgeRoute route)
    {
        route = default;
        if (value is not { Length: >= 8 and <= 63 } || !value.StartsWith("edge:", StringComparison.Ordinal) ||
            value[5] is not ('L' or 'R') || value[6] != ':') return false;
        var number = value.AsSpan(7);
        int dots = 0, digits = 0;
        foreach (char ch in number)
        {
            if (ch is >= '0' and <= '9') digits++;
            else if (ch == '.' && ++dots == 1) continue;
            else return false;
        }
        if (digits == 0 || !double.TryParse(number, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out double height) ||
            !double.IsFinite(height) || height < 0 || height > 1) return false;
        route = new(value[5] == 'L', height);
        return true;
    }
}

public static class PortalProtocol
{
    private static readonly UTF8Encoding Utf8 = new(false, true);
    public const int MaxText = 65536;
    public static bool IsControl(string kind) => kind is "edge-offer" or "edge-ready" or "edge-text" or "edge-cancel";
    public static bool IsFile(ClipItem item) => item.Kind == "file" && item.After.StartsWith("edge:", StringComparison.Ordinal);
    public static bool ValidId(string id) => id.Length == 36 && Guid.TryParseExact(id, "D", out _);

    public static byte[]? EncodeText(EdgeRoute route, string value)
    {
        if (value.Length is 0 or > MaxText || !EdgeRoute.TryParse(route.ToString(), out _)) return null;
        try
        {
            if (Utf8.GetByteCount(value) > MaxText) return null;
            return Utf8.GetBytes(route + "\n" + value);
        }
        catch (EncoderFallbackException) { return null; }
    }

    public static (EdgeRoute Route, string Text)? DecodeText(byte[] data)
    {
        if (data.Length > 65600) return null;
        int split = Array.IndexOf(data, (byte)'\n');
        if (split is < 8 or > 63 || data.Length - split - 1 is < 1 or > MaxText) return null;
        try
        {
            if (EdgeRoute.TryParse(Utf8.GetString(data, 0, split), out var route))
                return (route, Utf8.GetString(data, split + 1, data.Length - split - 1));
        }
        catch (DecoderFallbackException) { }
        return null;
    }

    public static (bool Outgoing, string Id)? DecodeCancel(byte[] data, string self)
    {
        if (data.Length is < 36 or > 64 || data.Any(ch => ch > 127)) return null;
        string value = Encoding.ASCII.GetString(data);
        if (ValidId(value)) return (false, value);
        string prefix = $"in:{self}:";
        return value.StartsWith(prefix, StringComparison.Ordinal) && ValidId(value[prefix.Length..]) ? (true, value[prefix.Length..]) : null;
    }
}

public sealed class PortalPeers
{
    private readonly Dictionary<string, long> presence = new(StringComparer.Ordinal);
    public void Observe(string device, long now) => presence[device] = now;
    public void Clear() => presence.Clear();

    public string[] Eligible(IEnumerable<string> lan, long now)
    {
        var current = lan.ToHashSet(StringComparer.Ordinal);
        foreach (var entry in presence.Where(p => now - p.Value >= 12000 || !current.Contains(p.Key)).ToArray())
            presence.Remove(entry.Key);
        return presence.Keys.Order(StringComparer.Ordinal).ToArray();
    }

    public static string? DropTarget(IReadOnlyList<string> snapshot, int row, IEnumerable<string> current) =>
        row >= 0 && row < snapshot.Count && current.Contains(snapshot[row], StringComparer.Ordinal) ? snapshot[row] : null;
}

public sealed class PortalRate
{
    private long bytes, at;
    public double Speed { get; private set; }
    public void Reset(long now) { at = now; bytes = 0; Speed = 0; }
    public void Sample(long value, long now)
    {
        long ms = now - at;
        if (ms < 450 || value < bytes) return;
        double current = (value - bytes) * 1000.0 / ms;
        Speed = Speed == 0 ? current : 0.7 * Speed + 0.3 * current;
        bytes = value;
        at = now;
    }
}
