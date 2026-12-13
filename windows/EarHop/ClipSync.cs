using System.Drawing.Imaging;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;

namespace EarHop.Win;

/// <summary>Clipboard sync on Windows over Wi-Fi: watches the clipboard, sends text and images to the other devices,
/// applies what arrives, answers with receipts and diagnostics, opens links and saves files (ClipSync in
/// Clipboard.swift). Never logs clipboard contents, only kinds and sizes.</summary>
sealed partial class ClipSync : IDisposable
{
    public const int MaxText = 1024 * 1024;
    public const int MaxImage = 10 * 1024 * 1024;
    private Config cfg;
    private readonly UdpLink link;
    private readonly ClipTcp tcp = new();
    public readonly Receipts Receipts = new();
    private readonly Dictionary<string, (byte[] Frame, string Kind, DateTime At)> outbox = new();
    private readonly List<string> seen = new();
    private readonly Dictionary<string, DateTime> ackedAt = new();
    private readonly object gate = new();
    private readonly SynchronizationContext ui;
    private readonly ClipboardInbox inbox = new();
    private (ClipItem Item, byte[] Frame, HashSet<string> Sent, DateTime NextTry)? pendingAutomatic;
    private volatile string? latestAutomaticId;
    private long lastCopyStamp;
    private uint ownWrite;
    private uint clipboardSequence = Native.GetClipboardSequenceNumber();
    public DateTime PausedUntil = DateTime.MinValue;
    private bool Paused => PausedUntil > DateTime.UtcNow;
    public Func<string> Diagnostics = () => "";
    public event Action<string>? OnEvent;
    public event Action<string, string>? OnNotify; // (title, body)
    public event Action<string, string>? OnFileReceived; // (path, from)
    public event Action<ClipItem>? OnControl;
    public bool Listening => tcp.Listening;
    /// <summary>Bluetooth LE clipboard (service and client) and the devices it can reach now (dev, address).</summary>
    public readonly ClipBle Ble = new();
    public Func<List<(string Dev, ulong Address)>> BlePeers = () => new();

    public ClipSync(Config cfg, UdpLink link)
    {
        this.cfg = cfg;
        this.link = link;
        ui = SynchronizationContext.Current ?? new SynchronizationContext();
        LoadFileHistory();
        LoadPortalReceipts();
    }

    public Config Cfg { set { cfg = value; tcp.Secret = value.Secret; } }

    public void Start()
    {
        tcp.Secret = cfg.Secret;
        tcp.Allowed = link.Allowed;
        tcp.OnLanFrame = (f, address) => Receive(f, fromBluetooth: false, address);
        tcp.AcceptFile = AcceptFile;
        tcp.AcceptPortalFile = AcceptPortalFile;
        tcp.OnFile = (item, path) => ui.Post(_ => FileDone(item, path), null);
        tcp.Start();
        Ble.SelfName = cfg.DeviceName;
        Ble.OnFrame = f => Receive(f, fromBluetooth: true);
        _ = Ble.Start();
    }

    /// <summary>Devices reachable over Wi-Fi now, without this one and the excluded ones (unless named in `only`).</summary>
    private List<(string Dev, IPAddress Host)> Targets(ICollection<string>? only)
    {
        var skip = cfg.ClipExclude.ToHashSet();
        return link.PeerHostsByDev().Where(p => p.Dev != cfg.DeviceName && (only?.Contains(p.Dev) ?? !skip.Contains(p.Dev))).ToList();
    }

    /// <summary>Devices reachable now over Wi-Fi or Bluetooth LE, without this one and the excluded ones.</summary>
    public List<string> Devices() => Targets(null).Select(t => t.Dev).Concat(BleTargets(null).Select(p => p.Dev)).Distinct().OrderBy(x => x, StringComparer.Ordinal).ToList();
    public List<string> WifiDevices() => Targets(null).Select(t => t.Dev).Distinct().ToList();
    public List<string> BleDevices() => BleTargets(null).Select(p => p.Dev).Distinct().ToList();
    public HashSet<string> DeviceControlPeers() => link.PeerHostsByDev().Select(p => p.Dev).Concat(BlePeers().Select(p => p.Dev))
        .Where(dev => dev != cfg.DeviceName).ToHashSet();

