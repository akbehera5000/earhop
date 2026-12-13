using System.Net;
using System.Net.Sockets;
using System.Text.Json;

namespace EarHop;

/// <summary>Wi-Fi clipboard link, TCP port 47475 (ClipTcp in Clipboard.swift): one "length (4) | frame" per connection,
/// or an "EHF1" file stream. Only addresses learned from signed status packets may connect.</summary>
public sealed class ClipTcp : IDisposable
{
    public const int DefaultPort = 47475;
    public readonly int Port;
    public ClipTcp(int port = DefaultPort) { Port = port; }
    public const int MaxFrame = 16 * 1024 * 1024;
    private TcpListener? listener;
    private int open;
    public Func<IPAddress, bool> Allowed = _ => false;
    public Action<byte[]>? OnFrame;
    public Action<byte[], IPAddress>? OnLanFrame;
    public Func<ClipItem, string?>? AcceptFile;
    public sealed record IncomingFile(string Path, CancellationToken Stop, Action<long> Progress);
    public Func<ClipItem, IPAddress, long, IncomingFile?>? AcceptPortalFile;
    public Action<ClipItem, string?>? OnFile;
    public string Secret = "";
    public bool Listening { get; private set; }

    public void Start()
    {
        try
        {
            listener = new TcpListener(IPAddress.IPv6Any, Port);
            listener.Server.DualMode = true;
            listener.Start();
            Listening = true;
            _ = AcceptLoop(listener);
        }
        catch (SocketException e) { Log.Write($"clip: Wi-Fi listener not started: {e.Message}"); }
    }

    private async Task AcceptLoop(TcpListener l)
    {
        while (true)
        {
            TcpClient c;
            try { c = await l.AcceptTcpClientAsync(); } catch { Listening = false; return; }
            var from = ((IPEndPoint)c.Client.RemoteEndPoint!).Address;
            if (!Allowed(from)) { c.Dispose(); continue; }
            if (Interlocked.Increment(ref open) > 4) { Interlocked.Decrement(ref open); c.Dispose(); continue; }
            _ = Task.Run(async () => { try { await Serve(c, from); } catch { } finally { Interlocked.Decrement(ref open); c.Dispose(); } });
        }
    }

    private static async Task<byte[]?> Exactly(Stream s, int n, TimeSpan timeout, CancellationToken stop = default)
    {
        var buf = new byte[n];
        int got = 0;
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(stop);
        cts.CancelAfter(timeout);
        while (got < n)
        {
            int r = await s.ReadAsync(buf.AsMemory(got, n - got), cts.Token);
            if (r <= 0) return null;
            got += r;
        }
        return buf;
    }

    private async Task Serve(TcpClient c, IPAddress from)
    {
        var s = c.GetStream();
        var head = await Exactly(s, 4, TimeSpan.FromSeconds(10));
        if (head == null) return;
        if (head.AsSpan().SequenceEqual(FileCrypt.Magic)) { await ServeFile(s, from); return; }
        int len = FileCrypt.Int(head);
        if (len <= 0 || len > MaxFrame) return;
        var frame = await Exactly(s, len, TimeSpan.FromSeconds(30));
        if (frame != null) { OnFrame?.Invoke(frame); OnLanFrame?.Invoke(frame, from); }
    }

