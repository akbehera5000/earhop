namespace EarHop.Win;

/// <summary>Runs the HandoffCore decisions on this PC: connect and release the earbuds, explicit Pause and Play, events
/// and logging (Controller.swift). Decisions are acted on only in live mode.</summary>
sealed class Controller
{
    public sealed class Peer { public Status Status; public DateTime SeenAt; public DateTime ReportAt; public DateTime? LastPlayingAt; public DateTime? PlayingSince; public DateTime? OwnedAt; public string Via = ""; }
    public sealed record PeerInfo(string Name, bool Playing, Ear Ear, bool Owner, bool Call, int Age, string Via);

    private Config cfg;
    public Config Cfg
    {
        get => cfg;
        set
        {
            lock (gate)
            {
                if (cfg.BluetoothOnlyHandoff != value.BluetoothOnlyHandoff) { peers.Clear(); peerPins.Clear(); peerReleases.Clear(); CancelClaim("switching link changed"); }
                if (cfg.Earbuds != value.Earbuds) Core.Pinned = false;
                cfg = value;
                Core.Settings = value.HandoffSettings();
            }
        }
    }
    public readonly HandoffCore Core;
    private readonly BtAudio bt;
    private readonly Dictionary<string, Peer> peers = new();
    private readonly Dictionary<(string Device, string Profile), (long Stamp, DateTime Until)> peerPins = new();
    private readonly Dictionary<string, (long Stamp, DateTime At)> peerReleases = new();
    private readonly object gate = new();
    private HashSet<string> knownPeers = new();
    private HandoffPhase? lastPhase;
    private string? lastHold;
    private bool wasOff;
    private bool wasInCall;
    private CancellationTokenSource? claimCancellation;
    private bool automaticClaim;
    private bool claimForCall;
    private string? claimCancellationReason;
    public string? Stage { get; private set; }
    public string? LastFailure { get; private set; }
    private bool? unconfirmedCallRoute;
    private DateTime nextRouteCheck;
    public DateTime PausedUntil = DateTime.MinValue;
    public bool AutoOff => !cfg.AutoSwitch || PausedUntil > DateTime.UtcNow;
    public event Action<string, string>? OnEvent; // (kind, text)
    public Func<string?> AutoGate = () => null;
    /// <summary>Brings up the Bluetooth link to the earbuds another way (the Buds' serial channel), for a claim whose
    /// connect request did not work. Returns true when the link came up.</summary>
    public Func<CancellationToken, Task<bool>>? Nudge;
    /// <summary>Runs on the UI thread right before a release (closes the Buds status channel first).</summary>
    public Action? BeforeRelease;
    public Func<Task>? BeforeManualClaim;
    public Action<string, string?>? ConfirmedRelease;
    private readonly SynchronizationContext ui;

    public Controller(Config cfg, BtAudio bt)
    {
        this.cfg = cfg;
        this.bt = bt;
        Core = new HandoffCore(cfg.HandoffSettings());
        ui = SynchronizationContext.Current ?? new SynchronizationContext();
    }

    public string? HoldReason => AutoOff ? $"automatic switching is {(cfg.AutoSwitch ? "paused" : "off")}" : Core.HoldReason;

    // MARK: peers

