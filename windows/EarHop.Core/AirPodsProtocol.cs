namespace EarHop;

public enum AirPodsMode : byte { Off = 1, Cancellation, Transparency, Adaptive }
public sealed record AirPodsCharge(int Level, bool Charging);
public sealed record AirPodsBattery(AirPodsCharge? Left, AirPodsCharge? Right, AirPodsCharge? Case)
{
    public string Encode() => FormattableString.Invariant(
        $"{Left?.Level ?? -1},{Right?.Level ?? -1},{Case?.Level ?? -1},{Flag(Left)},{Flag(Right)},{Flag(Case)}");

    public string Display() => string.Join(", ", new[] { Part("Left", Left), Part("Right", Right), Part("Case", Case) }
        .OfType<string>());

    private static int Flag(AirPodsCharge? part) => part?.Charging == true ? 1 : 0;
    private static string? Part(string name, AirPodsCharge? part) =>
        part == null ? null : $"{name} {part.Level}%{(part.Charging ? " charging" : "")}";
}
public enum AirPodsSetting : byte
{
    MicSide = 0x01, EarDetection = 0x0A, ListeningMode = 0x0D, PressSpeed = 0x17, HoldDuration = 0x18,
    StemModes = 0x1A, OneBudAnc = 0x1B, ToneVolume = 0x1F, PersonalizedVolume = 0x26,
    ConversationAwareness = 0x28, HearingAid = 0x2C, HearingAssist = 0x33, AllowOff = 0x34
}

public static class AirPodsProtocol
{
    public static byte[] Handshake() => [0, 0, 4, 0, 1, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    public static byte[] Features() => [4, 0, 4, 0, 0x4d, 0, 0xff, 0, 0, 0, 0, 0, 0, 0];
    public static byte[] Notifications() => [4, 0, 4, 0, 0x0f, 0, 0xff, 0xff, 0xff, 0xff];
    public static byte[] MicrophoneStream(bool enabled) => enabled
        ? [4, 0, 4, 0, 0x58, 0, 0, 0, 9, 0, 0, 1, 0x82, 0, 0, 0, 4, 0x96, 0]
        : [4, 0, 4, 0, 0x58, 0, 0, 0, 2, 0, 3, 1];
    public static bool IsMicrophonePacket(ReadOnlySpan<byte> packet) =>
        packet.Length >= 27 && IsReport(packet, 0x58) && packet[6] == 1 && packet[7] == 0;
    public static AirPodsBattery? Battery(ReadOnlySpan<byte> packet)
    {
        if (!IsReport(packet, 0x04)) return null;
        int count = packet[6];
        if (count == 0 || packet.Length < 7 + count * 5) return null;
        AirPodsCharge? left = null, right = null, @case = null;
        for (int i = 0; i < count; i++)
        {
            int at = 7 + i * 5;
            int level = packet[at + 2], state = packet[at + 3];
            var charge = level <= 100 && state is 1 or 2 or 5 ? new AirPodsCharge(level, state is 1 or 5) : null;
            switch (packet[at])
            {
                case 4: left = charge; break;
                case 2: right = charge; break;
                case 8: @case = charge; break;
            }
        }
        return new AirPodsBattery(left, right, @case);
    }

    public static Ear? Wear(ReadOnlySpan<byte> packet)
    {
        if (!IsReport(packet, 0x06) || packet[6] > 2 || packet[7] > 2) return null;
        return (packet[6], packet[7]) switch
        {
            (0, 0) => Ear.Both,
            (0, _) or (_, 0) => Ear.One,
            _ => Ear.None
        };
    }

    public static AirPodsMode? Mode(ReadOnlySpan<byte> packet) =>
        IsReport(packet, 0x09) && packet[6] == 0x0D && packet[7] is >= 1 and <= 4
            ? (AirPodsMode)packet[7] : null;

    public static (AirPodsSetting Id, byte Value, byte Extra)? Setting(ReadOnlySpan<byte> packet) =>
        IsReport(packet, 0x09) && Enum.IsDefined((AirPodsSetting)packet[6])
            ? ((AirPodsSetting)packet[6], packet[7], packet.Length > 8 ? packet[8] : (byte)0) : null;

    public static byte Boolean(bool enabled) => enabled ? (byte)1 : (byte)2;

    public static int? ConversationLevel(ReadOnlySpan<byte> packet) =>
        IsReport(packet, 0x4B) && packet.Length >= 10 && packet[9] is >= 1 and <= 9 ? packet[9] : null;

    public static bool MediaAssistRecord(ReadOnlySpan<byte> packet) =>
        packet.Length == 140 && IsReport(packet, 0x53) && packet[6] == 0x84
        && packet[7] == 0 && packet[8] == 2 && packet[9] <= 2 && packet[10] <= 2 && packet[11] <= 2;

    public static bool ValidStemModes(int bits) =>
        bits is >= 0 and <= 15 && System.Numerics.BitOperations.PopCount((uint)bits) >= 2;

    public static byte[] Command(AirPodsSetting id, byte value, byte extra = 0) =>
        [4, 0, 4, 0, 9, 0, (byte)id, value, id == AirPodsSetting.ToneVolume ? (byte)0x50 : extra, 0, 0];

    private static bool IsReport(ReadOnlySpan<byte> packet, byte opcode) =>
        packet.Length >= 8 && packet[0] == 4 && packet[1] == 0 && packet[2] == 4 && packet[3] == 0
        && packet[4] == opcode && packet[5] == 0;
}
