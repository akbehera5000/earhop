using System.Buffers.Binary;
using System.Globalization;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace EarHop.Win;

/// <summary>AirPods control through the WPods background service. Session state belongs to the tray thread.</summary>
sealed class AirPodsLink : IDisposable
{
    private CancellationTokenSource? session;
    private NamedPipeClientStream? pipe;
    private string? deviceFilter;
    private DateTime retryAt;
    private string? lastFailure;
    private readonly SemaphoreSlim writes = new(1, 1);
    private readonly Dictionary<AirPodsSetting, byte> reported = new();
    private readonly Dictionary<AirPodsSetting, byte> submitted = new();
    private byte[]? mediaAssist;
    public bool HearingEnrolled => Reported(AirPodsSetting.HearingAid) == 1;
    public bool? HearingAidEnabled { get; private set; }
    public bool? MediaAssistCalls => mediaAssist == null ? null : mediaAssist[10] == 1;
    public bool? MediaAssistMedia => mediaAssist == null ? null : mediaAssist[11] == 1;
    public byte? Reported(AirPodsSetting id) => reported.TryGetValue(id, out byte value) ? value : null;
    public byte? Value(AirPodsSetting id) => submitted.TryGetValue(id, out byte value) ? value : Reported(id);

    public EarReading Reading { get; private set; } = EarReading.Unknown;
    public AirPodsMode? Mode { get; private set; }
    public bool Ready { get; private set; }
    public AirPodsBattery? Battery { get; private set; }
    public CaseBattery? ExactCase { get; private set; }
    public ulong Address { get; private set; }
    public bool HandsFreeActive { get; private set; }
    public event Action? Changed;
    public event Action<int>? Conversation;
    public event Action<byte[]>? MicrophonePacket;

    public void Update(string? filter)
    {
        if (filter != deviceFilter)
        {
            Stop();
            deviceFilter = filter;
            retryAt = DateTime.MinValue;
        }
        if (filter == null || session != null || DateTime.UtcNow < retryAt) return;
        session = new CancellationTokenSource();
        _ = Run(filter, session);
    }

    public void Suspend()
    {
        Stop();
        retryAt = DateTime.UtcNow.AddSeconds(5);
    }

    private void Stop()
    {
        session?.Cancel();
        session = null;
        pipe?.Dispose();
        pipe = null;
        Reading = EarReading.Unknown;
        Mode = null;
        Ready = false;
        Battery = null;
        ExactCase = null;
        Address = 0;
        HandsFreeActive = false;
        reported.Clear();
        submitted.Clear();
        mediaAssist = null;
        HearingAidEnabled = null;
        Conversation?.Invoke(9);
    }

    public void Dispose() => Stop();