    public void Receive(Status incoming, string via, bool verifiedRelease = false)
    {
        lock (gate)
        {
            if (cfg.BluetoothOnlyHandoff && via != "ble" && !verifiedRelease) return;
            var now = DateTime.UtcNow;
            if (incoming.V >= 4 && !ClockGuard.Shared.Check(incoming.Dev, incoming.Ts, Proto.NowMs(),
                    via == "ble" ? ClockGuard.BleTolerance : ClockGuard.WifiTolerance, incoming.Seq)) return;
            NameBook.Shared.Add(incoming.Dev);
            peers.TryGetValue(incoming.Dev, out var p);
            var prev = p?.Status;
            var order = PeerOrder.Accept(prev?.Seq, incoming.Seq, via == "ble",
                                         incoming.V >= 4 ? incoming.Ts : long.MaxValue, prev is { V: >= 4 } pv ? pv.Ts : long.MinValue);
            if (!order.Take) { if (p != null) p.SeenAt = now; return; }
            var s = incoming with { Seq = order.Seq };
            var last = p?.LastPlayingAt;
            var since = p?.PlayingSince;
            if (s.Playing) { last = now; since ??= now; } else since = null;
            if (prev is Status old && (old.Playing != s.Playing || old.Owner != s.Owner || old.Ear != s.Ear || old.Call != s.Call))
                Log.Write($"peer {s.Dev} ({via}): playing={(s.Playing ? 1 : 0)} ear={EarText.Raw(s.Ear)} owner={(s.Owner ? 1 : 0)} call={(s.Call ? 1 : 0)}");
            peers[s.Dev] = new Peer { Status = s, SeenAt = now, ReportAt = now, LastPlayingAt = last, PlayingSince = since,
                OwnedAt = s.Owner ? now : prev?.Prof == s.Prof ? p?.OwnedAt : null, Via = via };
            if (!s.Owner || s.Prof is "airpods" or "buds")
                foreach (var key in peerPins.Keys.Where(key => key.Device == s.Dev && (!s.Owner || key.Profile != s.Prof)).ToArray())
                    if (s.Ts >= peerPins[key].Stamp) peerPins[key] = (peerPins[key].Stamp, DateTime.MinValue);
        }
    }

    public void ReceiveRelease(ClipItem item)
    {
        long nowMs = Proto.NowMs();
        if (ClockGuard.Shared.Offset(item.Dev) is not long offset ||
            HandoffRelease.Decode(item, cfg.DeviceName, cfg.Secret, nowMs, offset) is not { } status) return;
        lock (gate)
        {
            var now = DateTime.UtcNow;
            if (!peers.TryGetValue(status.Dev, out var peer) || peer.Status.Prof != status.Prof ||
                peer.OwnedAt is not DateTime owned || (now - owned).TotalSeconds > 10 ||
                (peerReleases.TryGetValue(status.Dev, out var accepted) && accepted.Stamp >= status.Ts)) return;
            bool duplicateStatus = !peer.Status.Owner && peer.Status.Seq == status.Seq;
            if (!duplicateStatus && (!peer.Status.Owner || status.Seq <= peer.Status.Seq || status.Ts < peer.Status.Ts)) return;
            if (!duplicateStatus) Receive(status, "release", verifiedRelease: true);
            peerReleases[status.Dev] = (status.Ts, now);
            Log.Write($"release: confirmed {status.Prof} handoff from {status.Dev}");
        }
    }

    public void ReceivePin(ClipItem item)
    {
        string[] fields = System.Text.Encoding.UTF8.GetString(item.Data).Split(',');
        if (fields.Length != 2 || fields[0] is not ("airpods" or "buds") || fields[1] is not ("0" or "1")) return;
        long nowMs = Proto.NowMs();
        if (ClockGuard.Shared.Offset(item.Dev) is not long offset ||
            !ClockGuard.Shared.Fresh(item.Dev, item.Ts, nowMs, 12_000)) return;
        lock (gate)
        {
            var key = (item.Dev, fields[0]);
            if (peerPins.TryGetValue(key, out var previous) && item.Ts <= previous.Stamp) return;
            var now = DateTime.UtcNow;
            if (fields[1] == "1" && (!peers.TryGetValue(item.Dev, out var peer) || !peer.Status.Owner ||
                peer.Status.Prof != fields[0] || (now - peer.ReportAt).TotalSeconds >= 5)) return;
            var age = Math.Max(0, nowMs + offset - item.Ts);
            peerPins[key] = (item.Ts, fields[1] == "0" ? DateTime.MinValue : now.AddMilliseconds(12_000 - age));
        }
    }

    private string? RemotePin(DateTime now)
    {
        lock (gate)
            return peerPins.Where(entry => entry.Key.Profile == cfg.Earbuds && entry.Value.Until > now)
                .Select(entry => entry.Key.Device).FirstOrDefault();
    }