    private List<(string Dev, ulong Address)> BleTargets(ICollection<string>? only)
    {
        var skip = cfg.ClipExclude.ToHashSet();
        return BlePeers().Where(p => p.Dev != cfg.DeviceName && (only?.Contains(p.Dev) ?? !skip.Contains(p.Dev))).ToList();
    }

    /// <summary>Sends a frame by the routing rule (ClipRoute): text and small messages over Bluetooth with Wi-Fi as each
    /// device's fallback, images over Wi-Fi. Returns the devices it went to and the links used.</summary>
    private (List<string> Devs, string Via) Deliver(byte[] frame, string kind, ICollection<string>? only, Func<bool>? current = null)
    {
        bool deviceControl = ClipRoute.IsDeviceControl(kind);
        if (deviceControl && only == null) only = DeviceControlPeers();
        bool bluetoothOnly = ClipRoute.IsHandoffControl(kind) && cfg.BluetoothOnlyHandoff;
        var wifi = bluetoothOnly ? new List<(string Dev, IPAddress Host)>() : Targets(only);
        var ble = BleTargets(only);
        var now = DateTime.UtcNow;
        var names = wifi.Select(t => t.Dev).Concat(ble.Select(p => p.Dev)).ToHashSet();
        var route = ClipRoute.Plan(kind, frame.Length, deviceControl ? "both" : cfg.ClipTransport, names,
                                   ble.Where(p => Ble.Health.Usable(p.Dev, now)).Select(p => p.Dev), wifi.Select(t => t.Dev));
        void ViaWifi(string dev)
        {
            // One address per device is enough when it works; try the next ones only after a failure.
            var hosts = wifi.Where(t => t.Dev == dev).Select(t => t.Host).ToList();
            if (hosts.Count > 0) _ = Task.Run(async () => { foreach (var h in hosts) if (current?.Invoke() == false || await tcp.Send(frame, h)) break; });
        }
        if (route.Ble.Count > 0) Ble.Send(frame, ble.Where(p => route.Ble.Contains(p.Dev)).GroupBy(p => p.Dev).Select(g => g.First()), kind is "text" or "link" or HandoffRelease.Buds, ViaWifi, current);
        foreach (var d in route.Wifi) ViaWifi(d);
        var devs = route.Ble.Concat(route.Wifi).Distinct().ToList();
        string via = route.Ble.Count > 0 && route.Wifi.Count > 0 ? "Bluetooth and Wi-Fi" : route.Ble.Count > 0 ? "Bluetooth" : "Wi-Fi";
        return (devs, via);
    }

    public void SendControl(string kind, byte[] data, string? to)
    {
        var item = new ClipItem(ClipCodec.NewId(), cfg.DeviceName, kind, "application/octet-stream", Proto.NowMs(), data, to ?? "");
        if (ClipCodec.Encode(item, cfg.Secret) is not byte[] frame) return;
        Remember(item.Id);
        Deliver(frame, kind, to == null ? null : new[] { to });
    }

    /// <summary>Called twice a second: quiet retries for devices that did not confirm, and give-ups after 60 s.</summary>
    public void Tick()
    {
        TickPortal();
        var now = DateTime.UtcNow;
        ClipboardChanged();
        if (pendingAutomatic is { } pending && pending.NextTry <= now)
        {
            if (!cfg.ClipSync || !cfg.ClipAuto || Proto.NowMs() - pending.Item.Ts >= ClipCodec.MaxAgeMs) DiscardAutomatic();
            else if (!Paused)
            {
                pendingAutomatic = (pending.Item, pending.Frame, pending.Sent, now.AddSeconds(1));
                TrySendCopy(pending.Item, pending.Frame, pending.Sent);
            }
        }
        foreach (var (id, devs) in Receipts.Due(now))
        {
            if (!outbox.TryGetValue(id, out var o)) continue;
            bool automatic = id == latestAutomaticId;
            if (automatic && (Paused || !cfg.ClipSync || !cfg.ClipAuto)) continue;
            Deliver(o.Frame, o.Kind, devs, automatic ? () => id == latestAutomaticId : null);
            Log.Write($"clip: no receipt from {string.Join(", ", devs)} yet, sending again");
        }
        foreach (var (id, o) in outbox.ToList())
        {
            if ((now - o.At).TotalSeconds < Receipts.GiveUp) continue;
            outbox.Remove(id);
            var st = Receipts.State(id, now);
            if (st.Failed.Count > 0) Log.Write($"clip: not delivered to {string.Join(", ", st.Failed)} (no receipt in 60 s)");
        }
    }

