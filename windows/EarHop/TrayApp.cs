using System.Diagnostics;
using System.Reflection;
using System.Text;
using System.Text.Json;
using System.Windows.Forms.Integration;
using EarHop.Win.UI;

namespace EarHop.Win;

/// <summary>The tray icon and the main loop: four times a second it reads the local facts (playing, call, earbuds
/// connected here), runs the controller, and sends this PC's status at least once a second and at once on a change.
/// A left click opens the Fluent flyout, a right click a short menu; Settings is a Fluent window.</summary>
sealed class TrayApp : ApplicationContext
{
    private Config cfg;
    private readonly bool preview;
    private readonly PortalEdges? portalEdges;
    private readonly CancellationTokenSource signInStop = new();
    private Task? signInWork;
    private bool HoldingAtSignIn => signInWork is { IsCompleted: false };
    private string? lastPinnedProfile;
    private DateTime lastPinSent;
    private (string Profile, string? To)? pendingRelease;
    private (byte[] Data, DateTime Expires, DateTime Next)? airPodsReleaseRepeat;
    private readonly NotifyIcon icon;
    private readonly System.Windows.Forms.Timer timer = new() { Interval = 250 };
    private readonly AudioMonitor audio = new();
    private readonly BtAudio bt = new();
    private readonly BudsLink buds = new();
    private readonly AirPodsLink airPods = new();
    private readonly ConversationVolume conversation = new();
    public WindowsAudio WindowsAudio { get; } = new();
    public AirPodsMicrophone AirPodsMicrophone { get; }
    private readonly NetCheck net = new();
    public NetCheck Net => net;
    private string lastBattKey = "";
    private string? lastAirPodsBattery;
    private DateTime lastAirPodsBatterySentAt;
    private DateTime autoCheckedAt = DateTime.MinValue;
    private EarReading reading = EarReading.Unknown;
    private readonly UdpLink link;
    private readonly BleWatch ble;
    private readonly BleAdvert bleOut;
    private readonly ClipSync clip;
    private readonly Controller controller;
    private readonly ClipboardWindow clipWindow;
    private int seq;
    private DateTime lastSent = DateTime.MinValue;
    private string lastKey = "";
    private bool owner;
    private DateTime ownerCheckedAt = DateTime.MinValue;
    private bool known;
    private DateTime knownCheckedAt = DateTime.MinValue;
    private int ticks;
    private string? lastFileShown;
    private readonly List<(string Time, string Kind, string Text)> events = new();
    private readonly Dictionary<string, string> kinds = new();
    private DateTime lastHello = DateTime.MinValue;
    private HashSet<string> helloPeers = new();
    private HashSet<string> selectionPeers = new();
    private EarbudSelection? lastSentEarbuds;
    private DateTime earbudsSentAt = DateTime.MinValue;
    private Flyout? flyout;
    private DateTime flyoutClosedAt = DateTime.MinValue;
    private SettingsWindow? settings;
    public static readonly string Version = Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "1.4.0";

    // What the windows read.
    public Config Cfg => cfg;
    public Controller Controller => controller;
    public ClipSync Clip => clip;
    public bool Owner => owner;
    public bool CanPin => owner && cfg.LiveMode && !controller.AutoOff && controller.Core.Pending == null
        && controller.Core.Phase != HandoffPhase.CallPriority;
    public bool IsPinned => owner && controller.Core.Pinned;

    public void TogglePin()
    {
        if (!IsPinned && !CanPin) return;
        controller.Core.Pinned = !IsPinned;
        Log.Write(controller.Core.Pinned ? $"handoff: {cfg.EarbudsShort} pinned to this PC" : $"handoff: {cfg.EarbudsShort} unpinned");
        flyout?.Refresh();
    }
    public bool Playing => audio.Playing;
    public bool InCall => audio.InCall;
    public bool EarbudsKnown => known;
    public string? LastClipEvent { get; private set; }
    public DateTime LastClipEventAt { get; private set; }
    private (string Text, string Sender, DateTime At, long Stamp)? peerBattery;
    private DateTime lastBattAt;
    public int BudsCaseLevel { get; private set; } = -1;
    public bool LiveBudsBattery => owner && buds.Open && buds.State.BatteryAge(DateTime.UtcNow) != null;
    private string? peerAirPodsBattery;
    private CaseBattery? airPodsCase;
    private (int Level, bool Exact)? lastCaseKey;
    private DateTime lastCaseSentAt;
    public BudsLink Buds => buds;
    public AirPodsLink AirPods => airPods;
    public EarReading Reading => reading;
    /// <summary>Battery text: from this PC's own Buds channel when it is open, else from the device that holds them.</summary>
    private bool AirPodsConnected => !cfg.IsBuds && (owner || controller.OwnerProfile("airpods") != null);
    public AirPodsBattery? DirectAirPodsBattery =>
        owner && !cfg.IsBuds && airPods.Battery is { } battery
        && (battery.Left != null || battery.Right != null || battery.Case != null) ? battery : null;
    public CaseBattery? AirPodsCaseFallback => AirPodsConnected ? airPodsCase : null;
    public string? LastBattery
    {
        get
        {
            if (cfg.IsBuds)
            {
                if (LiveBudsBattery) return BattText(buds.State with { BattCase = BudsCaseLevel });
                return !owner && peerBattery is { } b && (DateTime.UtcNow - b.At).TotalMinutes < 10 &&
                    controller.BudsBatteryOwner(b.Sender) ? b.Text : null;
            }
            if (DirectAirPodsBattery is { } exact)
            {
                if (exact.Case == null && AirPodsCaseFallback is { } previous)
                    return $"{exact.Display()}, Case {(previous.Exact ? "last reported " : "about ")}{previous.Level}%";
                return exact.Display();
            }
            var earbuds = ble.AirPodsBattery ?? peerAirPodsBattery;
            if (!AirPodsConnected) return null;
            if (airPodsCase is not { } reading) return earbuds;
            return earbuds == null ? $"Case {reading.Level}%" : $"{earbuds}, Case {reading.Level}%";
        }
    }
    public static string BattText(BudsProtocol.State s)
    {
        string P(string l, int v, bool ch) => v >= 0 ? $"{l} {v}%{(ch ? " charging" : "")}" : "";
        return string.Join(", ", new[] { P("Left", s.BattL, s.ChargeL), P("Right", s.BattR, s.ChargeR), P("Case", s.BattCase, s.CaseLive && s.ChargeCase) }.Where(x => x.Length > 0));
    }

