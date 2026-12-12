namespace EarHop;

/// <summary>Galaxy Buds serial protocol (port of BudsProtocol in BudsWear.swift): framing, wear status, battery and the
/// controls EarHop uses. Byte positions follow the open source omarchy-galaxy-buds-pro project (MIT licensed), which
/// documents them per model. Frame: 0xFD, 2 length bytes (low 10 bits = id + payload + crc), id, payload, 2 crc bytes
/// (CRC16 XModem, little endian), 0xDD.</summary>
public static class BudsProtocol
{
    public const int IdStatus = 0x60, IdExtended = 0x61, IdAck = 66, IdNoiseUpdate = 119, IdNoise = 120, IdEqualizer = 134, IdLockTouchpad = 144;
    public const int IdHoldActions = 0x92, IdEdgeVolume = 0x95, IdFit = 0x9D, IdFitResult = 0x9E;
    public static readonly string[] HoldActions = { "Other action", "Voice assistant", "Noise controls", "Volume", "Spotify" };
    public const int IdAmbientLevel = 0x84, IdOneEarNoise = 0x6F;
    public static readonly string[] AmbientLevels = { "Low", "Medium", "High", "Extra high" };
    public const int IdVoiceDetect = 0x7A, IdVoiceDuration = 0x7B;
    public static readonly int[] VoiceSeconds = { 5, 10, 15 };
    public static readonly string[] NoiseModes = { "off", "anc", "ambient" };
    public static readonly string[] EqPresets = { "off", "bass", "soft", "dynamic", "clear", "treble" };
    public const int MaxSize = 600;

    public readonly record struct Msg(int Id, byte[] Payload, bool Verified = false)
    {
        public bool ReportsPlacement => Id == IdStatus && Payload.Length > 6 || Id == IdExtended && Payload.Length > 12;

        private bool Buds2ProStatus => Verified && Id == IdExtended && Payload.Length > 17 &&
            ((Payload[14] | (Payload[15] << 8)) is >= 325 and <= 328 ||
             (Payload[16] | (Payload[17] << 8)) is >= 325 and <= 328);

        public bool ReportsVoiceDetect => Buds2ProStatus && Payload.Length > 27;
        public bool? ExtraHighAmbient => !Buds2ProStatus ? null : Payload[0] < 13 ? false :
            Payload.Length > 45 && Payload[45] <= 1 ? Payload[45] == 1 : null;
        public int? AmbientLevel => Buds2ProStatus && Payload.Length > 23 && Payload[23] <= (ExtraHighAmbient == true ? 3 : 2) ? Payload[23] : null;
        public int? OneEarNoise => Buds2ProStatus && Payload.Length > 28 && Payload[28] <= 1 ? Payload[28] : null;

        public int? HoldActions => Buds2ProStatus ? Payload[11] : null;
        public int? EdgeVolume => Buds2ProStatus && Payload.Length > 32 && Payload[32] <= 1 ? Payload[32] : null;

        public string? FitResult()
        {
            if (!Verified || Id != IdFitResult || Payload.Length < 2 || Payload[0] > 2 || Payload[1] > 2) return null;
            string[] results = { "Adjust fit", "Good fit", "Couldn’t measure" };
            return $"Left: {results[Payload[0]]} · Right: {results[Payload[1]]}";
        }

        public bool Confirms(int setting, int value) => Verified && (Id switch
        {
            IdAck when setting == IdHoldActions && Payload.Length >= 3 && Payload[0] == setting &&
                Payload[1] <= 15 && Payload[2] <= 15 => (Payload[1] << 4) | Payload[2],
            IdAck when setting != IdHoldActions && (setting != IdLockTouchpad || value < 2) && Payload.Length >= 2 && Payload[0] == setting => Payload[1],
            IdNoiseUpdate when setting == IdNoise && Payload.Length > 0 => Payload[0],
            IdExtended when Payload.Length > 12 => setting switch
            {
                IdNoise => Payload[12],
                IdEqualizer => Payload[9],
                IdLockTouchpad => value >= 2 ? 2 + (Payload[10] & 1) : Payload[10] >> 7,
                IdHoldActions => HoldActions ?? -1,
                IdEdgeVolume => EdgeVolume ?? -1,
                IdAmbientLevel => AmbientLevel ?? -1,
                IdOneEarNoise => OneEarNoise ?? -1,
                IdVoiceDetect when ReportsVoiceDetect => Payload[26],
                IdVoiceDuration when ReportsVoiceDetect => Payload[27],
                _ => -1,
            },
            _ => -1,
        }) == value;
    }