    private async Task Run(string filter, CancellationTokenSource current)
    {
        var stop = current.Token;
        try
        {
            var addressText = await Task.Run(() => BtAddress.Of(filter), stop);
            stop.ThrowIfCancellationRequested();
            if (!ulong.TryParse(addressText, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out ulong address)) return;
            using var connection = WPodsPipe.Open();
            if (connection == null) return;
            pipe = connection;

            using var opening = CancellationTokenSource.CreateLinkedTokenSource(stop);
            opening.CancelAfter(TimeSpan.FromSeconds(15));
            byte[] hello = [(byte)'A', (byte)'P', 0, 0, 0, 0, 0, 0, 0, 0];
            BinaryPrimitives.WriteUInt64LittleEndian(hello.AsSpan(2), address);
            await connection.WriteAsync(hello, opening.Token);

            byte[] buffer = new byte[8192];
            int count = await ReadMessage(connection, buffer, opening.Token);
            if (count != 5 || buffer[0] != 2) throw new IOException("unexpected AirPods transport reply");
            int error = BinaryPrimitives.ReadInt32LittleEndian(buffer.AsSpan(1, 4));
            if (error != 0) throw new IOException($"AirPods transport open failed ({error})");
            Address = address;

            // Initialization and settings follow EarHop's Android AACP client. WPods tags only incoming packets.
            await connection.WriteAsync(AirPodsProtocol.Handshake(), opening.Token);
            await Task.Delay(300, opening.Token);
            byte[] features = AirPodsProtocol.Features();
            features[6] = 0xd7;
            await connection.WriteAsync(features, opening.Token);
            await Task.Delay(100, opening.Token);
            await connection.WriteAsync(AirPodsProtocol.Notifications(), opening.Token);
            opening.CancelAfter(TimeSpan.FromSeconds(20));

            while (true)
            {
                count = await ReadMessage(connection, buffer, Ready ? stop : opening.Token);
                stop.ThrowIfCancellationRequested();
                if (count == 0 || buffer[0] == 1) break;
                if (buffer[0] == 0) Receive(buffer.AsSpan(1, count - 1));
                else if (buffer[0] == 3 && count >= 2) HandsFreeActive = buffer[1] == 1;
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or OperationCanceledException
                                   or ObjectDisposedException or InvalidOperationException)
        {
            if (!stop.IsCancellationRequested && lastFailure != e.Message)
            {
                lastFailure = e.Message;
                Log.Write($"airpods-direct: {e.Message}");
            }
        }
        finally
        {
            if (session == current)
            {
                bool wasReady = Ready;
                Stop();
                retryAt = DateTime.UtcNow.AddSeconds(3);
                if (wasReady) { Log.Write("airpods-direct: disconnected"); Changed?.Invoke(); }
            }
            current.Dispose();
        }
    }

    private void Receive(ReadOnlySpan<byte> packet)
    {
        if (AirPodsProtocol.IsMicrophonePacket(packet))
        {
            if (MicrophonePacket is { } handler) handler(packet.ToArray());
            return;
        }
        Ear? wear = AirPodsProtocol.Wear(packet);
        AirPodsMode? mode = AirPodsProtocol.Mode(packet);
        var battery = AirPodsProtocol.Battery(packet);
        var setting = AirPodsProtocol.Setting(packet);
        if (AirPodsProtocol.ConversationLevel(packet) is int level) Conversation?.Invoke(level);
        bool assist = AirPodsProtocol.MediaAssistRecord(packet);
        if (wear == null && mode == null && setting == null && battery == null && !assist) return;
        if (!Ready) Log.Write("airpods-direct: connected through WPods");
        Ready = true;
        lastFailure = null;
        if (battery != null)
        {
            if (battery.Case is { } @case) ExactCase = new CaseBattery(@case.Level, Proto.NowMs(), true);
            if (Battery != battery)
            {
                Battery = battery;
                Log.Write($"airpods-direct: battery {battery.Encode()}");
                Changed?.Invoke();
            }
        }
        if (wear is Ear ear && Reading.Ear != ear)
        {
            Reading = new EarReading(ear, "airpods-direct", EarConfidence.High);
            Log.Write($"airpods-direct: wear {EarText.Raw(ear)}");
            Changed?.Invoke();
        }
        if (mode is AirPodsMode value && Mode != value)
        {
            Mode = value;
            Log.Write($"airpods-direct: listening mode {value}");
            Changed?.Invoke();
        }
        if (setting is { } control)
        {
            bool changed = submitted.Remove(control.Id);
            changed |= Reported(control.Id) != control.Value;
            reported[control.Id] = control.Value;
            if (control.Id == AirPodsSetting.HearingAid && control.Extra is 1 or 2)
            {
                changed |= HearingAidEnabled != (control.Extra == 1);
                HearingAidEnabled = control.Extra == 1;
            }
            if (control.Id == AirPodsSetting.ConversationAwareness && control.Value == 2) Conversation?.Invoke(9);
            if (changed && control.Id != AirPodsSetting.ListeningMode)
            {
                Log.Write($"airpods-direct: reported {control.Id}={control.Value}");
                Changed?.Invoke();
            }
        }
        if (assist) { mediaAssist = packet.ToArray(); Changed?.Invoke(); }
    }

    public Task SetMode(AirPodsMode mode) => Write(async (connection, stop) =>
    {
        if (mode == AirPodsMode.Off && Value(AirPodsSetting.AllowOff) != 1)
            await SendSetting(connection, AirPodsSetting.AllowOff, 1, stop);
        await SendSetting(connection, AirPodsSetting.ListeningMode, (byte)mode, stop);
    });

    public Task SetMicrophoneStream(bool on) => Write(async (connection, stop) =>
    {
        await connection.WriteAsync(AirPodsProtocol.MicrophoneStream(on), stop);
        Log.Write($"airpods-direct: microphone stream {(on ? "requested" : "stopped")}");
    });

    public Task SetControl(AirPodsSetting id, byte value) => Write(async (connection, stop) =>
    {
        if (id == AirPodsSetting.StemModes
            && (!AirPodsProtocol.ValidStemModes(value) || ((value & 1) != 0 && Value(AirPodsSetting.AllowOff) != 1))) return;
        if (id == AirPodsSetting.AllowOff && value == 2 && Value(AirPodsSetting.StemModes) is byte modes && (modes & 1) != 0)
        {
            byte remaining = (byte)(modes & ~1);
            if (!AirPodsProtocol.ValidStemModes(remaining))
                remaining |= (byte)(((remaining & 2) == 0) ? 2 : 4);
            await SendSetting(connection, AirPodsSetting.StemModes, remaining, stop);
        }
        await SendSetting(connection, id, value, stop);
        if (id == AirPodsSetting.ConversationAwareness && value == 2) Conversation?.Invoke(9);
    });

    public Task SetHearing(bool? aid = null, bool? calls = null, bool? media = null) => Write(async (connection, stop) =>
    {
        if (!HearingEnrolled || HearingAidEnabled == null || mediaAssist == null) return;
        bool a = aid ?? HearingAidEnabled.Value;
        bool c = calls ?? (mediaAssist[10] == 1);
        bool m = media ?? (mediaAssist[11] == 1);
        bool enabled = a || c || m;
        var record = (byte[])mediaAssist.Clone();
        record[10] = AirPodsProtocol.Boolean(c);
        record[11] = AirPodsProtocol.Boolean(m);
        if (!enabled)
        {
            await SendSetting(connection, AirPodsSetting.HearingAssist, 2, stop);
            await Task.Delay(300, stop);
        }
        if (aid != null)
            await connection.WriteAsync(AirPodsProtocol.Command(AirPodsSetting.HearingAid, 1, AirPodsProtocol.Boolean(a)), stop);
        else
            await connection.WriteAsync(record, stop);
        if (enabled)
        {
            await Task.Delay(300, stop);
            await SendSetting(connection, AirPodsSetting.HearingAssist, 1, stop);
        }
    });

    private async Task Write(Func<NamedPipeClientStream, CancellationToken, Task> action)
    {
        if (!Ready || pipe is not { } connection || session is not { } current) return;
        bool entered = false;
        try
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(current.Token);
            timeout.CancelAfter(TimeSpan.FromSeconds(5));
            await writes.WaitAsync(timeout.Token);
            entered = true;
            await action(connection, timeout.Token);
        }
        catch (Exception e) when (e is IOException or OperationCanceledException or ObjectDisposedException)
        {
            if (session == current) Log.Write($"airpods-direct: control request failed ({e.Message})");
        }
        finally { if (entered) writes.Release(); }
    }

