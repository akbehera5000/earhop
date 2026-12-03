using System.Globalization;

namespace EarHop;

/// <summary>A user choice independent of the pair Automatic currently detects.</summary>
public sealed record EarbudSelection(string Choice, long Stamp)
{
    public const string Kind = "earbuds-selection";
    public static bool Valid(string choice) => choice is "auto" or "buds" or "airpods";
    public string Encode() => $"{Choice},{Stamp.ToString(CultureInfo.InvariantCulture)}";
    public bool NewerThan(EarbudSelection? other) => other is null || Stamp > other.Stamp ||
        (Stamp == other.Stamp && string.CompareOrdinal(Choice, other.Choice) > 0);

    public static EarbudSelection? Decode(string text, long now)
    {
        var parts = text.Split(',', 3);
        if (parts.Length != 2 || !Valid(parts[0]) || !long.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out var stamp) ||
            stamp <= 0 || stamp > now + 60_000) return null;
        return new(parts[0], stamp);
    }
}