    private async Task ServeFile(NetworkStream s, IPAddress from)
    {
        var idle = TimeSpan.FromSeconds(30); // nothing for 30 s ends the transfer; data may flow as long as it needs
        var l = await Exactly(s, 4, idle);
        if (l == null) return;
        int hl = FileCrypt.Int(l);
        if (hl <= 0 || hl >= 65536) return;
        var h = await Exactly(s, hl, idle);
        if (h == null || ClipCodec.Decode(h, Secret) is not ClipItem item || item.Kind is not ("file" or "clip-file") ||
            (item.Kind == "clip-file" && !Guid.TryParseExact(item.After, "D", out _)) ||
            FileSize(item.Data) is not long expected) return;
        bool portal = PortalProtocol.IsFile(item);
        var incoming = portal ? AcceptPortalFile?.Invoke(item, from, expected) : null;
        string? dest = portal ? incoming?.Path : AcceptFile?.Invoke(item);
        if (dest == null) return;
        var stop = incoming?.Stop ?? default;
        bool ok = false, created = false;
        long bytes = 0;
        var secret = Secret;
        try
        {
            using (var output = new FileStream(dest, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, true))
            {
                created = true;
                for (uint index = 0; ; index++)
                {
                    var rl = await Exactly(s, 4, idle, stop);
                    if (rl == null) break;
                    int n = FileCrypt.Int(rl);
                    if (n == 0) { ok = bytes == expected && !stop.IsCancellationRequested; break; }
                    if (n < 0 || n > FileCrypt.Chunk + 64) break;
                    var r = await Exactly(s, n, idle, stop);
                    if (r == null || FileCrypt.Open(r, secret, item.Id, index) is not byte[] plain || plain.Length > expected - bytes) break;
                    await output.WriteAsync(plain, stop);
                    bytes += plain.Length;
                    incoming?.Progress(bytes);
                }
            }
        }
        catch (Exception e) when (e is IOException or OperationCanceledException or UnauthorizedAccessException) { Log.Write($"file: {e.Message}"); }
        if (!ok && created) { try { File.Delete(dest); } catch { } }
        OnFile?.Invoke(item, ok ? dest : null);
    }

    private static long? FileSize(byte[] metadata)
    {
        try
        {
            using var doc = JsonDocument.Parse(metadata);
            return doc.RootElement.ValueKind == JsonValueKind.Object &&
                doc.RootElement.TryGetProperty("size", out var size) && size.ValueKind == JsonValueKind.Number &&
                size.TryGetInt64(out var value) && value >= 0 ? value : null;
        }
        catch (JsonException) { return null; }
    }

    public async Task<bool> Send(byte[] frame, IPAddress host)
    {
        try
        {
            using var c = new TcpClient(host.AddressFamily);
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20));
            await c.ConnectAsync(host, Port, cts.Token);
            var s = c.GetStream();
            await s.WriteAsync(FileCrypt.Be32(frame.Length).Concat(frame).ToArray(), cts.Token);
            await s.FlushAsync(cts.Token);
            return true;
        }
        catch (Exception e) { Log.Write($"clip: Wi-Fi send to {host} failed: {e.Message}"); return false; }
    }

    public async Task<bool> SendFile(string path, byte[] header, string id, IPAddress host,
        Action<long>? progress = null, CancellationToken cancellation = default)
    {
        try
        {
            var secret = Secret;
            using var c = new TcpClient(host.AddressFamily);
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
            timeout.CancelAfter(TimeSpan.FromSeconds(10));
            await c.ConnectAsync(host, Port, timeout.Token);
            var s = c.GetStream();
            async Task Write(byte[] data)
            {
                timeout.CancelAfter(TimeSpan.FromSeconds(30));
                await s.WriteAsync(data, timeout.Token);
            }

            using var f = File.OpenRead(path);
            await Write(FileCrypt.Magic.Concat(FileCrypt.Be32(header.Length)).Concat(header).ToArray());
            var buf = new byte[FileCrypt.Chunk];
            long bytes = 0;
            for (uint index = 0; ; index++)
            {
                timeout.CancelAfter(TimeSpan.FromSeconds(30));
                int n = await f.ReadAtLeastAsync(buf, buf.Length, false, timeout.Token);
                if (n == 0) break;
                var sealedRec = FileCrypt.Seal(buf[..n], secret, id, index);
                await Write(FileCrypt.Be32(sealedRec.Length).Concat(sealedRec).ToArray());
                progress?.Invoke(bytes += n);
            }
            await Write(FileCrypt.Be32(0));
            return true;
        }
        catch (Exception e) when (e is IOException or SocketException or UnauthorizedAccessException or OperationCanceledException)
        {
            if (!cancellation.IsCancellationRequested) Log.Write($"file: Wi-Fi stream failed: {e.GetType().Name}");
            return false;
        }
    }

    public void Dispose() { Listening = false; listener?.Stop(); }
}

