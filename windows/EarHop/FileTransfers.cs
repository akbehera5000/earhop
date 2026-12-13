using System.Collections.Specialized;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace EarHop.Win;

sealed partial class ClipSync
{
    public enum FileState { Queued, Sending, Confirming, Sent, Received, Failed, Cancelled, Receiving }

    public sealed class Transfer(string path, string peer, long size, string batch)
    {
        public string Name { get; } = FileCrypt.SafeName(System.IO.Path.GetFileName(path));
        public string Peer { get; } = peer;
        public long Size { get; } = size;
        public long Bytes => Interlocked.Read(ref SentBytes);
        public FileState State { get; internal set; }
        public bool Active => State is FileState.Queued or FileState.Sending or FileState.Confirming or FileState.Receiving;
        public bool CanResend => !Incoming && Batch.Length == 0 && (State is FileState.Failed or FileState.Cancelled) && File.Exists(Path);
        internal string Path { get; set; } = path;
        internal string Id { get; set; } = ClipCodec.NewId();
        internal string Batch { get; } = batch;
        public string PortalRoute { get; init; } = "";
        public bool Incoming { get; init; }
        internal bool PortalCancelled;
        internal PortalRate Rate { get; } = new();
        internal long OriginalCopyAt { get; init; }
        internal bool AwaitedSavedReceipt;
        internal long SentBytes;
        internal CancellationTokenSource? Cancellation;
        internal TaskCompletionSource? Receipt;
    }

    private readonly List<Transfer> fileTransfers = new();
    private readonly Dictionary<(string Device, string Id), DateTime> receivedFiles = new();
    private (string Device, string Batch, uint Change, List<string> Paths)? pastedFiles;
    private bool drainingFiles;
    public IReadOnlyList<Transfer> Transfers => fileTransfers;
    private sealed record HistoryEntry(string Path, string Peer, long Size, FileState State, string? Id = null, string? Edge = null, bool Incoming = false);
    private static string HistoryPath => Path.Combine(Config.Dir, "transfers.json");

    private void LoadFileHistory()
    {
        if (Config.ReadOnly) return;
        try
        {
            if (!File.Exists(HistoryPath)) return;
            foreach (var row in JsonSerializer.Deserialize<List<HistoryEntry>>(File.ReadAllText(HistoryPath)) ?? [])
            {
                var transfer = new Transfer(row.Path, row.Peer, row.Size, "") { State = row.State, PortalRoute = row.Edge ?? "", Incoming = row.Incoming || row.State == FileState.Received };
                if (row.Id != null) transfer.Id = row.Id;
                fileTransfers.Add(transfer);
                if (transfer.Incoming && transfer.PortalRoute.Length > 0 && transfer.State == FileState.Received && File.Exists(transfer.Path))
                    portalSaved[(transfer.Peer, transfer.Id)] = transfer.Path;
            }
            TrimTransfers();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or ArgumentException)
        {
            Log.Write($"file: could not read transfer history ({e.GetType().Name})");
        }
    }

    private void SaveFileHistory()
    {
        if (Config.ReadOnly) return;
        try
        {
            Directory.CreateDirectory(Config.Dir);
            var rows = fileTransfers.Where(t => t.Batch.Length == 0)
                .Where(t => !t.Incoming || t.State == FileState.Received)
                .TakeLast(100).Select(t => new HistoryEntry(t.Path, t.Peer, t.Size, t.Active ? FileState.Failed : t.State, t.Id, t.PortalRoute, t.Incoming));
            var tmp = HistoryPath + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(rows));
            File.Move(tmp, HistoryPath, overwrite: true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Log.Write($"file: could not save transfer history ({e.GetType().Name})");
        }
    }

    private static string ClipboardFilesDir => Path.Combine(Config.Dir, "clipboard-files");

    public void SendFiles(IList<string> paths, ICollection<string>? only) => QueueFiles(paths, only, "");