    // MARK: sending

    /// <summary>The clipboard changed (WM_CLIPBOARDUPDATE). Sends it when automatic sending is on.</summary>
    public void ClipboardChanged()
    {
        if (!ObserveLocalCopy()) return;
        if (!cfg.ClipSync || !cfg.ClipAuto || Paused) return;
        SendCurrent(false);
    }

    private void DiscardAutomatic()
    {
        if (latestAutomaticId is { } previous) { Receipts.Forget(previous); outbox.Remove(previous); }
        latestAutomaticId = null;
        pendingAutomatic = null;
    }

    private bool ObserveLocalCopy()
    {
        uint sequence = Native.GetClipboardSequenceNumber();
        if (sequence == clipboardSequence) return false;
        clipboardSequence = sequence;
        if (sequence == ownWrite) return false;
        inbox.LocalCopy(Proto.NowMs());
        DiscardAutomatic();
        return true;
    }

    private long NextCopyStamp() => lastCopyStamp = Math.Max(Proto.NowMs(), lastCopyStamp + 1);

    /// <summary>"Send clipboard now" from the tray menu, also when automatic sending is off.</summary>
    public void SendNow()
    {
        if (!cfg.ClipSync) { OnEvent?.Invoke("Clipboard sync is off"); return; }
        SendCurrent(true);
    }

    private void SendCurrent(bool manual)
    {
        try
        {
            var data = Clipboard.GetDataObject();
            if (data == null) return;
            if (!cfg.ClipSensitive && (data.GetDataPresent("ExcludeClipboardContentFromMonitorProcessing") || data.GetDataPresent("Clipboard Viewer Ignore")
                || (data.GetData("CanIncludeInClipboardHistory") is MemoryStream m && m.Length >= 4 && BitConverter.ToInt32(m.ToArray(), 0) == 0)))
            {
                Log.Write("clip: skipped an item marked private (password manager)");
                return;
            }
            if (cfg.ClipFiles && Clipboard.ContainsFileDropList())
                QueueFiles(Clipboard.GetFileDropList().Cast<string>(), null, Guid.NewGuid().ToString("D"));
            else if (Clipboard.ContainsText())
            {
                var t = Clipboard.GetText();
                if (t.Length == 0) return;
                if (!manual && cfg.ClipSkipPasswords && PasswordLike.Looks(t)) { Log.Write("clip: skipped text that looks like a password (Skip password-like text is on)"); return; }
                var d = Encoding.UTF8.GetBytes(t);
                if (d.Length > MaxText) { Log.Write($"clip: text too large to send ({d.Length} bytes)"); return; }
                Send("text", "text/plain", d, manual);
            }
            else if (cfg.ClipImages && Clipboard.ContainsImage() && Clipboard.GetImage() is Image img)
            {
                using var ms = new MemoryStream();
                img.Save(ms, ImageFormat.Png);
                img.Dispose();
                if (ms.Length > MaxImage) { Log.Write($"clip: image too large to send ({ms.Length / 1024} KB)"); return; }
                Send("image", "image/png", ms.ToArray(), manual);
            }
            else if (manual) OnEvent?.Invoke("Nothing to send");
        }
        catch (ExternalException e) { Log.Write($"clip: could not read the clipboard ({e.Message})"); }
    }