    private async Task SendSetting(NamedPipeClientStream connection, AirPodsSetting id, byte value, CancellationToken stop)
    {
        await connection.WriteAsync(AirPodsProtocol.Command(id, value), stop);
        stop.ThrowIfCancellationRequested();
        if (id != AirPodsSetting.ListeningMode && Reported(id) != value) submitted[id] = value;
        Log.Write($"airpods-direct: sent {id}={value}");
        Changed?.Invoke();
    }

    private static async Task<int> ReadMessage(NamedPipeClientStream connection, byte[] buffer, CancellationToken stop)
    {
        int count = await connection.ReadAsync(buffer, stop);
        if (count > 0 && !connection.IsMessageComplete) throw new IOException("oversized AirPods transport message");
        return count;
    }
}

/// <summary>WPods 0.4.5 local named-pipe protocol, independently implemented from its public wire format.</summary>
static class WPodsPipe
{
    public static NamedPipeClientStream? Open(string name = "WPods.Aap")
    {
        // Request only the rights granted to interactive users. The server may identify the client.
        var handle = CreateFileW(@"\\.\pipe\" + name, 0x00100183, 0, IntPtr.Zero, 3, 0x40110000, IntPtr.Zero);
        if (handle.IsInvalid || !GetNamedPipeServerProcessId(handle, out uint pid) || !IsService(pid))
        {
            handle.Dispose();
            return null;
        }
        try
        {
            var connection = new NamedPipeClientStream(PipeDirection.InOut, true, true, handle);
            connection.ReadMode = PipeTransmissionMode.Message;
            return connection;
        }
        catch { handle.Dispose(); throw; }
    }

    private static bool IsService(uint process)
    {
        var manager = OpenSCManagerW(null, null, 1);
        if (manager == IntPtr.Zero) return false;
        try
        {
            var service = OpenServiceW(manager, "WPodsService", 4);
            if (service == IntPtr.Zero) return false;
            try
            {
                return QueryServiceStatusEx(service, 0, out var status, 36, out _) && status.ProcessId == process;
            }
            finally { CloseServiceHandle(service); }
        }
        finally { CloseServiceHandle(manager); }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ServiceStatus
    {
        public uint Type, State, Controls, ExitCode, ServiceExitCode, Checkpoint, WaitHint, ProcessId, Flags;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern SafePipeHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll")]
    private static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint processId);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern IntPtr OpenSCManagerW(string? machine, string? database, uint access);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern IntPtr OpenServiceW(IntPtr manager, string name, uint access);
    [DllImport("advapi32.dll")]
    private static extern bool QueryServiceStatusEx(IntPtr service, int level, out ServiceStatus status, int size, out int needed);
    [DllImport("advapi32.dll")]
    private static extern bool CloseServiceHandle(IntPtr handle);
}
