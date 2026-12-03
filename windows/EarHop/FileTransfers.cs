using System.Collections.Specialized;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace EarHop.Win;

sealed partial class ClipSync
{
    public enum FileState { Queued, Sending, Confirming, Sent, Received, Failed, Cancelled }

    public sealed class Transfer(string path, string peer, long size, string batch)
    {
        public string Name { get; } = FileCrypt.SafeName(System.IO.Path.GetFileName(path));
        public string Peer { get; } = peer;
        public long Size { get; } = size;
        public long Bytes => Interlocked.Read(ref SentBytes);
        public FileState State { get; internal set; }
        public bool Active => State is FileState.Queued or FileState.Sending or FileState.Confirming;
        public bool CanResend => Batch.Length == 0 && (State is FileState.Failed or FileState.Cancelled) && File.Exists(Path);
        internal string Path { get; } = path;
        internal string Id { get; } = ClipCodec.NewId();
        internal string Batch { get; } = batch;
        internal long SentBytes;
        internal CancellationTokenSource? Cancellation;
        internal TaskCompletionSource? Receipt;
    }

    private readonly List<Transfer> fileTransfers = new();
    private readonly Dictionary<(string Device, string Id), DateTime> receivedFiles = new();
    private (string Device, string Batch, uint Change, List<string> Paths)? pastedFiles;
    private bool drainingFiles;
    public IReadOnlyList<Transfer> Transfers => fileTransfers;
    private sealed record HistoryEntry(string Path, string Peer, long Size, FileState State);
    private static string HistoryPath => Path.Combine(Config.Dir, "transfers.json");

    private void LoadFileHistory()
    {
        if (Config.ReadOnly) return;
        try
        {
            if (!File.Exists(HistoryPath)) return;
            foreach (var row in JsonSerializer.Deserialize<List<HistoryEntry>>(File.ReadAllText(HistoryPath)) ?? [])
                fileTransfers.Add(new Transfer(row.Path, row.Peer, row.Size, "") { State = row.State });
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
                .TakeLast(100).Select(t => new HistoryEntry(t.Path, t.Peer, t.Size, t.Active ? FileState.Failed : t.State));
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

    private void QueueFiles(IEnumerable<string> paths, ICollection<string>? only, string batch)
    {
        var peers = Targets(only).Select(t => t.Dev).Distinct().ToList();
        if (peers.Count == 0)
        {
            OnEvent?.Invoke("No paired device on Wi-Fi");
            if (batch.Length == 0) OnNotify?.Invoke("Files not sent", "No paired device is on Wi-Fi right now.");
            return;
        }
        foreach (var path in paths.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            long size;
            try { size = new FileInfo(path).Length; }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { continue; }
            foreach (var peer in peers) fileTransfers.Add(new Transfer(path, peer, size, batch));
        }
        TrimTransfers();
        if (batch.Length == 0) SaveFileHistory();
        _ = DrainFiles();
    }

    public void CancelFile(Transfer transfer)
    {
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
        Interlocked.Exchange(ref transfer.SentBytes, 0);
        transfer.State = FileState.Queued;
        SaveFileHistory();
        _ = DrainFiles();
    }

    public void ClearFileHistory()
    {
        fileTransfers.RemoveAll(t => !t.Active);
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
                using var cancellation = new CancellationTokenSource();
                transfer.Cancellation = cancellation;
                transfer.Receipt = new(TaskCreationOptions.RunContinuationsAsynchronously);
                transfer.State = FileState.Sending;
                try
                {
                    var targets = Targets(new[] { transfer.Peer }).Select(t => t.Host).ToList();
                    var meta = JsonSerializer.SerializeToUtf8Bytes(new { name = transfer.Name, size = transfer.Size });
                    var item = new ClipItem(transfer.Id, cfg.DeviceName, transfer.Batch.Length == 0 ? "file" : "clip-file",
                        "application/octet-stream", Proto.NowMs(), meta, transfer.Peer, transfer.Batch);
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

    private void ConfirmFile(string id, string device) =>
        fileTransfers.FirstOrDefault(t => t.Id == id && t.Peer == device)?.Receipt?.TrySetResult();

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
            if (clipboard && !PublishFileCopy(item.Dev, item.After, dest))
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
                fileTransfers.Add(new Transfer(dest, item.Dev, new FileInfo(dest).Length, "") { State = FileState.Received });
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

    private bool PublishFileCopy(string device, string batch, string path)
    {
        if (!cfg.ClipSync || !cfg.ClipReceive || !cfg.ClipFiles || Paused) return false;
        var previous = pastedFiles is { } p && p.Device == device && p.Batch == batch ? p : (ValueTuple<string, string, uint, List<string>>?)null;
        if (previous is { } old && old.Item3 != Native.GetClipboardSequenceNumber()) return false;
        var paths = previous?.Item4.ToList() ?? new List<string>();
        paths.Add(path);
        var list = new StringCollection();
        list.AddRange(paths.ToArray());
        try { Clipboard.SetFileDropList(list); }
        catch (ExternalException) { return false; }
        ownWrite = Native.GetClipboardSequenceNumber();
        pastedFiles = (device, batch, ownWrite, paths);
        foreach (var stale in Directory.EnumerateFiles(ClipboardFilesDir))
            if (!paths.Contains(stale) && Path.GetExtension(stale) != ".part" &&
                DateTime.UtcNow - File.GetLastWriteTimeUtc(stale) > TimeSpan.FromDays(1))
                try { File.Delete(stale); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        return true;
    }
}