    private void Send(string kind, string mime, byte[] data, bool manual)
    {
        var item = new ClipItem(ClipCodec.NewId(), cfg.DeviceName, kind, mime, NextCopyStamp(), data,
            After: kind == "text" ? inbox.LastIncomingId : "");
        if (ClipCodec.Encode(item, cfg.Secret) is not byte[] frame) return;
        inbox.LocalCopy(item.Ts, item.Id);
        if (!manual)
        {
            DiscardAutomatic();
            latestAutomaticId = item.Id;
            var sent = new HashSet<string>(StringComparer.Ordinal);
            pendingAutomatic = (item, frame, sent, DateTime.UtcNow.AddSeconds(1));
            if (!TrySendCopy(item, frame, sent)) OnEvent?.Invoke("Waiting for a device to reconnect");
            return;
        }
        if (!TrySendCopy(item, frame)) OnEvent?.Invoke("Not sent, no device in reach");
    }

    private bool TrySendCopy(ClipItem item, byte[] frame, HashSet<string>? sent = null)
    {
        var only = sent == null ? null : Devices().Where(device => !sent.Contains(device)).ToArray();
        if (only is { Length: 0 }) return false;
        var (targets, via) = Deliver(frame, item.Kind, only, sent == null ? null : () => item.Id == latestAutomaticId);
        if (targets.Count == 0) return false;
        sent?.UnionWith(targets);
        Log.Write($"clip: sent {item.Kind} ({item.Data.Length} bytes) to {string.Join(", ", targets)} over {via}");
        Receipts.Track(item.Id, targets, DateTime.UtcNow);
        outbox[item.Id] = (frame, item.Kind, DateTime.UtcNow);
        OnEvent?.Invoke($"Sending {(item.Kind == "text" ? "text" : "an image")}");
        return true;
    }

