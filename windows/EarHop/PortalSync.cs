using System.Collections.Concurrent;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace EarHop.Win;

sealed partial class ClipSync
{
    private readonly PortalPeers portals = new();
    private readonly ConcurrentDictionary<(string Peer, string Id), Transfer> portalIncoming = new();
    private readonly ConcurrentDictionary<(string Peer, string Id), DateTime> portalCancelled = new();
    private readonly ConcurrentDictionary<(string Peer, string Id), string> portalSaved = new();
    private sealed record PortalReceipt(string Peer, string Id, string Path);
    private static string PortalReceiptPath => Path.Combine(Config.Dir, "portal-receipts.json");
    private long portalOfferAt;
    private HashSet<string> portalAllowed = new(StringComparer.Ordinal);
    public event Action<EdgeRoute, string, string, bool>? PortalArrival;
    public event Action<EdgeRoute, Transfer>? PortalProgress;
    public event Action<EdgeRoute, string, string?>? PortalDeparture;
    public event Action? PortalChanged;

    private bool PortalEnabled => cfg.EdgeSharing && cfg.ClipSync && cfg.ClipReceive && !Paused && tcp.Listening;
    public string PortalStatus => !cfg.EdgeSharing ? "Edge sharing is off." : !cfg.ClipSync || !cfg.ClipReceive
        ? "Enable clipboard sharing and receiving to use portals." : Paused ? "Sharing is paused."
        : !tcp.Listening ? "The local Wi-Fi listener is unavailable."
        : PortalDevices().Length == 0 ? "Waiting for a paired device with Portal on Wi-Fi." : string.Join(", ", PortalDevices().Select(DeviceNames.Pretty));

    public string[] PortalDevices() => PortalEnabled ? portals.Eligible(WifiDevices(), Environment.TickCount64) : [];