    public TrayApp(Config cfg, bool preview = false, bool atLogin = false)
    {
        this.cfg = cfg;
        this.preview = preview;
        AirPodsMicrophone = new AirPodsMicrophone(airPods);
        Log.Write($"EarHop for Windows {Version} start dev={cfg.DeviceName} earbuds={cfg.Earbuds}");
        Fluent.Start(cfg.IsBuds, cfg.Theme);
        NameBook.Shared.Setup(cfg.Secret, cfg.KnownDevices);
        NameBook.Shared.Changed += all => { this.cfg.KnownDevices = all.Where(n => n is not ("mac" or "phone" or "tab")).ToList(); this.cfg.Save(); };
        bt.NameFilter = cfg.EarbudsName;
        buds.NameFilter = cfg.BudsName;
        icon = new NotifyIcon { Icon = AppIcon(), Text = "EarHop", Visible = true };
        icon.MouseUp += (_, e) =>
        {
            if (e.Button == MouseButtons.Left) ToggleFlyout();
            else if (e.Button == MouseButtons.Right) ShowMenu();
        };
        icon.BalloonTipClicked += (_, _) => { if (lastFileShown is string f && File.Exists(f)) Process.Start("explorer.exe", $"/select,\"{f}\""); };

        link = new UdpLink(cfg.Secret, cfg.DeviceName);
        ble = new BleWatch(cfg.Secret, cfg.DeviceName);
        bleOut = new BleAdvert(cfg.Secret);
        controller = new Controller(cfg, bt);
        controller.Nudge = stop => this.cfg.IsBuds ? buds.OpenChannel("claim", stop) : Task.FromResult(false);
        controller.BeforeRelease = () => { buds.Suspend(5); AirPodsMicrophone.Stop(); airPods.Suspend(); WindowsAudio.Stop(); };
        controller.ConfirmedRelease = (profile, to) =>
        {
            pendingRelease = (profile, to);
            ownerCheckedAt = DateTime.MinValue;
        };
        controller.BeforeManualClaim = async () =>
        {
            signInStop.Cancel();
            if (signInWork is { } work) await work;
        };
        buds.OnState += state =>
        {
            if (state.BattCase >= 0 && (state.CaseLive || BudsCaseLevel < 0)) BudsCaseLevel = state.BattCase;
            if (flyout is { } f) f.Dispatcher.BeginInvoke(new Action(f.Refresh));
        };
        airPods.Changed += OnAirPodsChanged;
        airPods.Conversation += level =>
        {
            if (level is 8 or 9 || owner && !this.cfg.IsBuds && airPods.Value(AirPodsSetting.ConversationAwareness) == 1)
                conversation.Report(level, this.cfg.ConversationMediaPercent, this.cfg.AirPodsName);
        };
        clip = new ClipSync(cfg, link);
        if (!preview) portalEdges = new PortalEdges(clip, KindOf, () => this.cfg.Theme);
        clip.BlePeers = () => ble.Peers();
        Wire();
        clipWindow = new ClipboardWindow(() => clip.ClipboardChanged());
        timer.Tick += (_, _) => Tick();

        if (preview) return;
        if (atLogin && cfg.StartAtLogin && cfg.KeepEarbudsDisconnectedAtLogin)
        {
            var targets = new[] { ("AirPods", cfg.AirPodsName), ("Galaxy Buds", cfg.BudsName) };
            var stop = signInStop.Token;
            signInWork = Task.Run(() => KeepEarbudsDisconnectedAtSignIn(targets, stop));
        }
        _ = MediaControl.WarmUp();
        if (cfg.Secret.Length == 0)
        {
            Notify("EarHop needs the pairing secret", "Paste the pairing link from the Mac or Android app on the Pairing page.");
            Post(() => ShowSettings("Pairing"));
        }
        else StartLinks();
        timer.Start();
        SendTo.Ensure();
        Startup.Apply(cfg.StartAtLogin);
    }