    public sealed record State
    {
        public int Revision { get; init; } = -1;
        public int BattL { get; init; } = -1;
        public int BattR { get; init; } = -1;
        public int BattCase { get; init; } = -1;
        public bool CaseLive { get; init; }
        public DateTime BatteryAt { get; init; }
        public long? BatteryAge(DateTime now)
        {
            var age = (long)(now - BatteryAt).TotalMilliseconds;
            return BatteryAt != default && age is >= 0 and < 600_000 ? age : null;
        }
        public string PlaceL { get; init; } = "unknown";
        public string PlaceR { get; init; } = "unknown";
        public bool ChargeL { get; init; }
        public bool ChargeR { get; init; }
        public bool ChargeCase { get; init; }
        public string Noise { get; init; } = "unknown";
        public string Eq { get; init; } = "unknown";
        public bool? TouchOn { get; init; }
        public int? HoldActions { get; init; }
        public bool? EdgeVolume { get; init; }
        public int? AmbientLevel { get; init; }
        public bool ExtraHighAmbient { get; init; }
        public bool? OneEarNoise { get; init; }
        public bool? VoiceDetect { get; init; }
        public int? VoiceDuration { get; init; }
        public bool Tap { get; init; }
        public bool Double { get; init; }
        public bool Triple { get; init; }
        public bool Hold { get; init; }
        public bool DoubleCall { get; init; }
        public bool HoldCall { get; init; }
        public int Wearing => (PlaceL == "wearing" ? 1 : 0) + (PlaceR == "wearing" ? 1 : 0);
        public Ear Ear => Wearing == 2 ? Ear.Both : Wearing == 1 ? Ear.One : Ear.None;
    }

    private static readonly ushort[] Table = Enumerable.Range(0, 256).Select(i =>
    {
        ushort c = (ushort)(i << 8);
        for (int k = 0; k < 8; k++) c = (c & 0x8000) != 0 ? (ushort)((c << 1) ^ 0x1021) : (ushort)(c << 1);
        return c;
    }).ToArray();

    public static ushort Crc16(IEnumerable<byte> data)
    {
        ushort crc = 0;
        foreach (var b in data) crc = (ushort)((crc << 8) ^ Table[((crc >> 8) ^ b) & 0xFF]);
        return crc;
    }

    public static byte[] Encode(int id, params byte[] payload)
    {
        int size = 1 + payload.Length + 2;
        var body = new[] { (byte)id }.Concat(payload).ToArray();
        ushort crc = Crc16(body);
        return new byte[] { 0xFD, (byte)(size & 0xFF), (byte)(size >> 8) }.Concat(body).Concat(new[] { (byte)(crc & 0xFF), (byte)(crc >> 8), (byte)0xDD }).ToArray();
    }

    /// <summary>Checksum bookkeeping for one connection: bad checksums are dropped only once a frame has passed, so a
    /// wrong assumption about the checksum can never silence the Buds.</summary>
    public sealed class CrcStats { public int Good, Bad; public bool Enforcing => Good > 0; }

    public static bool CrcOk(int id, byte[] payload, byte lo, byte hi)
    {
        ushort c = Crc16(new[] { (byte)id }.Concat(payload));
        return c == (lo | hi << 8) || c == (hi | lo << 8);
    }