    private void LoadPortalReceipts()
    {
        if (Config.ReadOnly || !File.Exists(PortalReceiptPath)) return;
        try
        {
            foreach (var receipt in JsonSerializer.Deserialize<PortalReceipt[]>(File.ReadAllText(PortalReceiptPath)) ?? [])
                if (PortalProtocol.ValidId(receipt.Id) && File.Exists(receipt.Path)) portalSaved[(receipt.Peer, receipt.Id)] = receipt.Path;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { Log.Write("portal: could not load saved receipts"); }
    }

    private void SavePortalReceipts()
    {
        if (Config.ReadOnly) return;
        try
        {
            var rows = portalSaved.Where(entry => File.Exists(entry.Value)).OrderByDescending(entry => File.GetLastWriteTimeUtc(entry.Value))
                .Take(512).Select(entry => new PortalReceipt(entry.Key.Peer, entry.Key.Id, entry.Value)).ToArray();
            Directory.CreateDirectory(Config.Dir);
            string temp = PortalReceiptPath + ".tmp";
            File.WriteAllText(temp, JsonSerializer.Serialize(rows));
            File.Move(temp, PortalReceiptPath, overwrite: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Log.Write("portal: could not store saved receipts"); }
    }

    public void InvalidatePortal()
    {
        portals.Clear();
        Volatile.Write(ref portalAllowed, new HashSet<string>(StringComparer.Ordinal));
        portalOfferAt = 0;
        PortalChanged?.Invoke();
    }

    private void TickPortal()
    {
        if (!PortalEnabled)
        {
            if (portalOfferAt != 0) InvalidatePortal();
            return;
        }
        var lan = WifiDevices();
        long now = Environment.TickCount64;
        Volatile.Write(ref portalAllowed, portals.Eligible(lan, now).ToHashSet(StringComparer.Ordinal));
        if (portalOfferAt == 0 || now - portalOfferAt >= 4000)
        {
            portalOfferAt = now;
            foreach (var peer in lan) _ = SendPortalControl("edge-offer", [1], peer);
            foreach (var pair in portalCancelled.Where(p => (DateTime.UtcNow - p.Value).TotalMinutes >= 10))
                portalCancelled.TryRemove(pair.Key, out _);
        }
    }

    private async Task<bool> SendPortalControl(string kind, byte[] data, string peer)
    {
        var targets = Targets([peer]).Select(t => t.Host).ToArray();
        var item = new ClipItem(ClipCodec.NewId(), cfg.DeviceName, kind, "application/octet-stream", Proto.NowMs(), data, peer);
        if (ClipCodec.Encode(item, cfg.Secret) is not byte[] frame) return false;
        foreach (var host in targets)
            if (await tcp.Send(frame, host).ConfigureAwait(false)) return true;
        return false;
    }

    private void ReceivePortal(ClipItem item)
    {
        if (!ClockGuard.Shared.Fresh(item.Dev, item.Ts, Proto.NowMs(), ClipCodec.MaxAgeMs) || cfg.ClipExclude.Contains(item.Dev)) return;
        if (item.Kind != "edge-cancel" && (!PortalEnabled || !WifiDevices().Contains(item.Dev))) return;
        if (item.Kind is "edge-offer" or "edge-ready" && item.Data is not [1]) return;
        lock (gate) { if (seen.Contains(item.Id)) return; Remember(item.Id); }
        switch (item.Kind)
        {
            case "edge-offer":
            case "edge-ready":
                long now = Environment.TickCount64;
                portals.Observe(item.Dev, now);
                Volatile.Write(ref portalAllowed, portals.Eligible(WifiDevices(), now).ToHashSet(StringComparer.Ordinal));
                if (item.Kind == "edge-offer") _ = SendPortalControl("edge-ready", [1], item.Dev);
                break;
            case "edge-text":
                if (PortalDevices().Contains(item.Dev) && PortalProtocol.DecodeText(item.Data) is { } text)
                {
                    Log.Write($"portal: received text from {item.Dev}");
                    PortalArrival?.Invoke(text.Route, item.Dev, text.Text, false);
                }
                break;
            case "edge-cancel":
                if (PortalProtocol.DecodeCancel(item.Data, cfg.DeviceName) is { } cancel)
                    CancelPortalFromPeer(item.Dev, cancel.Outgoing, cancel.Id);
                break;
        }
    }

    public async void SharePortal(string device, EdgeRoute route, string[] files, string? text)
    {
        if (!PortalDevices().Contains(device)) { OnEvent?.Invoke("Portal is no longer available"); return; }
        if (files.Length > 0) { QueueFiles(files, [device], "", route.ToString()); return; }
        if (text == null || PortalProtocol.EncodeText(route, text) is not { } data) return;
        PortalDeparture?.Invoke(route, device, null);
        bool sent = await SendPortalControl("edge-text", data, device);
        Log.Write($"portal: text to {device} {(sent ? "sent" : "failed")}");
        OnEvent?.Invoke(sent ? $"Text sent to {DeviceNames.Pretty(device)}" : "Portal text could not be sent");
    }

    public bool CopyPortalText(string text)
    {
        try
        {
            Clipboard.SetText(text);
            clipboardSequence = ownWrite = Native.GetClipboardSequenceNumber();
            inbox.LocalCopy(Proto.NowMs());
            DiscardAutomatic();
            return true;
        }
        catch (ExternalException) { return false; }
    }

    private ClipTcp.IncomingFile? AcceptPortalFile(ClipItem item, IPAddress from, long size)
    {
        if (item.To != cfg.DeviceName || !PortalEnabled || cfg.ClipExclude.Contains(item.Dev) ||
            !Volatile.Read(ref portalAllowed).Contains(item.Dev) || !link.IsPeerAddress(item.Dev, from) ||
            !ClockGuard.Shared.Fresh(item.Dev, item.Ts, Proto.NowMs(), ClipCodec.MaxAgeMs) ||
            !PortalProtocol.ValidId(item.Id) || !EdgeRoute.TryParse(item.After, out var route)) return null;
        var key = (item.Dev, item.Id);
        if (portalCancelled.ContainsKey(key)) return null;
        if (portalSaved.TryGetValue(key, out var saved) && File.Exists(saved)) { ui.Post(_ => ConfirmReceivedFile(item), null); return null; }
        string? part = AcceptFile(item);
        if (part == null) return null;
        string name;
        try
        {
            using var metadata = JsonDocument.Parse(item.Data);
            name = FileCrypt.SafeName(metadata.RootElement.GetProperty("name").GetString() ?? "file");
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException or KeyNotFoundException) { return null; }
        var stop = new CancellationTokenSource();
        var row = new Transfer(name, item.Dev, size, "") { Id = item.Id, PortalRoute = item.After, Incoming = true, State = FileState.Receiving, Cancellation = stop };
        row.Rate.Reset(Environment.TickCount64);
        if (!portalIncoming.TryAdd(key, row)) { stop.Dispose(); return null; }
        if (portalCancelled.ContainsKey(key)) stop.Cancel();
        ui.Post(_ =>
        {
            fileTransfers.Add(row);
            PortalProgress?.Invoke(route, row);
        }, null);
        return new(part, stop.Token, bytes => Interlocked.Exchange(ref row.SentBytes, bytes));
    }

    private void FinishPortalFile(ClipItem item, string? part)
    {
        var key = (item.Dev, item.Id);
        if (!portalIncoming.TryRemove(key, out var row)) return;
        try
        {
            if (row.Cancellation?.IsCancellationRequested == true || portalCancelled.ContainsKey(key)) { row.State = FileState.Cancelled; return; }
            if (part == null) { row.State = FileState.Failed; return; }
            string dest = FileCrypt.FreePath(Path.GetDirectoryName(part)!, row.Name);
            File.Move(part, dest);
            row.Path = dest;
            row.State = FileState.Received;
            Log.Write($"portal: saved file from {item.Dev} ({row.Size} bytes)");
            portalSaved[key] = dest;
            SavePortalReceipts();
            ConfirmReceivedFile(item);
            if (EdgeRoute.TryParse(item.After, out var route)) PortalArrival?.Invoke(route, item.Dev, dest, true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { row.State = FileState.Failed; }
        finally
        {
            if (part != null) try { File.Delete(part); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            row.Cancellation?.Dispose();
            row.Cancellation = null;
            TrimTransfers();
            SaveFileHistory();
        }
    }

    private void CancelPortalFromPeer(string peer, bool outgoing, string id)
    {
        if (!outgoing)
        {
            if (portalSaved.ContainsKey((peer, id))) return;
            if (portalCancelled.Count >= 512 && !portalCancelled.ContainsKey((peer, id)))
                portalCancelled.TryRemove(portalCancelled.MinBy(entry => entry.Value).Key, out _);
            portalCancelled[(peer, id)] = DateTime.UtcNow;
            if (portalIncoming.TryGetValue((peer, id), out var incoming)) CancelFile(incoming, notifyPeer: false);
            else if (fileTransfers.FirstOrDefault(r => r.Incoming && r.PortalRoute.Length > 0 && r.Peer == peer && r.Id == id) is { State: FileState.Failed } failed)
                failed.State = FileState.Cancelled;
            return;
        }
        if (fileTransfers.FirstOrDefault(r => !r.Incoming && r.PortalRoute.Length > 0 && r.Peer == peer && r.Id == id) is { } row)
            CancelFile(row, notifyPeer: false);
    }

    private void StopPortalTransfers()
    {
        foreach (var row in portalIncoming.Values) row.Cancellation?.Cancel();
        InvalidatePortal();
    }
}