    public List<PeerInfo> PeerInfos()
    {
        lock (gate)
        {
            var now = DateTime.UtcNow;
            return peers.Values.Where(p => (now - p.SeenAt).TotalSeconds < 15).OrderBy(p => p.Status.Dev, StringComparer.Ordinal)
                .Select(p => new PeerInfo(p.Status.Dev, p.Status.Playing, p.Status.Ear, p.Status.Owner, p.Status.Call, (int)(now - p.SeenAt).TotalSeconds, p.Via))
                .ToList();
        }
    }

    private List<HandoffPeer> HandoffPeers()
    {
        lock (gate)
            return peers.Values.Select(p => new HandoffPeer(p.Status.Dev, p.Status.Playing, p.Status.Ear, p.Status.Owner, p.Status.Call,
                                                            p.SeenAt, p.PlayingSince, p.LastPlayingAt, p.Status.Att,
                                                            p.Status.Prof == cfg.Earbuds, p.ReportAt)).ToList();
    }

    /// <summary>Which earbuds the device that holds them reports (its "prof"), for the Automatic earbuds choice.</summary>
    public string? OwnerProfile(string? profile = null)
    {
        lock (gate)
        {
            var now = DateTime.UtcNow;
            var p = peers.Values.FirstOrDefault(p => p.Status.Owner && (now - p.SeenAt).TotalSeconds < 10 &&
                p.Status.Prof is "buds" or "airpods" && (profile == null || p.Status.Prof == profile));
            return p?.Status.Prof;
        }
    }

    public string? OwnerPeer(string? profile = null)
    {
        lock (gate)
        {
            var now = DateTime.UtcNow;
            return peers.Values.FirstOrDefault(p => p.Status.Owner && (now - p.ReportAt).TotalSeconds < 5 &&
                (profile == null || p.Status.Prof == profile))?.Status.Dev;
        }
    }

    public string? PeerProfile(string sender)
    {
        lock (gate) return peers.TryGetValue(sender, out var peer) ? peer.Status.Prof : null;
    }

    public bool BudsBatteryOwner(string sender)
    {
        lock (gate)
        {
            var now = DateTime.UtcNow;
            return peers.TryGetValue(sender, out var source) && source.Status.Owner && source.Status.Prof == "buds" &&
                (now - source.SeenAt).TotalSeconds < 40 &&
                !peers.Values.Any(p => p.Status.Dev != sender && p.Status.Owner && p.Status.Prof == "buds" &&
                    (now - p.SeenAt).TotalSeconds < 5 && p.SeenAt > source.SeenAt);
        }
    }

    // MARK: events and actions

    private void Emit(string kind, string text, bool dry = false)
    {
        Log.Write($"{(dry ? "DRY RUN " : "")}{kind}: {text}");
        ui.Post(_ => OnEvent?.Invoke(kind, text), null);
    }

    private void Run(List<HandoffAction> list)
    {
        foreach (var a in list)
        {
            switch (a)
            {
                case HandoffAction.Claim c: PerformClaim(c.Reason, c.Manual); break;
                case HandoffAction.Release r: PerformRelease(r.Reason, r.To); break;
                case HandoffAction.Pause p:
                    if (cfg.LiveMode) { Emit("pause", p.Reason); _ = MediaControl.Pause(p.Reason); } else Emit("pause", "would pause (" + p.Reason + ")", true);
                    break;
                case HandoffAction.Resume r:
                    if (cfg.LiveMode)
                    {
                        var target = new BtAudio { NameFilter = bt.NameFilter };
                        Emit("resume", r.Reason);
                        _ = MediaControl.Resume(r.Reason, () => target.SelectedRoute(false) == "stereo output");
                    }
                    else Emit("resume", "would resume (" + r.Reason + ")", true);
                    break;
                case HandoffAction.Info i: Emit("info", i.Text); break;
                case HandoffAction.SafeMode s:
                    Emit(s.On ? "safe" : "info", s.On ? $"Safe mode: auto claiming paused after {Core.Failures} failed switches" : "Auto claiming resumed");
                    break;
            }
        }
    }