    /// <summary>Takes complete frames off the front of buf.</summary>
    public static List<Msg> Extract(List<byte> buf, CrcStats? crc = null)
    {
        var outList = new List<Msg>();
        while (true)
        {
            int start = buf.IndexOf(0xFD);
            if (start < 0) { buf.Clear(); break; }
            if (start > 0) buf.RemoveRange(0, start);
            if (buf.Count < 4) break;
            int size = (buf[1] | buf[2] << 8) & 0x3FF;
            if (size < 3 || size > MaxSize) { buf.RemoveAt(0); continue; }
            int total = 4 + size;
            if (buf.Count < total) break;
            if (buf[total - 1] != 0xDD) { buf.RemoveAt(0); continue; }
            int id = buf[3];
            var payload = buf.GetRange(4, size - 3).ToArray();
            bool verified = CrcOk(id, payload, buf[total - 3], buf[total - 2]);
            if (crc != null)
            {
                if (verified) crc.Good++;
                else
                {
                    crc.Bad++;
                    if (crc.Enforcing) { buf.RemoveAt(0); continue; }
                }
            }
            outList.Add(new Msg(id, payload, verified));
            buf.RemoveRange(0, total);
        }
        return outList;
    }

    public static byte[] RequestStatus() => Encode(136, 1, 1, 34);
    public static byte[] NoiseCommand(string mode) => Encode(IdNoise, (byte)Math.Max(0, Array.IndexOf(NoiseModes, mode)));
    public static byte[] VoiceDetectCommand(bool on) => Encode(IdVoiceDetect, on ? (byte)1 : (byte)0);
    public static byte[]? VoiceDurationCommand(int seconds)
    {
        int index = Array.IndexOf(VoiceSeconds, seconds);
        return index >= 0 ? Encode(IdVoiceDuration, (byte)index) : null;
    }
    public static byte[] EqCommand(string preset) => Encode(IdEqualizer, (byte)Math.Max(0, Array.IndexOf(EqPresets, preset)));
    public static int? HoldActionsFor(int current, bool left, int action)
    {
        if (action is < 1 or > 4) return null;
        if (action == 3) return 0x33;
        int other = left ? current & 15 : current >> 4;
        int paired = other == 3 ? 2 : other;
        return left ? (action << 4) | paired : (paired << 4) | action;
    }

    public static byte[] TouchCommand(bool on, State s, bool? hold = null)
    {
        var g = new[] { s.Tap, s.Double, s.Triple, hold ?? s.Hold };
        if (hold == null && on && !g.Contains(true)) g = new[] { true, true, true, true };
        return Encode(IdLockTouchpad, new[] { (byte)(on ? 1 : 0) }.Concat(g.Select(x => (byte)(x ? 1 : 0))).Concat(new[] { (byte)(s.DoubleCall ? 1 : 0), (byte)(s.HoldCall ? 1 : 0) }).ToArray());
    }

    private static string Place(int n) => n switch { 0 => "disconnected", 1 => "wearing", 2 => "idle", 3 or 4 => "case", _ => "unknown" };
    private static int Battery(int v) => v is >= 1 and <= 100 ? v : -1;
    private static string EqName(int v) => v < EqPresets.Length ? EqPresets[v] : v == 6 ? "custom" : "unknown";

