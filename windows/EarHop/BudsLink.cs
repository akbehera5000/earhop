using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.Rfcomm;
using Windows.Devices.Enumeration;
using Windows.Networking.Sockets;
using Windows.Storage.Streams;

namespace EarHop.Win;

/// <summary>
/// The Galaxy Buds status channel on Windows (BudsWear.swift): while the Buds are connected to this PC, opens Samsung's
/// serial service (RFCOMM, UUID 2e73a4ad-332d-41fc-90e2-16bef06523f2) and reads what they push: battery, which bud is in
/// an ear, noise control, equalizer, touch lock. The channel is never opened while the Buds are on another device, so
/// it cannot pull them over. It is closed before EarHop releases the Buds (AGENTS.md mistake 5).
/// </summary>
sealed class BudsLink : IDisposable
{
    public static readonly Guid ServiceUuid = new("2e73a4ad-332d-41fc-90e2-16bef06523f2");
    private StreamSocket? socket;
    private DataWriter? writer;
    private CancellationTokenSource? cts;
    private readonly List<byte> buffer = new();
    private BudsProtocol.CrcStats crc = new();
    private bool connecting;
    private int failures;
    private DateTime nextTryAt = DateTime.MinValue, holdUntil = DateTime.MinValue, seenAt = DateTime.MinValue, claimUntil = DateTime.MinValue;
    private Ear? ear;
    private readonly SynchronizationContext ui;
    public string NameFilter = "Buds2 Pro";
    public BudsProtocol.State State { get; private set; } = new();
    public string Status { get; private set; } = "off";
    public bool Open => socket != null;
    private (object Token, int Id, int Value)? pending;
    public bool SettingPending => pending != null;
    public string? SettingMessage { get; private set; }
    private DateTime nextBatteryPoll;
    private bool placementVerified;
    private object? fitToken;
    public bool FitActive => fitToken != null;
    public string FitMessage { get; private set; } = "";
    private DateTime fitReadyAt;
    private readonly SemaphoreSlim writes = new(1, 1);
    /// <summary>Called on the UI thread when the Buds report something new.</summary>
    public event Action<BudsProtocol.State>? OnState;

    public BudsLink() { ui = SynchronizationContext.Current ?? new SynchronizationContext(); }

    /// <summary>The wear state with its source, like the Mac: live from the channel (high), the last report for 20 s
    /// after it closes (low, never pauses or resumes), or assumed in the ears when nothing is known (low).</summary>
    public EarReading Reading
    {
        get
        {
            var now = DateTime.UtcNow;
            if (socket != null && ear is Ear e && (now - seenAt).TotalSeconds < 120) return new EarReading(e, "buds-rfcomm", EarConfidence.High);
            if (ear is Ear l && (now - seenAt).TotalSeconds < 20) return new EarReading(l, "last-known", EarConfidence.Low);
            return new EarReading(Ear.Both, "assumed", EarConfidence.Low);
        }
    }

    /// <summary>Call about once a second on the UI thread. Opens the channel only while the Buds are connected here.</summary>
    public void Update(bool owner, bool wanted)
    {
        // Keep the status channel open through the bounded stereo route verification during a claim.
        if (!wanted || (!owner && DateTime.UtcNow > claimUntil))
        {
            if (socket != null || Status != "off") { Close(); Status = "off"; }
            return;
        }
        if (socket != null)
        {
            if (DateTime.UtcNow < nextBatteryPoll) return;
            nextBatteryPoll = DateTime.UtcNow.AddSeconds(60);
            _ = Send(BudsProtocol.RequestStatus());
            return;
        }
        if (connecting || DateTime.UtcNow < nextTryAt || DateTime.UtcNow < holdUntil) return;
        connecting = true;
        Status = "connecting";
        _ = Task.Run(Connect);
    }

    /// <summary>Finds the paired Buds in Windows (name contains the filter).</summary>
    public static async Task<BluetoothDevice?> FindDevice(string filter, CancellationToken stop = default)
    {
        var all = await DeviceInformation.FindAllAsync(BluetoothDevice.GetDeviceSelectorFromPairingState(true)).AsTask(stop);
        foreach (var d in all)
            if (d.Name.Contains(filter, StringComparison.OrdinalIgnoreCase))
                return await BluetoothDevice.FromIdAsync(d.Id).AsTask(stop);
        return null;
    }