    private void PerformClaim(string reason, bool manual)
    {
        string name = cfg.EarbudsShort;
        if (!cfg.LiveMode) { Emit("claim", $"would claim {name} ({reason})", true); return; }
        ClearFailure();
        var target = new BtAudio { NameFilter = bt.NameFilter };
        string profile = cfg.Earbuds;
        bool forCall = reason == "call here";
        bool buds = cfg.IsBuds;
        bool verifyOutput = !manual || forCall;
        var cancellation = new CancellationTokenSource();
        var stop = cancellation.Token;
        claimCancellation = cancellation;
        claimCancellationReason = null;
        automaticClaim = !manual;
        claimForCall = forCall;
        Emit("info", $"claiming {name} ({reason})");
        Task.Run(() =>
        {
            bool ok = false;
            string? why = null;
            bool routeUnconfirmed = false;
            try
            {
                stop.ThrowIfCancellationRequested();
                if (!target.Known())
                {
                    why = $"Windows does not have a paired {name} audio endpoint";
                }
                else
                {
                    var wait = System.Diagnostics.Stopwatch.StartNew();
                    if (!manual && OwnerPeer(profile) is string holder)
                    {
                        Stage = $"Waiting for {holder} to let go";
                        while (wait.Elapsed < TimeSpan.FromSeconds(8) && OwnerPeer(profile) == holder &&
                            !target.Connected()) WaitForClaim(150, stop);
                        Log.Write($"claim: waited {wait.Elapsed.TotalSeconds:0.0} s for {holder} to let go");
                    }
                    var started = DateTime.UtcNow;
                    // First a plain connect request, given 6 s. Then, if the earbuds did not come, the link is brought up
                    // another way (the Buds' serial channel) and the request is sent again, with the full wait.
                    bool budsMedia = buds && !manual && !forCall;
                    if (budsMedia)
                    {
                        ok = ClaimBudsStereo(target, profile, stop);
                        routeUnconfirmed = !ok;
                    }
                    int maxAttempts = manual ? 3 : 2;
                    for (int attempt = 1; !budsMedia && attempt <= maxAttempts && !ok; attempt++)
                    {
                        stop.ThrowIfCancellationRequested();
                        if (!manual && OwnerPeer(profile) is string lateHolder && !target.Connected())
                        {
                            Stage = $"Waiting for {lateHolder} to let go";
                            var until = TimeSpan.FromSeconds(Math.Min(13, wait.Elapsed.TotalSeconds + 5));
                            while (wait.Elapsed < until && OwnerPeer(profile) != null && !target.Connected()) WaitForClaim(150, stop);
                        }
                        if (target.Connected()) { ok = true; break; }
                        Stage = "Connecting here";
                        HeadsetLinkGate.Authorize(profile, target.NameFilter, stop);
                        if (attempt == 2 && buds && Nudge != null)
                        {
                            bool up = false;
                            try { up = Nudge(stop).GetAwaiter().GetResult(); }
                            catch (Exception e) when (!stop.IsCancellationRequested) { Log.Write($"connect: link nudge failed: {e.Message}"); }
                            HeadsetLinkGate.Authorize(profile, target.NameFilter, stop);
                            Log.Write($"connect: Bluetooth link {(up ? "opened through the Buds channel" : "could not be opened")}, asking again");
                        }
                        var sentAt = System.Diagnostics.Stopwatch.StartNew();
                        stop.ThrowIfCancellationRequested();
                        int accepted = target.Connect();
                        Log.Write($"connect: {profile} attempt {attempt}, {accepted} endpoint(s) accepted in {sentAt.ElapsedMilliseconds} ms");
                        if (accepted == 0)
                        {
                            Log.Write("connect: no Bluetooth audio endpoint accepted the request");
                            // Refused: no point waiting for it, bring the link up the other way at once.
                            if (attempt == 1 && buds && Nudge != null) { Emit("info", "Connect request refused, opening the link another way"); continue; }
                        }
                        // The first request gets 4 s (Windows' own Connect takes about 2 to 4 s), later ones the full wait.
                        var confirm = System.Diagnostics.Stopwatch.StartNew();
                        var limit = TimeSpan.FromSeconds(attempt == 1 ? 4 : buds ? 15 : 8);
                        while (confirm.Elapsed < limit)
                        {
                            WaitForClaim(100, stop);
                            if (confirm.ElapsedMilliseconds >= 1000) Stage = "Confirming connection";
                            if (target.Connected()) { ok = true; break; }
                        }
                        if (!ok && attempt < maxAttempts) Log.Write($"connect: not connected yet after attempt {attempt}, trying again ({attempt + 1} of {maxAttempts})");
                    }
                    if (ok && !budsMedia)
                    {
                        Log.Write($"claim: {profile} link up {(DateTime.UtcNow - started).TotalSeconds:0.0} s after connect started");
                        Stage = forCall ? "Checking call output" : "Checking stereo output";
                        string route = target.SelectedRoute(forCall);
                        var routeWait = System.Diagnostics.Stopwatch.StartNew();
                        string expected = forCall ? "call output" : "stereo output";
                        if (verifyOutput)
                        {
                            while (route != expected && routeWait.Elapsed < TimeSpan.FromSeconds(6) && target.Connected())
                            {
                                WaitForClaim(250, stop);
                                route = target.SelectedRoute(forCall);
                            }
                            ok = route == expected;
                            if (!ok)
                            {
                                routeUnconfirmed = true;
                                why = $"{name} connected, but Windows did not confirm {(forCall ? "call" : "stereo")} output";
                            }
                        }
                        Log.Write($"claim: {profile} route {route} after {routeWait.ElapsedMilliseconds} ms");
                    }
                    else if (!ok) why = OwnerPeer(profile) is string h ? $"{h} is still connected to the {name}"
                        : budsMedia ? "Windows did not confirm stereo output for the Buds"
                        : $"the {name} did not accept the connection. Connect them from Bluetooth settings";
                }
            }
            catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
            catch (Exception e) { why = e.Message; Log.Write($"claim: {e.GetType().Name}"); }
            ui.Post(_ =>
            {
                Stage = null;
                claimCancellation = null;
                cancellation.Dispose();
                if (stop.IsCancellationRequested || target.NameFilter != bt.NameFilter || profile != cfg.Earbuds)
                {
                    Log.Write($"claim: {profile} cancelled ({claimCancellationReason})");
                    Core.ClaimCancelled(DateTime.UtcNow);
                    return;
                }
                LastFailure = ok ? null : why;
                unconfirmedCallRoute = routeUnconfirmed ? forCall : null;
                Run(Core.ClaimFinished(ok, manual, why, DateTime.UtcNow));
                if (ok) Emit("claim", $"{name} connected ({reason})");
            }, null);
        });
    }