    /// <summary>Applies one message to the state and returns the new state.</summary>
    public static State Apply(Msg m, State s, DateTime now = default)
    {
        var p = m.Payload;
        State BatteryReport(State next, int left, int right, int caseLevel)
        {
            bool caseLive = Battery(caseLevel) >= 0;
            return next with
            {
                BattL = Battery(left), BattR = Battery(right), CaseLive = caseLive,
                BattCase = caseLive ? caseLevel : s.BattCase,
                ChargeL = next.ChargeL && next.PlaceL == "case",
                ChargeR = next.ChargeR && next.PlaceR == "case",
                ChargeCase = next.ChargeCase && caseLive,
                BatteryAt = m.Verified && (Battery(left) >= 0 || Battery(right) >= 0 || caseLive) ? now : default,
            };
        }
        switch (m.Id)
        {
            case IdExtended when p.Length > 12:
            {
                int t = p[10];
                return BatteryReport(s with
                {
                    Revision = p[0], PlaceL = Place(p[6] >> 4), PlaceR = Place(p[6] & 15),
                    Eq = EqName(p[9]), TouchOn = (t & 0x80) != 0, Tap = (t & 0x08) != 0, Double = (t & 0x04) != 0,
                    Triple = (t & 0x02) != 0, Hold = (t & 0x01) != 0, DoubleCall = (t & 0x10) != 0, HoldCall = (t & 0x20) != 0,
                    Noise = p[12] < NoiseModes.Length ? NoiseModes[p[12]] : "unknown",
                    HoldActions = m.HoldActions ?? s.HoldActions,
                    EdgeVolume = m.EdgeVolume is int edge ? edge == 1 : s.EdgeVolume,
                    AmbientLevel = m.AmbientLevel ?? (m.ExtraHighAmbient == false && s.AmbientLevel == 3 ? null : s.AmbientLevel),
                    ExtraHighAmbient = m.ExtraHighAmbient ?? s.ExtraHighAmbient,
                    OneEarNoise = m.OneEarNoise is int enabled ? enabled == 1 : s.OneEarNoise,
                    VoiceDetect = m.ReportsVoiceDetect && p[26] <= 1 ? p[26] == 1 : s.VoiceDetect,
                    VoiceDuration = m.ReportsVoiceDetect && p[27] < VoiceSeconds.Length ? VoiceSeconds[p[27]] : s.VoiceDuration,
                }, p[2], p[3], p[7]);
            }
            case IdStatus when p.Length > 6:
            {
                var n = s with { PlaceL = Place(p[5] >> 4), PlaceR = Place(p[5] & 15) };
                if (p.Length > 7)
                {
                    int c = p[7];
                    n = n with { ChargeL = (c & 0x10) != 0, ChargeR = (c & 0x04) != 0, ChargeCase = (c & 0x01) != 0 };
                    if (n.ChargeL) n = n with { PlaceL = "case" };
                    if (n.ChargeR) n = n with { PlaceR = "case" };
                }
                return BatteryReport(n, p[1], p[2], p[6]);
            }
            case IdNoiseUpdate when p.Length > 0:
                return s with { Noise = p[0] < NoiseModes.Length ? NoiseModes[p[0]] : "unknown" };
            case IdAck when p.Length >= 2:
                int v = p[1];
                return p[0] switch
                {
                    IdNoise when v < NoiseModes.Length => s with { Noise = NoiseModes[v] },
                    IdLockTouchpad when v <= 1 => s with { TouchOn = v == 1 },
                    IdHoldActions when m.Verified && s.HoldActions.HasValue && p.Length >= 3 && v <= 15 && p[2] <= 15 => s with { HoldActions = (v << 4) | p[2] },
                    IdEdgeVolume when m.Verified && s.EdgeVolume.HasValue && v <= 1 => s with { EdgeVolume = v == 1 },
                    IdAmbientLevel when m.Verified && s.AmbientLevel.HasValue && v <= (s.ExtraHighAmbient ? 3 : 2) => s with { AmbientLevel = v },
                    IdOneEarNoise when m.Verified && s.OneEarNoise.HasValue && v <= 1 => s with { OneEarNoise = v == 1 },
                    IdVoiceDetect when m.Verified && s.VoiceDetect != null && v <= 1 => s with { VoiceDetect = v == 1 },
                    IdVoiceDuration when m.Verified && s.VoiceDuration != null && v < VoiceSeconds.Length => s with { VoiceDuration = VoiceSeconds[v] },
                    IdEqualizer => s with { Eq = EqName(v) },
                    _ => s,
                };
            default:
                return s;
        }
    }
}