    /// <summary>Opens a web link on another device ("continue on").</summary>
    public void SendLink(string url, string dev)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var u) || (u.Scheme != "http" && u.Scheme != "https")) { OnEvent?.Invoke("Not a web link"); return; }
        var item = new ClipItem(ClipCodec.NewId(), cfg.DeviceName, "link", "text/uri-list", Proto.NowMs(), Encoding.UTF8.GetBytes(url), dev);
        if (ClipCodec.Encode(item, cfg.Secret) is not byte[] frame) return;
        Remember(item.Id);
        if (Deliver(frame, "link", new[] { dev }).Devs.Count == 0) { OnEvent?.Invoke($"{DeviceNames.Pretty(dev)} is not in reach"); return; }
        Receipts.Track(item.Id, new[] { dev }, DateTime.UtcNow);
        outbox[item.Id] = (frame, "link", DateTime.UtcNow);
        Log.Write($"link: sent to {dev}");
    }

    public void RequestDiagnostics() => SendControl("diag-req", Array.Empty<byte>(), null);

    // MARK: receiving

    private void Remember(string id)
    {
        lock (gate) { seen.Add(id); if (seen.Count > 100) seen.RemoveRange(0, seen.Count - 100); }
    }

    private bool ReceiptDue(string id)
    {
        lock (gate)
        {
            var now = DateTime.UtcNow;
            if (ackedAt.TryGetValue(id, out var at) && (now - at).TotalSeconds < 3) return false;
            ackedAt[id] = now;
            if (ackedAt.Count > 200) foreach (var k in ackedAt.Where(kv => (now - kv.Value).TotalSeconds >= 60).Select(kv => kv.Key).ToList()) ackedAt.Remove(k);
            return true;
        }
    }

    private void Receive(byte[] frame, bool fromBluetooth, IPAddress? address = null)
    {
        if (ClipCodec.Decode(frame, cfg.Secret) is not ClipItem item) return;
        if (ClipRoute.IsHandoffControl(item.Kind) && cfg.BluetoothOnlyHandoff && !fromBluetooth) return;
        bool content = item.Kind is "text" or "image" or "link";
        if (content && !(cfg.ClipSync && cfg.ClipReceive && !Paused)) return;
        if (item.Dev == cfg.DeviceName || !ClockGuard.Shared.Fresh(item.Dev, item.Ts, Proto.NowMs(), ClipCodec.MaxAgeMs)) return;
        if (item.To.Length > 0 && item.To != cfg.DeviceName) return;
        if (PortalProtocol.IsControl(item.Kind))
        {
            if (fromBluetooth || address == null || !link.IsPeerAddress(item.Dev, address) || item.To != cfg.DeviceName ||
                item.Mime != "application/octet-stream") return;
            ui.Post(_ => ReceivePortal(item), null);
            return;
        }
        NameBook.Shared.Add(item.Dev);
        if (item.Kind is "text" or "image")
        {
            ui.Post(_ => Apply(item, fromBluetooth), null);
            return;
        }
        bool dup;
        lock (gate)
        {
            dup = seen.Contains(item.Id);
            if (!dup) { seen.Add(item.Id); if (seen.Count > 100) seen.RemoveRange(0, seen.Count - 100); }
        }
        if (dup)
        {
            if (content && ReceiptDue(item.Id)) ui.Post(_ => SendControl("ack", Encoding.UTF8.GetBytes(item.Id), item.Dev), null);
            return;
        }
        ui.Post(_ =>
        {
            if (ClipRoute.IsHandoffControl(item.Kind) && cfg.BluetoothOnlyHandoff && !fromBluetooth) return;
            switch (item.Kind)
            {
                case "ack":
                    var id = Encoding.UTF8.GetString(item.Data);
                    ConfirmFile(id, item.Dev, !fromBluetooth && address != null && item.To == cfg.DeviceName && link.IsPeerAddress(item.Dev, address));
                    if (Receipts.Ack(id, item.Dev))
                    {
                        var name = DeviceNames.Pretty(item.Dev);
                        string kind = outbox.TryGetValue(id, out var o) ? o.Kind : "copy";
                        Log.Write($"clip: {name} confirmed {kind}");
                        if (kind is "text" or "image") OnEvent?.Invoke($"Ready to paste on {name}");
                    }
                    break;
                case "diag-req":
                    Log.Write($"diag: {item.Dev} asked for diagnostics");
                    SendControl("diag", Encoding.UTF8.GetBytes(Diagnostics()), item.Dev);
                    break;
                case "link":
                    OpenLink(item);
                    break;
                case "clip-stale":
                    if (Receipts.Reject(Encoding.UTF8.GetString(item.Data), item.Dev))
                    {
                        var name = DeviceNames.Pretty(item.Dev);
                        Log.Write($"clip: {name} kept its newer clipboard");
                        OnEvent?.Invoke($"Newer clipboard on {name}");
                    }
                    break;
                case "clip-ping":
                    if (item.To != cfg.DeviceName || item.Data.Length is < 16 or > 36) break;
                    var token = Encoding.ASCII.GetString(item.Data);
                    if (token.All(c => char.IsAsciiHexDigit(c) || c == '-'))
                        SendControl("clip-pong", Encoding.ASCII.GetBytes($"{token}|{(fromBluetooth ? "Bluetooth" : "Wi-Fi")}"), item.Dev);
                    break;
                default:
                    OnControl?.Invoke(item);
                    break;
            }
        }, null);
    }

    private void Apply(ClipItem item, bool fromBluetooth)
    {
        if (!cfg.ClipSync || !cfg.ClipReceive || Paused || (item.Kind == "image" && !cfg.ClipImages)) return;
        ClipboardChanged();
        long now = Proto.NowMs();
        if (!ClockGuard.Shared.Fresh(item.Dev, item.Ts, now, ClipCodec.MaxAgeMs)) return;
        var offset = ClockGuard.Shared.Offset(item.Dev);
        var decision = inbox.Check(item, offset, now);
        if (decision != ClipboardInbox.Decision.Apply)
        {
            if (ReceiptDue(item.Id)) SendControl(decision == ClipboardInbox.Decision.Repeat ? "ack" : "clip-stale", Encoding.UTF8.GetBytes(item.Id), item.Dev);
            return;
        }
        try
        {
            if (item.Kind == "text") Clipboard.SetText(Encoding.UTF8.GetString(item.Data));
            else if (item.Kind == "image" && cfg.ClipImages)
            {
                using var ms = new MemoryStream(item.Data);
                using var img = Image.FromStream(ms);
                Clipboard.SetImage(img);
            }
            else return;
        }
        catch (Exception e) when (e is ExternalException or ArgumentException) { Log.Write($"clip: could not set the clipboard ({e.Message})"); return; }
        ownWrite = Native.GetClipboardSequenceNumber();
        clipboardSequence = ownWrite;
        inbox.DidApply(item, offset, now);
        DiscardAutomatic();
        Log.Write($"clip: received {item.Kind} from {item.Dev} over {(fromBluetooth ? "Bluetooth" : "Wi-Fi")}");
        _ = ReceiptDue(item.Id);
        SendControl("ack", Encoding.UTF8.GetBytes(item.Id), item.Dev);
        OnEvent?.Invoke($"Received {(item.Kind == "text" ? "text" : "an image")} from {DeviceNames.Pretty(item.Dev)}");
        if (cfg.ClipNotify)
        {
            var preview = item.Kind == "text" ? new string(Encoding.UTF8.GetString(item.Data).Take(80).ToArray()) : "An image";
            OnNotify?.Invoke($"Clipboard from {DeviceNames.Pretty(item.Dev)}", preview);
        }
    }

    private void OpenLink(ClipItem item)
    {
        var s = Encoding.UTF8.GetString(item.Data);
        if (!Uri.TryCreate(s, UriKind.Absolute, out var u) || (u.Scheme != "http" && u.Scheme != "https")) return;
        try { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(u.AbsoluteUri) { UseShellExecute = true }); }
        catch (Exception e) { Log.Write($"link: could not open ({e.Message})"); return; }
        Log.Write($"link: opened a link from {item.Dev}");
        SendControl("ack", Encoding.UTF8.GetBytes(item.Id), item.Dev);
    }

    public string DownloadDir => cfg.DownloadFolder.Length > 0 ? cfg.DownloadFolder : Native.DownloadsFolder();

    public void Dispose()
    {
        StopPortalTransfers();
        foreach (var transfer in fileTransfers.Where(t => t.Active).ToArray()) CancelFile(transfer);
        tcp.Dispose();
        Ble.Dispose();
    }
}