    private void QueueFiles(IEnumerable<string> paths, ICollection<string>? only, string batch, string edge = "")
    {
        long copiedAt = batch.Length == 0 ? 0 : NextCopyStamp();
        var peers = Targets(only).Select(t => t.Dev).Distinct().ToList();
        if (peers.Count == 0)
        {
            OnEvent?.Invoke("No paired device on Wi-Fi");
            if (batch.Length == 0) OnNotify?.Invoke("Files not sent", "No paired device is on Wi-Fi right now.");
            return;
        }
        string? preview = null;
        foreach (var path in paths.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            long size;
            try { size = new FileInfo(path).Length; }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { continue; }
            preview ??= path;
            foreach (var peer in peers) fileTransfers.Add(new Transfer(path, peer, size, batch)
            {
                OriginalCopyAt = copiedAt, PortalRoute = edge,
                Id = edge.Length > 0 ? Guid.NewGuid().ToString("D") : ClipCodec.NewId(),
            });
        }
        TrimTransfers();
        if (batch.Length == 0) SaveFileHistory();
        _ = DrainFiles();
        if (preview != null && EdgeRoute.TryParse(edge, out var route)) PortalDeparture?.Invoke(route, peers[0], preview);
    }

    public void CancelFile(Transfer transfer) => CancelFile(transfer, notifyPeer: true);

    private void CancelFile(Transfer transfer, bool notifyPeer)
    {
        if (transfer.PortalRoute.Length > 0)
        {
            if (!transfer.Active && (notifyPeer || transfer.State != FileState.Failed)) return;
            transfer.PortalCancelled = true;
            if (transfer.Incoming) portalCancelled[(transfer.Peer, transfer.Id)] = DateTime.UtcNow;
            if (notifyPeer)
            {
                string id = transfer.Incoming ? $"in:{transfer.Peer}:{transfer.Id}" : transfer.Id;
                _ = SendPortalControl("edge-cancel", Encoding.UTF8.GetBytes(id), transfer.Peer);
            }
            if (transfer.State == FileState.Failed) { transfer.State = FileState.Cancelled; SaveFileHistory(); return; }
        }
        if (transfer.State == FileState.Queued)
        {
            transfer.State = FileState.Cancelled;
            if (transfer.Batch.Length == 0) SaveFileHistory();
        }
        else if (transfer.Active) transfer.Cancellation?.Cancel();
    }

    public void ResendFile(Transfer transfer)
    {
        if (!transfer.CanResend || !fileTransfers.Contains(transfer)) return;
        if (transfer.PortalRoute.Length > 0)
        {
            if (!PortalDevices().Contains(transfer.Peer)) { OnEvent?.Invoke("Portal is no longer available"); return; }
            if (transfer.PortalCancelled || transfer.State == FileState.Cancelled) transfer.Id = Guid.NewGuid().ToString("D");
            transfer.PortalCancelled = false;
            transfer.AwaitedSavedReceipt = false;
        }
        Interlocked.Exchange(ref transfer.SentBytes, 0);
        transfer.State = FileState.Queued;
        SaveFileHistory();
        _ = DrainFiles();
    }

    public void ClearFileHistory()
    {
        fileTransfers.RemoveAll(t => !t.Active && !t.CanResend);
        SaveFileHistory();
    }

    private void TrimTransfers()
    {
        foreach (var t in fileTransfers.Where(t => !t.Active).Reverse().Skip(100).ToArray()) fileTransfers.Remove(t);
    }