    private void Wire()
    {
        link.OnStatus += s => controller.Receive(s, "wifi");
        link.OnDuplicate += d => Post(() => Notify("Two devices share a name", $"Two devices are both named \"{d}\". Give each device its own name."));
        link.OnRejected += d => Post(() => Notify("Secret does not match", $"Packets from {DeviceNames.Pretty(d)} were refused: it uses a different secret. Pair it again."));
        ble.OnStatus += s => controller.Receive(s, "ble");
        controller.OnEvent += (kind, text) =>
        {
            lock (events) { events.Add(($"{DateTime.Now:t}", kind, text)); if (events.Count > 60) events.RemoveAt(0); }
            if (kind is "claim" or "release" && !text.StartsWith("would")) Notify(kind == "claim" ? $"{cfg.EarbudsShort} here" : $"{cfg.EarbudsShort} released", Capital(text));
        };
        clip.OnEvent += t => { LastClipEvent = t; LastClipEventAt = DateTime.UtcNow; icon.Text = Trim("EarHop: " + t); };
        clip.OnNotify += Notify;
        clip.OnFileReceived += (path, from) =>
        {
            lastFileShown = path;
            Notify($"{Path.GetFileName(path)} from {DeviceNames.Pretty(from)}", "Saved in your Received files folder. Click to show it in File Explorer.");
        };
        clip.OnControl += Control;
        clip.Diagnostics = Diagnostics;
    }

    private bool started;
    private void StartLinks()
    {
        if (started || preview) return;
        started = true;
        link.Start();
        ble.Start();
        clip.Start();
        PipeServer.Start(paths => Post(() => PickAndSend(paths, null)));
    }

    private readonly SynchronizationContext ui = SynchronizationContext.Current ?? new WindowsFormsSynchronizationContext();
    private void Post(Action a) => ui.Post(_ => a(), null);

    private static string Trim(string s) => s.Length > 63 ? s[..63] : s;
    private static string Capital(string s) => s.Length == 0 ? s : char.ToUpperInvariant(s[0]) + s[1..];

    // MARK: control messages (hello, batt)

    private void Control(ClipItem item)
    {
        try
        {
            switch (item.Kind)
            {
                case "earbuds-pin":
                    controller.ReceivePin(item);
                    break;
                case HandoffRelease.AirPods:
                case HandoffRelease.Buds:
                    controller.ReceiveRelease(item);
                    break;
                case EarbudSelection.Kind:
                    if (EarbudSelection.Decode(Encoding.UTF8.GetString(item.Data), Proto.NowMs()) is { } selection &&
                        selection.NewerThan(cfg.SharedEarbuds))
                    {
                        cfg.SharedEarbuds = selection;
                        cfg.Save();
                        Log.Write($"earbuds: shared selection {selection.Choice} received from {item.Dev}");
                    }
                    break;
                case "hello":
                    using (var d = JsonDocument.Parse(item.Data))
                        if (d.RootElement.TryGetProperty("type", out var t) && t.GetString() is string k && k.Length > 0)
                        {
                            if (!kinds.TryGetValue(item.Dev, out var old) || old != k) Log.Write($"hello: {item.Dev} is a {k}");
                            kinds[item.Dev] = k;
                        }
                    break;
                case "airpods-case":
                    if (CaseBattery.Decode(Encoding.UTF8.GetString(item.Data), Proto.NowMs()) is { } reading &&
                        reading.NewerThan(airPodsCase)) airPodsCase = reading;
                    break;
                case "batt":
                    var p = Encoding.UTF8.GetString(item.Data).Split(',');
                    if (p.Length < 6) break;
                    string? profile = p.Length > 6 ? p[6] : controller.PeerProfile(item.Dev);
                    if (profile != cfg.Earbuds) break;
                    string Part(string label, string v, string ch) => int.TryParse(v, out var n) && n is >= 0 and <= 100 ? $"{label} {n}%{(ch == "1" ? " charging" : "")}" : "";
                    if (cfg.IsBuds)
                    {
                        long age = 0;
                        if (p.Length > 7 && (!long.TryParse(p[7], out age) || age is < 0 or >= 600_000)) break;
                        if (p.Length > 7 && ClockGuard.Shared.Offset(item.Dev) is long offset)
                            age += Math.Max(0, Proto.NowMs() - (item.Ts - offset));
                        if (age >= 600_000) break;
                        if (peerBattery is { } previous)
                        {
                            if (previous.Sender == item.Dev && previous.Stamp > item.Ts) break;
                            if (!controller.BudsBatteryOwner(item.Dev) && controller.BudsBatteryOwner(previous.Sender)) break;
                        }
                        bool caseLive = p.Length > 8 && p[8] == "1";
                        if (int.TryParse(p[2], out var caseLevel) && caseLevel is >= 0 and <= 100 && (caseLive || p.Length <= 8 || BudsCaseLevel < 0))
                            BudsCaseLevel = caseLevel;
                        var parts = new[] { Part("Left", p[0], p[3]), Part("Right", p[1], p[4]), Part("Case", BudsCaseLevel.ToString(), caseLive ? p[5] : "0") };
                        string levels = string.Join(", ", parts.Where(x => x.Length > 0));
                        if (levels.Length > 0)
                            peerBattery = ($"{levels} · Last reported by {DeviceNames.Pretty(item.Dev)}", item.Dev, DateTime.UtcNow.AddMilliseconds(-age), item.Ts);
                    }
                    else
                    {
                        var earbuds = new[] { Part("Left", p[0], p[3]), Part("Right", p[1], p[4]) }.Where(x => x.Length > 0);
                        peerAirPodsBattery = string.Join(", ", earbuds);
                        if (peerAirPodsBattery.Length == 0) peerAirPodsBattery = null;
                    }
                    break;
            }
        }
        catch (Exception e) { Log.Write($"control {item.Kind}: {e.Message}"); }
    }