static class Native
{
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll", SetLastError = true)] public static extern bool AddClipboardFormatListener(IntPtr hwnd);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool RemoveClipboardFormatListener(IntPtr hwnd);
    public const int WmClipboardUpdate = 0x031D;

    [StructLayout(LayoutKind.Sequential)] private struct LastInputInfo { public uint Size; public uint Time; }
    [DllImport("user32.dll")] private static extern bool GetLastInputInfo(ref LastInputInfo info);

    /// <summary>Seconds since the last key press or mouse move on this PC (Follow my attention).</summary>
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);

    public static double IdleSeconds()
    {
        var i = new LastInputInfo { Size = (uint)Marshal.SizeOf<LastInputInfo>() };
        if (!GetLastInputInfo(ref i)) return double.MaxValue;
        return unchecked((uint)Environment.TickCount - i.Time) / 1000.0;
    }

    [DllImport("shell32.dll")]
    private static extern int SHGetKnownFolderPath([MarshalAs(UnmanagedType.LPStruct)] Guid id, uint flags, IntPtr token, out IntPtr path);

    public static string DownloadsFolder()
    {
        if (SHGetKnownFolderPath(new Guid("374DE290-123F-4565-9164-39C4925E467B"), 0, IntPtr.Zero, out var p) == 0)
        {
            var s = Marshal.PtrToStringUni(p);
            Marshal.FreeCoTaskMem(p);
            if (!string.IsNullOrEmpty(s)) return s;
        }
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
    }
}