    private bool ClaimBudsStereo(BtAudio target, string profile, CancellationToken stop)
    {
        if (!target.Connected() && OwnerPeer(profile) is string holder)
        {
            var wait = System.Diagnostics.Stopwatch.StartNew();
            Stage = $"Waiting for {holder} to let go";
            while (wait.Elapsed < TimeSpan.FromSeconds(5) && OwnerPeer(profile) != null && !target.Connected())
                WaitForClaim(150, stop);
        }
        if (!target.Connected() && OwnerPeer(profile) != null) return false;
        using var preparation = CancellationTokenSource.CreateLinkedTokenSource(stop);
        var clock = System.Diagnostics.Stopwatch.StartNew();
        bool attached = target.Connected();
        string route = "endpoint unavailable";
        bool ConfirmStereo()
        {
            route = target.SelectedRoute(false);
            if (route != "stereo output") return false;
            WaitForClaim(150, stop);
            return target.SelectedStereo(target.NameFilter);
        }
        if (attached && ConfirmStereo()) return true;
        bool accepted = attached || RequestBudsConnect(target, profile, 1, stop);
        bool retried = false;
        Task<bool>? serial = null;
        bool serialOpened = false, serialFinished = Nudge == null;
        try
        {
            do
            {
                stop.ThrowIfCancellationRequested();
                attached = target.Connected();
                accepted |= attached;
                if (attached && ConfirmStereo())
                {
                    Log.Write($"claim: buds route stereo output after {clock.Elapsed.TotalSeconds:0.0} s");
                    return true;
                }
                if (!serialFinished && BudsClaimTiming.PrepareSerial(clock.Elapsed, accepted, serial != null) && Nudge is { } nudge)
                {
                    HeadsetLinkGate.Authorize(profile, target.NameFilter, stop);
                    serial = nudge(preparation.Token);
                }
                if (!serialFinished && serial is { IsCompleted: true })
                {
                    serialFinished = true;
                    serialOpened = serial.IsCompletedSuccessfully && serial.Result;
                    Log.Write($"claim: buds status channel {(serialOpened ? "ready" : "unavailable")} at {clock.Elapsed.TotalSeconds:0.0} s");
                }
                if (!attached && BudsClaimTiming.RetryNative(clock.Elapsed, accepted, serialFinished, serialOpened, retried))
                {
                    retried = true;
                    accepted |= RequestBudsConnect(target, profile, 2, stop);
                }
                Stage = attached || serialOpened ? "Checking stereo output" : "Confirming connection";
                WaitForClaim(150, stop);
            } while (clock.Elapsed < BudsClaimTiming.Deadline(accepted, serialOpened));
            Log.Write($"claim: buds stereo still unverified ({route}) after {clock.Elapsed.TotalSeconds:0.0} s");
            return false;
        }
        finally { if (serial is { IsCompleted: false }) preparation.Cancel(); }
    }