    /// <summary>Opens the serial channel. Also used during a claim: an open channel brings up the Bluetooth link, after
    /// which Windows connects the audio profiles of a paired headset.</summary>
    private readonly SemaphoreSlim opening = new(1, 1);

    public async Task<bool> OpenChannel(string why, CancellationToken stop = default)
    {
        if (why == "claim") claimUntil = DateTime.UtcNow.AddSeconds(30);
        // One open at a time: the claim's open and the regular one ran together and the second failed with "Only one
        // usage of each socket address (protocol/network address/port) is normally permitted".
        await opening.WaitAsync(stop);
        try
        {
            if (socket != null) return true;
            for (int tryNo = 1; ; tryNo++)
            {
                var r = await OpenOnce(why, stop);
                if (r != null) return r.Value;
                if (tryNo >= 2) { Fail("the channel is still in use, will try again"); return false; }
                await Task.Delay(1200, stop); // the previous socket is still being released by Windows
            }
        }
        finally { opening.Release(); }
    }

    /// <summary>One open. Null when the address was still in use (worth one more try after a moment).</summary>
    private async Task<bool?> OpenOnce(string why, CancellationToken stop)
    {
        StreamSocket? pending = null;
        try
        {
            using var dev = await FindDevice(NameFilter, stop);
            if (dev == null) { Fail("the Buds are not paired with this PC"); return false; }
            var svcs = await dev.GetRfcommServicesForIdAsync(RfcommServiceId.FromUuid(ServiceUuid), BluetoothCacheMode.Cached).AsTask(stop);
            if (svcs.Services.Count == 0)
            {
                svcs = await dev.GetRfcommServicesForIdAsync(RfcommServiceId.FromUuid(ServiceUuid), BluetoothCacheMode.Uncached).AsTask(stop);
                if (svcs.Services.Count == 0) { Fail($"service not found ({svcs.Error})"); return false; }
            }
            using var svc = svcs.Services[0];
            var s = pending = new StreamSocket();
            await s.ConnectAsync(svc.ConnectionHostName, svc.ConnectionServiceName, SocketProtectionLevel.BluetoothEncryptionAllowNullAuthentication).AsTask(stop);
            stop.ThrowIfCancellationRequested();
            writer = new DataWriter(s.OutputStream);
            State = new BudsProtocol.State { BattCase = State.BattCase };
            nextBatteryPoll = DateTime.UtcNow;
            SettingMessage = null;
            FitMessage = "";
            placementVerified = false;
            socket = s;
            pending = null;
            failures = 0;
            crc = new();
            connecting = false;
            Status = "connected";
            Log.Write($"buds: status channel open ({why})");
            cts = new CancellationTokenSource();
            var token = cts.Token;
            _ = Task.Run(() => ReadLoop(s, token));
            return true;
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { throw; }
        catch (Exception e) when ((uint)e.HResult == 0x80072740) // WSAEADDRINUSE
        {
            return null;
        }
        catch (Exception e)
        {
            Fail(e.Message.Trim());
            return false;
        }
        finally { pending?.Dispose(); }
    }

    private async Task Connect() => await OpenChannel("Buds connected here");

    private void Fail(string why)
    {
        connecting = false;
        failures++;
        Status = $"refused ({why})";
        if (failures == 1 || failures % 5 == 0) Log.Write($"buds: status channel failed: {why}");
        // Back off 2, 4, 8, 15 s so a refused channel never becomes a busy loop but comes back soon.
        nextTryAt = DateTime.UtcNow.AddSeconds(Math.Min(15, 2 * Math.Pow(2, Math.Min(failures - 1, 3))));
    }

    private async Task ReadLoop(StreamSocket s, CancellationToken token)
    {
        var reader = new DataReader(s.InputStream) { InputStreamOptions = InputStreamOptions.Partial };
        try
        {
            while (!token.IsCancellationRequested)
            {
                uint n = await reader.LoadAsync(1024);
                if (n == 0) break;
                var bytes = new byte[n];
                reader.ReadBytes(bytes);
                ui.Post(_ => { if (socket == s) Received(bytes); }, null);
            }
        }
        catch (Exception e) when (!token.IsCancellationRequested) { Log.Write($"buds: status channel read ended ({e.Message.Trim()})"); }
        ui.Post(_ =>
        {
            if (socket != s) return;
            Log.Write("buds: status channel closed");
            Close();
            Status = "closed";
            nextTryAt = DateTime.UtcNow.AddSeconds(3);
        }, null);
    }

    private void Received(byte[] bytes)
    {
        buffer.AddRange(bytes);
        int hadGood = crc.Good, hadBad = crc.Bad;
        var msgs = BudsProtocol.Extract(buffer, crc);
        if (hadGood == 0 && crc.Good > 0) Log.Write("buds: frame checksums verified, bad frames are now dropped");
        if (crc.Bad > hadBad && (crc.Bad == 1 || crc.Bad % 20 == 0)) Log.Write($"buds: {crc.Bad} frames with a bad checksum ({(crc.Enforcing ? "dropped" : "kept, checksum not confirmed yet")})");
        foreach (var m in msgs)
        {
            var before = State;
            State = BudsProtocol.Apply(m, State, DateTime.UtcNow);
            if (before.Revision < 0 && State.Revision >= 0)
                Log.Write($"buds: status rev {State.Revision} noise={State.Noise} eq={State.Eq} battery L{State.BattL} R{State.BattR} case {State.BattCase} touch={State.TouchOn}");
            if (m.ReportsPlacement)
            {
                placementVerified = m.Verified;
                var e = State.Ear;
                if (e != ear) Log.Write($"buds: wear {(ear is Ear w ? EarText.Raw(w) : "?")} -> {EarText.Raw(e)} (L={State.PlaceL} R={State.PlaceR})");
                ear = e;
                seenAt = DateTime.UtcNow;
            }
            if (FitActive && m.Verified)
            {
                if (m.ReportsPlacement && State.Wearing != 2) FinishFit("A Bud was removed. Wear both and try again.");
                else if (m.FitResult() is string fit) FinishFit(fit);
            }
            if (pending is { } request && m.Confirms(request.Id, request.Value)) FinishSetting(null);
            else if (State != before) OnState?.Invoke(State);
        }
    }

    private async Task<bool> Send(byte[] bytes)
    {
        var w = writer;
        if (w == null) return false;
        await writes.WaitAsync();
        try
        {
            if (writer != w) return false;
            w.WriteBytes(bytes);
            return await w.StoreAsync() == bytes.Length;
        }
        catch (Exception e) { Log.Write($"buds: send failed ({e.Message.Trim()})"); return false; }
        finally { writes.Release(); }
    }

    private void FinishSetting(string? message)
    {
        pending = null;
        SettingMessage = message;
        OnState?.Invoke(State);
    }

    private async Task RequestSetting(byte[] bytes, int? expected = null)
    {
        if (!Open || SettingPending || FitActive) return;
        var request = (Token: new object(), Id: (int)bytes[3], Value: expected ?? bytes[4]);
        pending = request;
        SettingMessage = "Waiting for the Buds to confirm.";
        OnState?.Invoke(State);
        var send = Send(bytes);
        var deadline = Task.Delay(3000);
        if (await Task.WhenAny(send, deadline) == send && !await send)
        {
            if (pending?.Token == request.Token) FinishSetting("Couldn’t send the change to the Buds.");
            return;
        }
        if ((expected.HasValue || request.Id is BudsProtocol.IdVoiceDetect or BudsProtocol.IdVoiceDuration or
            BudsProtocol.IdAmbientLevel or BudsProtocol.IdOneEarNoise or BudsProtocol.IdEdgeVolume) && pending?.Token == request.Token)
        {
            await Task.Delay(600);
            if (pending?.Token == request.Token) _ = Send(BudsProtocol.RequestStatus());
        }
        await deadline;
        if (pending?.Token == request.Token) FinishSetting("The Buds didn’t confirm the change.");
    }

    public void SetNoise(string mode) => _ = RequestSetting(BudsProtocol.NoiseCommand(mode));
    public void SetEq(string preset) => _ = RequestSetting(BudsProtocol.EqCommand(preset));
    public void SetHoldAction(bool left, int action)
    {
        if (State.HoldActions is int current && BudsProtocol.HoldActionsFor(current, left, action) is int pair)
            _ = RequestSetting(BudsProtocol.Encode(BudsProtocol.IdHoldActions, (byte)(pair >> 4), (byte)(pair & 15)), pair);
    }

    public void SetHoldEnabled(bool on)
    {
        if (State.HoldActions.HasValue && State.TouchOn == true)
            _ = RequestSetting(BudsProtocol.TouchCommand(true, State, hold: on), on ? 3 : 2);
    }

    public void SetEdgeVolume(bool on)
    {
        if (State.EdgeVolume.HasValue) _ = RequestSetting(BudsProtocol.Encode(BudsProtocol.IdEdgeVolume, on ? (byte)1 : (byte)0));
    }

    public async Task StartFit()
    {
        if (!Open || FitActive || SettingPending || DateTime.UtcNow < fitReadyAt) return;
        if (!State.HoldActions.HasValue || !placementVerified || State.Wearing != 2)
        {
            FitMessage = "Wear both Buds to start the fit test.";
            OnState?.Invoke(State);
            return;
        }
        var token = new object();
        fitToken = token;
        FitMessage = "Checking the fit. Keep both Buds in.";
        OnState?.Invoke(State);
        var deadline = Task.Delay(TimeSpan.FromSeconds(20));
        var sent = Send(BudsProtocol.Encode(BudsProtocol.IdFit, 1));
        if (await Task.WhenAny(sent, deadline) == sent && !await sent)
        {
            if (fitToken == token) FinishFit("Couldn’t start the fit test.");
            return;
        }
        await deadline;
        if (fitToken == token) FinishFit("No fit result received. Try again.");
    }

    public void CancelFit() => FinishFit("Fit test cancelled.");

    private void FinishFit(string message)
    {
        if (!FitActive) return;
        fitToken = null;
        FitMessage = message;
        fitReadyAt = DateTime.UtcNow.AddSeconds(1);
        _ = Send(BudsProtocol.Encode(BudsProtocol.IdFit, 0));
        OnState?.Invoke(State);
    }

    public void SetAmbientLevel(int level)
    {
        if (State.Noise == "ambient" && State.AmbientLevel.HasValue && level >= 0 && level <= (State.ExtraHighAmbient ? 3 : 2))
            _ = RequestSetting(BudsProtocol.Encode(BudsProtocol.IdAmbientLevel, (byte)level));
    }

    public void SetOneEarNoise(bool on)
    {
        if (State.OneEarNoise.HasValue) _ = RequestSetting(BudsProtocol.Encode(BudsProtocol.IdOneEarNoise, on ? (byte)1 : (byte)0));
    }

    public void SetVoiceDetect(bool on)
    {
        if (State.VoiceDetect.HasValue) _ = RequestSetting(BudsProtocol.VoiceDetectCommand(on));
    }

    public void SetVoiceDuration(int seconds)
    {
        if (State.VoiceDetect == true && State.VoiceDuration.HasValue && BudsProtocol.VoiceDurationCommand(seconds) is { } command)
            _ = RequestSetting(command);
    }

    public void SetTouch(bool on) => _ = RequestSetting(BudsProtocol.TouchCommand(on, State));

    /// <summary>Closes the status channel before EarHop disconnects the Buds and keeps it closed for a few seconds. An
    /// open channel keeps the Bluetooth link alive and makes the disconnect slow.</summary>
    public void Suspend(double seconds)
    {
        holdUntil = DateTime.UtcNow.AddSeconds(seconds);
        if (socket != null) { Log.Write("buds: closing status channel before disconnect"); Close(); Status = "off"; }
    }

    private void Close()
    {
        FinishFit("The Buds disconnected. Reconnect and try again.");
        placementVerified = false;
        try { cts?.Cancel(); } catch { }
        try { writer?.DetachStream(); } catch { }
        try { socket?.Dispose(); } catch { }
        socket = null;
        writer = null;
        State = State with { BatteryAt = default, CaseLive = false };
        if (SettingPending) FinishSetting("Connection closed before the Buds confirmed the change.");
        buffer.Clear();
        connecting = false;
    }

    public void Dispose() => Close();
}
