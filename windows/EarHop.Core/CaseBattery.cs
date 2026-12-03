namespace EarHop;

public sealed record CaseBattery(int Level, long MeasuredAt, bool Exact)
{
    public bool NewerThan(CaseBattery? old) => old is null ||
        (MeasuredAt > old.MeasuredAt || MeasuredAt == old.MeasuredAt && Exact && !old.Exact) &&
        (Exact || !old.Exact || Math.Abs(old.Level - Level) >= 10);

    public string Encode() => FormattableString.Invariant($"{Level},{MeasuredAt},{(Exact ? 1 : 0)}");

    public static CaseBattery? Decode(string text, long now)
    {
        var fields = text.Split(',');
        if (fields.Length != 3 || !int.TryParse(fields[0], out int level) || level is < 0 or > 100 ||
            !long.TryParse(fields[1], out long at) || at <= 0 || at > now + 60_000 ||
            fields[2] is not ("0" or "1")) return null;
        return new CaseBattery(level, at, fields[2] == "1");
    }
}