    private bool RequestBudsConnect(BtAudio target, string profile, int attempt, CancellationToken stop)
    {
        Stage = "Connecting here";
        HeadsetLinkGate.Authorize(profile, target.NameFilter, stop);
        stop.ThrowIfCancellationRequested();
        var clock = System.Diagnostics.Stopwatch.StartNew();
        int accepted = target.Connect();
        Log.Write($"connect: {profile} attempt {attempt}, {accepted} endpoint(s) accepted in {clock.ElapsedMilliseconds} ms");
        return accepted > 0;
    }

    private static void WaitForClaim(int milliseconds, CancellationToken stop)
    {
        if (stop.WaitHandle.WaitOne(milliseconds)) stop.ThrowIfCancellationRequested();
    }

    public void CancelClaim(string why)
    {
        if (claimCancellation == null || claimCancellation.IsCancellationRequested) return;
        claimCancellationReason = why;
        claimCancellation.Cancel();
    }

    private void PerformRelease(string reason, string? to)
    {
        string name = cfg.EarbudsShort;
        string profile = cfg.Earbuds;
        var target = new BtAudio { NameFilter = bt.NameFilter };
        if (!cfg.LiveMode) { Emit("release", $"would release {name} ({reason})", true); return; }
        bool buds = cfg.IsBuds;
        Stage = $"Releasing {name}";
        try { BeforeRelease?.Invoke(); } catch (Exception e) { Log.Write($"release: {e.Message}"); }
        Task.Run(() =>
        {
            var started = DateTime.UtcNow;
            int n = 0;
            bool still = true;
            for (int attempt = 1; attempt <= 3 && still; attempt++)
            {
                if (attempt > 1 && !PriorityCallStillActive(reason)) break;
                try { n += target.Disconnect(); } catch (Exception e) { Log.Write($"release: {e.GetType().Name}"); }
                for (int i = 0; i < 30 && still; i++) { Thread.Sleep(100); still = target.Connected(); }
                Log.Write($"release: attempt {attempt}, link {(still ? "still active" : "down")}");
            }
            double took = (DateTime.UtcNow - started).TotalSeconds;
            ui.Post(_ =>
            {
                Stage = null;
                unconfirmedCallRoute = null;
                Core.ReleaseFinished(DateTime.UtcNow, retryCallRelease: buds && still && target.NameFilter == bt.NameFilter);
                if (profile != cfg.Earbuds || target.NameFilter != bt.NameFilter) return;
                if (still) { LastFailure = $"the {name} are still connected to this PC"; Emit("info", $"release: {name} still connected after {took:0.0} s ({n} profiles asked)"); }
                else
                {
                    LastFailure = null;
                    ConfirmedRelease?.Invoke(profile, to);
                    Emit("release", $"{name} disconnected ({reason}) in {took:0.0} s");
                }
            }, null);
        });
    }

    private bool PriorityCallStillActive(string reason)
    {
        const string prefix = "call on ";
        if (!reason.StartsWith(prefix, StringComparison.Ordinal)) return false;
        lock (gate)
            return peers.TryGetValue(reason[prefix.Length..], out var peer) && peer.Status.Call &&
                (DateTime.UtcNow - peer.SeenAt).TotalSeconds < 5;
    }