    private async Task DrainFiles()
    {
        if (drainingFiles) return;
        drainingFiles = true;
        try
        {
            while (fileTransfers.FirstOrDefault(t => t.State == FileState.Queued) is { } transfer)
            {
                if (transfer.PortalRoute.Length > 0 && !PortalDevices().Contains(transfer.Peer))
                {
                    transfer.State = FileState.Failed;
                    SaveFileHistory();
                    continue;
                }
                using var cancellation = new CancellationTokenSource();
                transfer.Cancellation = cancellation;
                transfer.Receipt = new(TaskCreationOptions.RunContinuationsAsynchronously);
                transfer.State = FileState.Sending;
                transfer.Rate.Reset(Environment.TickCount64);
                if (EdgeRoute.TryParse(transfer.PortalRoute, out var edge)) PortalProgress?.Invoke(edge, transfer);
                try
                {
                    var targets = Targets(new[] { transfer.Peer }).Select(t => t.Host).ToList();
                    var meta = JsonSerializer.SerializeToUtf8Bytes(new { name = transfer.Name, size = transfer.Size });
                    var item = new ClipItem(transfer.Id, cfg.DeviceName, transfer.Batch.Length == 0 ? "file" : "clip-file",
                        "application/octet-stream", transfer.OriginalCopyAt == 0 ? Proto.NowMs() : transfer.OriginalCopyAt, meta, transfer.Peer,
                        transfer.PortalRoute.Length > 0 ? transfer.PortalRoute : transfer.Batch);
                    if (ClipCodec.Encode(item, cfg.Secret) is not byte[] header) throw new IOException("Could not encode file.");
                    bool wrote = false;
                    foreach (var host in targets)
                    {
                        cancellation.Token.ThrowIfCancellationRequested();
                        Interlocked.Exchange(ref transfer.SentBytes, 0);
                        wrote = await Task.Run(() => tcp.SendFile(transfer.Path, header, transfer.Id, host,
                            bytes => Interlocked.Exchange(ref transfer.SentBytes, bytes), cancellation.Token));
                        if (wrote || transfer.Receipt.Task.IsCompletedSuccessfully) break;
                    }
                    cancellation.Token.ThrowIfCancellationRequested();
                    if (!wrote && !transfer.Receipt.Task.IsCompletedSuccessfully) throw new IOException("Could not reach recipient.");
                    transfer.State = FileState.Confirming;
                    transfer.AwaitedSavedReceipt = true;
                    await transfer.Receipt.Task.WaitAsync(TimeSpan.FromSeconds(15), cancellation.Token);
                    transfer.State = FileState.Sent;
                }
                catch (OperationCanceledException) { transfer.State = transfer.Receipt.Task.IsCompletedSuccessfully ? FileState.Sent : FileState.Cancelled; }
                catch (Exception e) when (e is IOException or TimeoutException or UnauthorizedAccessException)
                {
                    transfer.State = FileState.Failed;
                    if (transfer.Batch.Length == 0) OnNotify?.Invoke("Transfer failed", $"Open Transfers to resend {transfer.Name}.");
                }
                finally
                {
                    transfer.Cancellation = null;
                    transfer.Receipt = null;
                    if (transfer.Batch.Length == 0) SaveFileHistory();
                }
            }
        }
        finally
        {
            drainingFiles = false;
            TrimTransfers();
        }
    }

    private void ConfirmFile(string id, string device, bool portalLan)
    {
        if (fileTransfers.FirstOrDefault(t => !t.Incoming && t.Id == id && t.Peer == device) is not { } transfer ||
            transfer.PortalCancelled || (transfer.PortalRoute.Length > 0 && !portalLan)) return;
        if (transfer.Receipt?.TrySetResult() == true || !transfer.AwaitedSavedReceipt || transfer.State != FileState.Failed) return;
        transfer.State = FileState.Sent;
        if (transfer.Batch.Length == 0) SaveFileHistory();
        Log.Write($"file: {DeviceNames.Pretty(device)} confirmed the saved file after the receipt wait expired");
    }