    public string KindOf(string dev) => kinds.TryGetValue(dev, out var k) ? k : dev;

    /// <summary>Tells the other devices this is a Windows PC (for its icon there): at start, when a device joins and
    /// every 10 minutes (Devices.swift).</summary>
    private void SendHello(string? to)
    {
        var data = JsonSerializer.SerializeToUtf8Bytes(new SortedDictionary<string, string> { ["app"] = "windows", ["type"] = "windows", ["version"] = Version });
        clip.SendControl("hello", data, to);
        if (to == null) lastHello = DateTime.UtcNow;
    }

    // MARK: loop

    private static async Task KeepEarbudsDisconnectedAtSignIn((string Label, string Filter)[] targets, CancellationToken stop)
    {
        var pairs = targets.Where(pair => !string.IsNullOrWhiteSpace(pair.Filter))
            .GroupBy(pair => pair.Filter, StringComparer.OrdinalIgnoreCase).Select(group => group.First())
            .Select(pair => (pair.Label, Audio: new BtAudio { NameFilter = pair.Filter })).ToArray();
        var lastAttempt = new Dictionary<string, TimeSpan>();
        var clock = Stopwatch.StartNew();
        var window = TimeSpan.FromSeconds(30);
        Log.Write("sign-in: holding automatic earbud connections");
        try
        {
            while (clock.Elapsed < window)
            {
                foreach (var (label, audio) in pairs)
                {
                    stop.ThrowIfCancellationRequested();
                    var elapsed = clock.Elapsed;
                    if (elapsed >= window || (lastAttempt.TryGetValue(label, out var last) && elapsed - last < TimeSpan.FromSeconds(5))) continue;
                    try
                    {
                        if (!audio.Connected()) continue;
                        stop.ThrowIfCancellationRequested();
                        lastAttempt[label] = elapsed;
                        int endpoints = audio.Disconnect();
                        Log.Write($"sign-in: {label} disconnect requested ({endpoints} endpoints accepted)");
                    }
                    catch (Exception e) when (e is not OperationCanceledException)
                    {
                        lastAttempt[label] = elapsed;
                        Log.Write($"sign-in: {label} check failed ({e.GetType().Name})");
                    }
                }
                await Task.Delay(750, stop);
            }
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
        finally { Log.Write("sign-in: earbud hold ended"); }
    }

    private void Tick()
    {
        ticks++;
        ApplySharedEarbuds();
        audio.Tick();
        if (ticks % 2 == 0) _ = MediaControl.FollowPlayback(cfg.OnePlayerAtATime);
        var now = DateTime.UtcNow;
        if ((now - ownerCheckedAt).TotalSeconds >= 0.5)
        {
            ownerCheckedAt = now;
            bool o = !HoldingAtSignIn && bt.Connected();
            if (o != owner) Log.Write($"owner: {owner} -> {o}");
            owner = o;
        }
        if ((now - knownCheckedAt).TotalSeconds >= 5)
        {
            knownCheckedAt = now;
            try { known = bt.Known(); } catch { known = false; }
        }
        bool releasing = controller.Core.Pending == HandoffCore.PendingKind.Release;
        if (ticks % 4 == 0) { buds.Update(owner && !releasing, cfg.IsBuds); net.Tick(); }
        if (!HoldingAtSignIn && (now - autoCheckedAt).TotalSeconds >= 2) { autoCheckedAt = now; AutoEarbuds(); }
        bool attention = Native.IdleSeconds() < 30;
        if (cfg.Secret.Length == 0) return;
        if (!cfg.LiveMode) controller.Core.Pinned = false;
        airPods.Update(owner && !releasing && !cfg.IsBuds ? cfg.AirPodsName : null);
        AirPodsMicrophone.Update(cfg);
        conversation.Tick(owner && !cfg.IsBuds && airPods.Ready);
        WindowsAudio.Update(cfg, owner && !cfg.IsBuds && controller.Core.Phase != HandoffPhase.ReleasePending);
        reading = cfg.IsBuds ? buds.Reading : AirPodsReading;
        if (audio.InCall && buds.FitActive) buds.CancelFit();
        bool holding = HoldingAtSignIn;
        if (!holding) controller.Tick(audio.Playing, reading, owner, audio.InCall, attention);
        if (ticks % 2 == 0) clip.Tick();

        var st = new Status(cfg.DeviceName, Proto.NowMs(), 0, !holding && controller.Core.AdvertisedPlaying(audio.Playing),
                            !holding && reading.Trusted ? reading.Ear : Ear.Unknown, !holding && owner,
                            !holding && audio.InCall, cfg.Earbuds, attention);
        string key = $"{st.Playing}{st.Owner}{st.Call}{st.Att}{st.Prof}{st.Ear}";
        bool released = !st.Owner && pendingRelease is { } pending && pending.Profile == st.Prof;
        if (released || key != lastKey || (now - lastSent).TotalSeconds >= 1)
        {
            lastKey = key;
            lastSent = now;
            seq++;
            // Portal uses the signed LAN heartbeat for address discovery even when this PC follows BLE for handoffs.
            if (!cfg.BluetoothOnlyHandoff || cfg.EdgeSharing && cfg.ClipSync && cfg.ClipReceive) link.Send(st with { Seq = seq });
        }
        if (started) bleOut.Update(st with { Seq = seq });
        if (released && pendingRelease is { } confirmed)
        {
            byte[] data = Proto.Encode(st with { Seq = seq }, cfg.Secret);
            if (confirmed.Profile == "airpods")
            {
                clip.SendControl(HandoffRelease.AirPods, data, null);
                airPodsReleaseRepeat = (data, now.AddSeconds(3), now.AddSeconds(1));
            }
            else if (confirmed.To is { } next) clip.SendControl(HandoffRelease.Buds, data, next);
        }
        pendingRelease = null;
        if (airPodsReleaseRepeat is { } repeat)
        {
            if (repeat.Expires <= now || st.Owner || st.Prof != "airpods" || controller.OwnerPeer("airpods") != null)
                airPodsReleaseRepeat = null;
            else if (now >= repeat.Next)
            {
                clip.SendControl(HandoffRelease.AirPods, repeat.Data, null);
                airPodsReleaseRepeat = (repeat.Data, repeat.Expires, now.AddSeconds(1));
            }
        }
        SharePin(now);
        if (ticks % 4 == 0)
        {
            ShareAirPodsCase(now);
            ShareBattery(now);
            ShareAirPodsBattery(now);
            var phase = controller.Stage ?? PhaseText.Label(controller.Core.Phase);
            icon.Text = Trim($"EarHop: {phase}");
            var reachable = clip.Devices().ToHashSet();
            foreach (var d in reachable.Except(helloPeers)) SendHello(d);
            helloPeers = reachable;
            if ((now - lastHello).TotalMinutes >= 10 && reachable.Count > 0) SendHello(null);
            var selectionTargets = clip.DeviceControlPeers();
            if (cfg.SharedEarbuds is { } selection && selectionTargets.Count > 0 &&
                (selection != lastSentEarbuds || !selectionTargets.IsSubsetOf(selectionPeers) || (now - earbudsSentAt).TotalSeconds >= 30))
            {
                lastSentEarbuds = selection;
                earbudsSentAt = now;
                clip.SendControl(EarbudSelection.Kind, Encoding.UTF8.GetBytes(selection.Encode()), null);
            }
            selectionPeers = selectionTargets;
        }
    }

    private void SharePin(DateTime now)
    {
        string? profile = IsPinned ? cfg.Earbuds : null;
        if (lastPinnedProfile != null && lastPinnedProfile != profile)
            clip.SendControl("earbuds-pin", Encoding.UTF8.GetBytes($"{lastPinnedProfile},0"), null);
        if (profile != null && (profile != lastPinnedProfile || (now - lastPinSent).TotalSeconds >= 5))
        {
            clip.SendControl("earbuds-pin", Encoding.UTF8.GetBytes($"{profile},1"), null);
            lastPinSent = now;
        }
        lastPinnedProfile = profile;
    }

    private EarReading AirPodsReading => airPods.Reading.Trusted ? airPods.Reading : ble.AirPodsReading;

    private void OnAirPodsChanged()
    {
        if (cfg.IsBuds || !owner || cfg.Secret.Length == 0) return;
        var next = AirPodsReading;
        if (next != reading)
        {
            reading = next;
            controller.Tick(audio.Playing, reading, owner, audio.InCall, Native.IdleSeconds() < 30);
        }
        flyout?.Refresh();
    }

    /// <summary>Automatic earbuds (main.swift detectEarbuds): the pair connected to this PC, else the pair the device
    /// that holds the earbuds reports.</summary>
    private void AutoEarbuds()
    {
        if (cfg.EarbudsChoice != "auto" || controller.Core.Phase is HandoffPhase.ClaimPending or HandoffPhase.ReleasePending) return;
        string? want = null;
        try
        {
            if (new BtAudio { NameFilter = cfg.BudsName }.Connected()) want = "buds";
            else if (new BtAudio { NameFilter = cfg.AirPodsName }.Connected()) want = "airpods";
        }
        catch { }
        want ??= controller.OwnerProfile();
        if (want != null && want != cfg.Earbuds)
        {
            Log.Write($"earbuds: automatic, now {want}");
            Update(c => c.Earbuds = want);
            Fluent.Apply(cfg.IsBuds, cfg.Theme);
            flyout?.Refresh();
        }
    }

    /// <summary>Sends the Buds' battery to the other devices while this PC holds them, like the Mac ("batt").</summary>
    private void ShareBattery(DateTime now)
    {
        var s = buds.State;
        if (!cfg.IsBuds || !LiveBudsBattery || s.BatteryAge(now) is not long age)
        {
            lastBattKey = "";
            return;
        }
        var key = $"{s.BattL},{s.BattR},{BudsCaseLevel},{(s.ChargeL ? 1 : 0)},{(s.ChargeR ? 1 : 0)},{(s.CaseLive && s.ChargeCase ? 1 : 0)},buds";
        var signature = $"{key},{s.CaseLive}";
        if (signature == lastBattKey && (now - lastBattAt).TotalSeconds < 60) return;
        lastBattKey = signature;
        lastBattAt = now;
        clip.SendControl("batt", Encoding.UTF8.GetBytes($"{key},{age},{(s.CaseLive ? 1 : 0)}"), null);
    }

    private void ShareAirPodsCase(DateTime now)
    {
        if (!AirPodsConnected) { lastCaseKey = null; return; }
        var local = owner ? airPods.ExactCase ?? ble.AirPodsCase : ble.AirPodsCase;
        if (local != null && local.NewerThan(airPodsCase)) airPodsCase = local;
        if (airPodsCase is not { } reading) return;
        var key = (reading.Level, reading.Exact);
        if (lastCaseKey == key && (now - lastCaseSentAt).TotalSeconds < 60) return;
        lastCaseKey = key;
        lastCaseSentAt = now;
        clip.SendControl("airpods-case", Encoding.UTF8.GetBytes(reading.Encode()), null);
    }

    private void ShareAirPodsBattery(DateTime now)
    {
        if (DirectAirPodsBattery is not { } battery) { lastAirPodsBattery = null; return; }
        string key = battery.Encode();
        if (key == lastAirPodsBattery && (now - lastAirPodsBatterySentAt).TotalSeconds < 30) return;
        lastAirPodsBattery = key;
        lastAirPodsBatterySentAt = now;
        clip.SendControl("batt", Encoding.UTF8.GetBytes(key + ",airpods"), null);
    }

    // MARK: windows

    public void ShowFlyout() { if (flyout == null) ToggleFlyout(); }

    private void ToggleFlyout()
    {
        if (flyout != null) { flyout.Close(); return; }
        // The click on the icon took the focus from the open flyout and closed it already: that click means close.
        if ((DateTime.UtcNow - flyoutClosedAt).TotalMilliseconds < 350) return;
        try
        {
            // A local reference: the flyout can lose the focus and close while it opens, which clears the field
            // (that was the NullReferenceException in ToggleFlyout).
            var f = new Flyout(this);
            flyout = f;
            ElementHost.EnableModelessKeyboardInterop(f);
            f.Closed += (_, _) => { if (flyout == f) flyout = null; flyoutClosedAt = DateTime.UtcNow; };
            f.SizeChanged += (_, _) => f.PlaceNearTray();
            f.Left = -10000;
            f.Show();
            if (!f.IsVisible) return;
            f.PlaceNearTray();
            Native.SetForegroundWindow(new System.Windows.Interop.WindowInteropHelper(f).Handle);
            f.Activate();
        }
        catch (Exception e) { Log.Write($"flyout: {e}"); flyout = null; }
    }

    private System.Windows.Window? menuHost;
    private void ShowMenu()
    {
        // A WPF menu needs a focused window to close when you click elsewhere: an invisible one anchors it.
        menuHost ??= new System.Windows.Window { WindowStyle = System.Windows.WindowStyle.None, ShowInTaskbar = false, Width = 0, Height = 0, AllowsTransparency = true, Background = System.Windows.Media.Brushes.Transparent, Topmost = true };
        var m = new System.Windows.Controls.ContextMenu { FontFamily = Fluent.Font, Placement = System.Windows.Controls.Primitives.PlacementMode.MousePoint };
        void Item(string text, Action a, bool enabled = true)
        {
            var i = new System.Windows.Controls.MenuItem { Header = text, IsEnabled = enabled };
            i.Click += (_, _) => a();
            m.Items.Add(i);
        }
        string phase = controller.Stage ?? PhaseText.Label(controller.Core.Phase);
        Item($"{phase}{(owner ? $", {cfg.EarbudsShort} here" : "")}", () => { }, false);
        m.Items.Add(new System.Windows.Controls.Separator { Margin = new System.Windows.Thickness(4, 2, 4, 2) });
        Item($"Take {cfg.EarbudsShort}", () => controller.ClaimNow(), !owner);
        Item($"Release {cfg.EarbudsShort}", () => controller.ReleaseNow(), owner);
        if (CanPin || IsPinned) Item(IsPinned ? $"Unpin {cfg.EarbudsShort}" : $"Pin {cfg.EarbudsShort} to this PC", TogglePin);
        Item(cfg.AutoSwitch ? "Turn automatic switching off" : "Turn automatic switching on", () => Update(c => c.AutoSwitch = !c.AutoSwitch));
        Item("Send clipboard now", () => clip.SendNow());
        Item("Send files...", () => ChooseFiles());
        m.Items.Add(new System.Windows.Controls.Separator { Margin = new System.Windows.Thickness(4, 2, 4, 2) });
        Item("Settings", () => ShowSettings());
        Item("Quit EarHop", Quit);
        m.Closed += (_, _) => menuHost?.Hide();
        menuHost.Left = System.Windows.Forms.Cursor.Position.X;
        menuHost.Top = System.Windows.Forms.Cursor.Position.Y;
        menuHost.Show();
        menuHost.Activate();
        m.PlacementTarget = menuHost;
        m.IsOpen = true;
    }

    public void ShowSettings(string page = "General")
    {
        if (settings != null)
        {
            settings.Select(page);
            if (settings.WindowState == System.Windows.WindowState.Minimized) settings.WindowState = System.Windows.WindowState.Normal;
            settings.Activate();
            return;
        }
        settings = new SettingsWindow(this, page);
        ElementHost.EnableModelessKeyboardInterop(settings);
        settings.Closed += (_, _) => settings = null;
        settings.Show();
        settings.Activate();
    }

    public void ChooseFiles(string? to = null)
    {
        using var d = new OpenFileDialog { Multiselect = true, Title = "Send files with EarHop" };
        if (d.ShowDialog() == DialogResult.OK) PickAndSend(d.FileNames, to);
    }

    public void ChoosePortalFiles()
    {
        using var picker = new OpenFileDialog { Multiselect = true, Title = "Send files through a Portal" };
        if (picker.ShowDialog() != DialogResult.OK) return;
        var devices = clip.PortalDevices().ToList();
        if (devices.Count == 0) { Notify("Portal unavailable", "No paired Portal device is reachable over Wi-Fi."); return; }
        var paths = picker.FileNames;
        SendPicker.Open(paths.Length == 1 ? Path.GetFileName(paths[0]) : $"{paths.Length} files", devices, device =>
        {
            if (device != null) clip.SharePortal(device, new EdgeRoute(false, .5), paths, null);
        }, allowAll: false);
    }

    private void PickAndSend(IList<string> paths, string? to)
    {
        var files = paths.Where(File.Exists).ToList();
        Log.Write($"share: {files.Count} file(s) to send");
        if (files.Count == 0) { Notify("Not sent", "Folders cannot be sent, only files."); return; }
        if (to != null) { clip.SendFiles(files, new[] { to }); return; }
        var devs = clip.WifiDevices();
        if (devs.Count == 0) { Notify("Not sent", "Files go over Wi-Fi, and no other device is on Wi-Fi right now."); return; }
        string title = files.Count == 1 ? Path.GetFileName(files[0]) : $"{files.Count} files";
        SendPicker.Open(title, devs, dev =>
        {
            Log.Write($"share: sending to {dev ?? "all devices"}");
            clip.SendFiles(files, dev == null ? null : new[] { dev });
        });
    }

    // MARK: settings

    /// <summary>Applies a change to the settings at once and saves them.</summary>
    public void Update(Action<Config> change)
    {
        var c = JsonSerializer.Deserialize<Config>(JsonSerializer.Serialize(cfg))!;
        change(c);
        Apply(c);
    }

    public void SetEarbuds(string kind)
    {
        if (!EarbudSelection.Valid(kind) || cfg.SharedEarbuds?.Choice == kind) return;
        if (kind is "airpods" or "buds" && kind != cfg.Earbuds) controller.CancelClaim("earbud pair changed");
        cfg.SharedEarbuds = new EarbudSelection(kind, Math.Max(Proto.NowMs(), (cfg.SharedEarbuds?.Stamp ?? 0) + 1));
        cfg.Save();
        ApplySharedEarbuds();
    }

    private void ApplySharedEarbuds()
    {
        if (cfg.SharedEarbuds is not { } selection || controller.Core.Pending != null) return;
        var mode = selection.Choice == "auto" ? "auto" : "manual";
        if (mode == cfg.EarbudsMode && (mode == "auto" || selection.Choice == cfg.Earbuds)) return;
        bool pairChanged = mode == "manual" && selection.Choice != cfg.Earbuds;
        Update(c => { c.EarbudsMode = mode; if (mode == "manual") c.Earbuds = selection.Choice; });
        if (pairChanged)
        {
            MediaControl.InvalidateResume();
            controller.ClearFailure();
            controller.Core.Ears.Clear();
            ownerCheckedAt = DateTime.MinValue;
            knownCheckedAt = DateTime.MinValue;
        }
        Fluent.Apply(cfg.IsBuds, cfg.Theme);
        flyout?.Refresh();
    }

    public void PauseSwitching(TimeSpan d)
    {
        controller.PausedUntil = d == TimeSpan.Zero ? DateTime.MinValue : DateTime.UtcNow + d;
        Log.Write(d == TimeSpan.Zero ? "handoff: switching resumed" : $"handoff: switching paused for {d.TotalMinutes:0} min");
    }

    /// <summary>New name or secret: saved, then EarHop restarts so every link uses them (like the Mac).</summary>
    public void ApplyIdentity(string name, string secret) => Update(c => { c.DeviceName = name; c.Secret = secret; });

    private void Apply(Config c)
    {
        bool relink = c.Secret != cfg.Secret || c.DeviceName != cfg.DeviceName;
        bool themeChanged = c.Theme != cfg.Theme;
        bool portalChanged = c.EdgeSharing != cfg.EdgeSharing || c.ClipReceive != cfg.ClipReceive || c.ClipSync != cfg.ClipSync;
        cfg = c;
        cfg.Save();
        bt.NameFilter = cfg.EarbudsName;
        buds.NameFilter = cfg.BudsName;
        controller.Cfg = cfg;
        clip.Cfg = cfg;
        if (portalChanged) clip.InvalidatePortal();
        if (themeChanged) Fluent.Apply(cfg.IsBuds, cfg.Theme);
        if (preview) return;
        Startup.Apply(cfg.StartAtLogin);
        if (relink)
        {
            NameBook.Shared.Setup(cfg.Secret, cfg.KnownDevices);
            if (started)
            {
                Log.Write("settings: name or secret changed, restarting EarHop");
                Program.RestartRequested = true;
                Program.RestartPage = "Pairing";
                ExitThread();
                return;
            }
        }
        if (cfg.Secret.Length > 0) StartLinks();
    }

    public static string PairLink(string secret) => $"earhop://pair?secret={Uri.EscapeDataString(secret)}&port=47474";

    /// <summary>The secret from plain text or from an earhop://pair?secret=...&amp;port=... link.</summary>
    public static string ParseSecret(string s)
    {
        s = s.Trim();
        if (s.StartsWith("earhop://pair", StringComparison.OrdinalIgnoreCase) && Uri.TryCreate(s, UriKind.Absolute, out var u))
        {
            foreach (var part in u.Query.TrimStart('?').Split('&'))
            {
                var kv = part.Split('=', 2);
                if (kv.Length == 2 && kv[0] == "secret") return Uri.UnescapeDataString(kv[1]);
            }
        }
        return s;
    }

    // MARK: facts for the windows

    public string LinkSummary()
    {
        var (w, b) = HeardAges();
        bool wifi = w is < 15, le = b is < 90;
        return wifi && le ? "Wi-Fi and Bluetooth LE" : wifi ? "Wi-Fi" : le ? "Bluetooth LE" : "No device heard";
    }

    public string BleSending => bleOut.State;

    public (double? Wifi, double? Ble) HeardAges()
    {
        double? Age(DateTime t) => t == DateTime.MinValue ? null : (DateTime.UtcNow - t).TotalSeconds;
        return (Age(link.LastHeard), Age(ble.LastHeard));
    }

    public List<(string Time, string Kind, string Text)> RecentEvents()
    {
        lock (events) return events.AsEnumerable().Reverse().ToList();
    }

    public void CopyDiagnostics()
    {
        try { Clipboard.SetText(Diagnostics()); Notify("Diagnostics copied", "Paste them where you need them."); }
        catch (Exception e) { Log.Write($"diag copy: {e.Message}"); }
    }

    public void Quit() => ExitThread();

    private void Notify(string title, string body)
    {
        icon.BalloonTipTitle = title;
        icon.BalloonTipText = body.Length == 0 ? " " : body;
        icon.ShowBalloonTip(5000);
    }

    private string Diagnostics()
    {
        var sb = new StringBuilder();
        sb.AppendLine($"EarHop for Windows {Version} dev={cfg.DeviceName} earbuds={cfg.Earbuds} filter=\"{cfg.EarbudsName}\"");
        sb.AppendLine($"phase {PhaseText.Raw(controller.Core.Phase)} owner {owner} playing {audio.Playing} ({audio.Sources}) call {audio.InCall} auto {!controller.AutoOff} safe {controller.Core.SafeMode}");
        sb.AppendLine($"hold {controller.HoldReason ?? "-"} last failure {controller.LastFailure ?? "-"} earbuds known to Windows {known}");
        sb.AppendLine($"wifi heard {(link.LastHeard == DateTime.MinValue ? "never" : $"{(DateTime.UtcNow - link.LastHeard).TotalSeconds:0} s ago")} ble heard {(ble.LastHeard == DateTime.MinValue ? "never" : $"{(DateTime.UtcNow - ble.LastHeard).TotalSeconds:0} s ago")} clip port {(clip.Listening ? "open" : "closed")}");
        foreach (var p in controller.PeerInfos())
            sb.AppendLine($"peer {p.Name} ({KindOf(p.Name)}) playing={p.Playing} owner={p.Owner} call={p.Call} ear={EarText.Raw(p.Ear)} via={p.Via} age={p.Age}s offset={ClockGuard.Shared.Offset(p.Name)}ms");
        sb.AppendLine("--- log");
        var tail = Log.Tail(600);
        if (tail.Length > 50_000) tail = tail[^50_000..];
        sb.Append(tail);
        return sb.ToString();
    }

    public static Icon AppIcon()
    {
        using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream("EarHop.Win.EarHop.ico");
        return s != null ? new Icon(s, SystemInformation.SmallIconSize) : SystemIcons.Application;
    }

    protected override void ExitThreadCore()
    {
        signInStop.Cancel();
        timer.Stop();
        portalEdges?.Dispose();
        try { flyout?.Close(); settings?.Close(); menuHost?.Close(); } catch { }
        icon.Visible = false;
        clipWindow.Dispose();
        link.Dispose();
        ble.Dispose();
        bleOut.Dispose();
        buds.Dispose();
        AirPodsMicrophone.Dispose();
        airPods.Dispose();
        conversation.Dispose();
        WindowsAudio.Dispose();
        clip.Dispose();
        audio.Dispose();
        Log.Write("EarHop quit");
        base.ExitThreadCore();
    }
}

/// <summary>A hidden window that receives WM_CLIPBOARDUPDATE whenever the clipboard changes.</summary>
sealed class ClipboardWindow : NativeWindow, IDisposable
{
    private readonly Action changed;
    public ClipboardWindow(Action changed)
    {
        this.changed = changed;
        CreateHandle(new CreateParams { Parent = new IntPtr(-3) }); // HWND_MESSAGE: a message-only window
        if (!Native.AddClipboardFormatListener(Handle)) Log.Write("clip: could not watch the clipboard");
    }
    protected override void WndProc(ref Message m)
    {
        if (m.Msg == Native.WmClipboardUpdate) { try { changed(); } catch (Exception e) { Log.Write($"clip: {e.Message}"); } }
        base.WndProc(ref m);
    }
    public void Dispose() { Native.RemoveClipboardFormatListener(Handle); DestroyHandle(); }
}