    public void ClearFailure()
    {
        LastFailure = null;
        unconfirmedCallRoute = null;
    }

    public async void ClaimNow()
    {
        if (BeforeManualClaim is { } prepare) await prepare();
        var now = DateTime.UtcNow;
        var remotePin = RemotePin(now);
        if (remotePin != null) LastFailure = $"the {cfg.EarbudsShort} are pinned to {DeviceNames.Pretty(remotePin)}";
        Run(Core.ManualClaim(now, remotePin));
    }
    public void ReleaseNow() => Run(Core.ManualRelease(DateTime.UtcNow));
    public void ClearSafeMode() { Core.ClearSafeMode(); Emit("info", "Auto claiming resumed"); }

    /// <summary>Called four times a second on the UI thread.</summary>
    public void Tick(bool playing, EarReading ear, bool owner, bool inCall, bool attention)
    {
        var now = DateTime.UtcNow;
        var handoffPeers = HandoffPeers();
        var remotePin = RemotePin(now);
        if (inCall && !wasInCall) MediaControl.InvalidateResume();
        wasInCall = inCall;
        if (claimCancellation != null && automaticClaim)
        {
            if (AutoOff) CancelClaim("automatic switching paused");
            else if (inCall != claimForCall) CancelClaim("call state changed");
            else if (remotePin != null) CancelClaim("earbuds pinned to another device");
            else if ((ear.Trusted && ear.Ear == Ear.None) || handoffPeers.Any(p => p.SameEarbuds && p.Owner &&
                p.Ear == Ear.None && (now - (p.ReportAt ?? p.SeenAt)).TotalSeconds < 5)) CancelClaim("earbuds removed");
        }
        var names = PeerInfos().Select(p => p.Name).ToHashSet();
        foreach (var n in names.Except(knownPeers)) Emit("peer", $"{n} joined");
        foreach (var n in knownPeers.Except(names)) Emit("peer", $"{n} went quiet");
        knownPeers = names;

        if (AutoOff != wasOff)
        {
            wasOff = AutoOff;
            Log.Write(AutoOff ? $"handoff: automatic switching {(cfg.AutoSwitch ? "paused" : "off")}" : "handoff: automatic switching on");
        }
        if (AutoOff) { Core.Pinned = false; return; }

        DateTime? confirmedRelease = null;
        lock (gate)
        {
            foreach (var peer in handoffPeers.Where(peer => peer.SameEarbuds && !peer.Owner))
                if (peerReleases.TryGetValue(peer.Name, out var release) && (confirmedRelease == null || release.At > confirmedRelease))
                    confirmedRelease = release.At;
        }
        var input = new HandoffInput(now, playing, ear, owner, inCall, handoffPeers, AutoGate(), false, attention, remotePin, confirmedRelease);
        var list = Core.Tick(input);
        if (Core.Phase != lastPhase || list.Count > 0)
        {
            var acts = string.Join("; ", list.Select(a => a.ToString()));
            Log.Write($"sm: {(lastPhase is HandoffPhase lp ? PhaseText.Raw(lp) : "start")} -> {PhaseText.Raw(Core.Phase)} {Core.Describe(input, cfg.Earbuds)}"
                      + (acts.Length == 0 ? "" : $" actions=[{acts}]"));
            lastPhase = Core.Phase;
        }
        if (Core.HoldReason != lastHold)
        {
            if (Core.HoldReason is string h) Log.Write($"hold: not taking the {cfg.EarbudsShort}: {h}");
            lastHold = Core.HoldReason;
        }
        if (owner && Core.Pending == null && unconfirmedCallRoute is bool call && nextRouteCheck <= DateTime.UtcNow)
        {
            nextRouteCheck = DateTime.UtcNow.AddSeconds(2);
            if (bt.SelectedRoute(call) == (call ? "call output" : "stereo output") &&
                (call || !cfg.IsBuds || bt.SelectedStereo(bt.NameFilter)))
            {
                ClearFailure();
                Run(Core.ClaimFinished(true, false, null, now));
                Log.Write("claim: late audio route verified");
            }
        }
        Run(list);
    }
}
