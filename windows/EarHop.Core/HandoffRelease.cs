namespace EarHop;

public static class HandoffRelease
{
    public const string AirPods = "airpods-release";
    public const string Buds = "buds-release";

    public static Status? Decode(ClipItem item, string self, string secret, long nowMs, long senderOffset)
    {
        string? profile = item.Kind switch
        {
            AirPods when item.To.Length == 0 => "airpods",
            Buds when item.To == self => "buds",
            _ => null,
        };
        if (profile == null || Proto.Decode(item.Data, secret, nowMs) is not { V: 4, Owner: false } status ||
            status.Dev != item.Dev || status.Prof != profile || status.Dev == self ||
            status.Ts <= 0 || status.Ts < nowMs + senderOffset - 5000 || status.Ts > nowMs + senderOffset + 5000) return null;
        return status;
    }
}