    private string? AcceptFile(ClipItem item)
    {
        bool clipboard = item.Kind == "clip-file";
        if (!cfg.ClipSync || !cfg.ClipReceive || Paused || clipboard && !cfg.ClipFiles ||
            item.Dev == cfg.DeviceName || (item.To.Length > 0 && item.To != cfg.DeviceName) ||
            !ClockGuard.Shared.Fresh(item.Dev, item.Ts, Proto.NowMs(), ClipCodec.MaxAgeMs)) return null;
        var dir = clipboard ? ClipboardFilesDir : DownloadDir;
        try { Directory.CreateDirectory(dir); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
        return Path.Combine(dir, $".earhop-{Guid.NewGuid():N}.part");
    }

    private void FileDone(ClipItem item, string? part)
    {
        if (PortalProtocol.IsFile(item)) { FinishPortalFile(item, part); return; }
        if (part == null) { Log.Write("file: incoming stream was incomplete"); return; }
        var key = (item.Dev, item.Id);
        try
        {
            if (receivedFiles.ContainsKey(key))
            {
                ConfirmReceivedFile(item);
                return;
            }
            using var doc = JsonDocument.Parse(item.Data);
            var name = FileCrypt.SafeName(doc.RootElement.TryGetProperty("name", out var n) && n.ValueKind == JsonValueKind.String
                ? n.GetString() ?? "file" : "file");
            var dest = FileCrypt.FreePath(Path.GetDirectoryName(part)!, name);
            File.Move(part, dest);
            bool clipboard = item.Kind == "clip-file";
            if (clipboard && !PublishFileCopy(item, dest))
            {
                File.Delete(dest);
                return;
            }
            var stamp = DateTime.UtcNow;
            receivedFiles[key] = stamp;
            foreach (var old in receivedFiles.Where(x => stamp - x.Value > TimeSpan.FromMinutes(10)).ToArray()) receivedFiles.Remove(old.Key);
            ConfirmReceivedFile(item);
            if (clipboard) OnEvent?.Invoke("Received a file on the clipboard");
            else
            {
                fileTransfers.Add(new Transfer(dest, item.Dev, new FileInfo(dest).Length, "") { State = FileState.Received, Incoming = true });
                TrimTransfers();
                SaveFileHistory();
                OnFileReceived?.Invoke(dest, item.Dev);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException)
        {
            Log.Write($"file: Windows could not finish the incoming transfer ({e.GetType().Name})");
        }
        finally { try { File.Delete(part); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
    }

    private void ConfirmReceivedFile(ClipItem item)
    {
        var ack = new ClipItem(ClipCodec.NewId(), cfg.DeviceName, "ack", "application/octet-stream",
            Proto.NowMs(), Encoding.UTF8.GetBytes(item.Id), item.Dev);
        if (ClipCodec.Encode(ack, cfg.Secret) is not byte[] frame) return;
        var hosts = Targets(new[] { item.Dev }).Select(t => t.Host).ToList();
        _ = Task.Run(async () => { foreach (var host in hosts) if (await tcp.Send(frame, host)) break; });
    }

    private bool PublishFileCopy(ClipItem item, string path)
    {
        if (!cfg.ClipSync || !cfg.ClipReceive || !cfg.ClipFiles || Paused) return false;
        ClipboardChanged();
        long now = Proto.NowMs();
        if (!ClockGuard.Shared.Fresh(item.Dev, item.Ts, now, ClipCodec.MaxAgeMs)) return false;
        var offset = ClockGuard.Shared.Offset(item.Dev);
        var previous = pastedFiles is { } p && p.Device == item.Dev && p.Batch == item.After ? p : (ValueTuple<string, string, uint, List<string>>?)null;
        if (previous is { } old && old.Item3 != Native.GetClipboardSequenceNumber()) return false;
        if (previous == null && inbox.Check(item with { After = "" }, offset, now) != ClipboardInbox.Decision.Apply) return false;
        var paths = previous?.Item4.ToList() ?? new List<string>();
        paths.Add(path);
        var list = new StringCollection();
        list.AddRange(paths.ToArray());
        try { Clipboard.SetFileDropList(list); }
        catch (ExternalException) { return false; }
        ownWrite = Native.GetClipboardSequenceNumber();
        clipboardSequence = ownWrite;
        if (previous == null) inbox.DidApply(item, offset, now);
        DiscardAutomatic();
        pastedFiles = (item.Dev, item.After, ownWrite, paths);
        foreach (var stale in Directory.EnumerateFiles(ClipboardFilesDir))
            if (!paths.Contains(stale) && Path.GetExtension(stale) != ".part" &&
                DateTime.UtcNow - File.GetLastWriteTimeUtc(stale) > TimeSpan.FromDays(1))
                try { File.Delete(stale); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        return true;
    }
}
