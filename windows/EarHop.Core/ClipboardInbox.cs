namespace EarHop;

/// <summary>Orders text and images together across transports. Record an incoming item only after it was applied.</summary>
public sealed class ClipboardInbox
{
    public enum Decision { Apply, Repeat, Stale }

    private readonly Dictionary<(string Device, string Id), long> applied = new();
    private readonly Dictionary<string, (long Stamp, long At)> latestFrom = new();
    private long lastWrite = long.MinValue;
    private string lastWriteId = "";
    public string LastIncomingId { get; private set; } = "";

    public void LocalCopy(long stamp, string id = "")
    {
        lastWrite = Math.Max(lastWrite, stamp);
        lastWriteId = id;
    }

    public Decision Check(ClipItem item, long? offset, long now)
    {
        foreach (var key in applied.Where(entry => now - entry.Value >= ClipCodec.MaxAgeMs).Select(entry => entry.Key).ToArray())
            applied.Remove(key);
        foreach (var key in latestFrom.Where(entry => now - entry.Value.At >= ClipCodec.MaxAgeMs).Select(entry => entry.Key).ToArray())
            latestFrom.Remove(key);
        if (applied.ContainsKey((item.Dev, item.Id))) return Decision.Repeat;
        if (latestFrom.TryGetValue(item.Dev, out var previous) && item.Ts <= previous.Stamp) return Decision.Stale;
        bool followsLocal = lastWriteId.Length != 0 && item.After == lastWriteId;
        return followsLocal || LocalTime(item, offset, now) >= lastWrite ? Decision.Apply : Decision.Stale;
    }

    public void DidApply(ClipItem item, long? offset, long now)
    {
        if (applied.Count >= 512) applied.Remove(applied.MinBy(entry => entry.Value).Key);
        applied[(item.Dev, item.Id)] = now;
        latestFrom[item.Dev] = (item.Ts, now);
        LocalCopy(LocalTime(item, offset, now), item.Id);
        LastIncomingId = item.Id;
    }

    private static long LocalTime(ClipItem item, long? offset, long now) => Math.Min(now, item.Ts - (offset ?? 0));
}
