using System.Buffers.Binary;
using System.Threading.Channels;

namespace EarHop.Win;

sealed class AirPodsMicrophone(AirPodsLink airPods) : IDisposable
{
    private sealed record Processing(string Model, string Enhancement);
    private Processing processing = new("Raw", "Off");
    private volatile bool recording;
    private long lastFrame;
    private ulong address;
    private CancellationTokenSource? work;
    private Channel<byte[]>? incoming;
    private bool streaming;
    private bool starting;
    private DateTime retryAt;
    private DateTime streamUntil;
    public bool Available { get; private set; }
    public bool Recording => recording;
    public bool Receiving => Available && Environment.TickCount64 - Interlocked.Read(ref lastFrame) < 1500;
    public string? Failure { get; private set; }
    public static bool DecoderInstalled => AirPodsMicDecoder.DecoderDirectory != null;
    public static bool NoiseReductionInstalled => AirPodsMicDecoder.NoiseReductionLibrary != null;

    public void Update(Config cfg)
    {
        ulong target = cfg.UseAirPodsStereoMic && airPods.Ready && DecoderInstalled ? airPods.Address : 0;
        if (target != address)
        {
            Stop();
            address = target;
            retryAt = DateTime.MinValue;
            Failure = null;
        }
        if (target == 0) return;
        var model = cfg.AirPodsMicProcessing.GetValueOrDefault(cfg.AirPodsMicMode, "Raw");
        Volatile.Write(ref processing, new(model, cfg.AirPodsMicEnhancement));
        if (work == null && DateTime.UtcNow >= retryAt)
        {
            work = new CancellationTokenSource();
            _ = Run(target, cfg.AirPodsName, work);
        }
        bool wanted = Available && !airPods.HandsFreeActive && (recording || cfg.KeepAirPodsMicAwake);
        if (!starting && (wanted != streaming || wanted && !Receiving && DateTime.UtcNow >= streamUntil))
            _ = ChangeStream(wanted);
    }

    private async Task ChangeStream(bool enabled)
    {
        starting = true;
        var current = work;
        try
        {
            await airPods.SetMicrophoneStream(enabled);
            if (current != work) return;
            streaming = enabled;
            streamUntil = DateTime.UtcNow.AddSeconds(6);
        }
        finally { starting = false; }
    }

    public void Stop()
    {
        if ((streaming || starting) && airPods.Ready) _ = airPods.SetMicrophoneStream(false);
        streaming = false;
        work?.Cancel();
        work = null;
        recording = Available = false;
        Interlocked.Exchange(ref lastFrame, 0);
        airPods.MicrophonePacket -= Enqueue;
        incoming = null;
        address = 0;
    }

    public void Dispose() => Stop();

    private void Enqueue(byte[] packet)
    {
        Interlocked.Exchange(ref lastFrame, Environment.TickCount64);
        if (recording) incoming?.Writer.TryWrite(packet);
    }

    private async Task Run(ulong target, string name, CancellationTokenSource current)
    {
        var stop = current.Token;
        try
        {
            using var decoder = await Task.Run(() => new AirPodsMicDecoder(), stop);
            stop.ThrowIfCancellationRequested();
            await using var output = await AirPodsMicOutput.Open(target, name, stop);
            var packets = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(8) { FullMode = BoundedChannelFullMode.DropOldest, SingleReader = true, SingleWriter = true });
            stop.ThrowIfCancellationRequested();
            incoming = packets;
            airPods.MicrophonePacket += Enqueue;
            Available = true;
            Failure = null;
            using var io = CancellationTokenSource.CreateLinkedTokenSource(stop);
            var receive = ReceiveCaptureState(output, io.Token);
            var send = Task.Run(() => Decode(output, packets.Reader, decoder, io.Token));
            var completed = await Task.WhenAny(receive, send);
            io.Cancel();
            try { await Task.WhenAll(receive, send); }
            catch (OperationCanceledException) when (io.IsCancellationRequested) { await completed; }
        }
        catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
        catch (Exception e) when (e is IOException or InvalidOperationException or UnauthorizedAccessException
                                   or DllNotFoundException or EntryPointNotFoundException or BadImageFormatException or NotSupportedException)
        {
            if (work == current)
            {
                if (Failure != e.Message) Log.Write($"windows audio: AirPods microphone unavailable ({e.Message})");
                Failure = e.Message;
            }
        }
        finally
        {
            if (work == current) { Stop(); address = target; retryAt = DateTime.UtcNow.AddSeconds(8); }
            current.Dispose();
        }
    }

    private async Task ReceiveCaptureState(AirPodsMicOutput output, CancellationToken stop)
    {
        while (true)
        {
            bool active = await output.ReadCaptureState(stop);
            stop.ThrowIfCancellationRequested();
            recording = active;
            Log.Write($"windows audio: AirPods microphone recording {recording}");
        }
    }

    private async Task Decode(AirPodsMicOutput output, ChannelReader<byte[]> packets, AirPodsMicDecoder decoder, CancellationToken stop)
    {
        using var denoiser = NoiseReductionInstalled ? new NoiseReduction() : null;
        var block = new float[480];
        var message = new byte[9 + block.Length * 2];
        message[0] = 0x11;
        int filled = 0;
        long position = 0;
        uint expected = 0;
        bool haveTimestamp = false;
        float previousSample = 0, previousHigh = 0;
        await foreach (byte[] packet in packets.ReadAllAsync(stop))
        {
            for (int offset = 22; offset + 5 <= packet.Length;)
            {
                uint timestamp = BinaryPrimitives.ReadUInt32LittleEndian(packet.AsSpan(offset, 4));
                int count = packet[offset + 4];
                offset += 5;
                if (count == 0 || count > packet.Length - offset) break;
                float[] decoded = decoder.Decode(packet.AsSpan(offset, count)).ToArray();
                offset += count;
                if (decoded.Length == 0 || !recording) { haveTimestamp = false; filled = 0; continue; }
                if (!haveTimestamp) { position = (long)timestamp * 2; haveTimestamp = true; }
                else if (unchecked((int)(timestamp - expected)) is int delta && delta != 0)
                {
                    if (delta < 0) continue;
                    position += filled + 2L * delta;
                    filled = 0;
                }
                expected = timestamp + 180;
                foreach (float sample in decoded)
                {
                    block[filled++] = sample;
                    if (filled < block.Length) continue;
                    var settings = Volatile.Read(ref processing);
                    if (settings.Model == "RNNoise") denoiser?.Apply(block);
                    for (int i = 0; i < block.Length; i++)
                    {
                        float value = block[i];
                        if (settings.Model == "Low-cut filter" || settings.Enhancement == "Speech clarity")
                        {
                            float high = 0.985f * (previousHigh + value - previousSample);
                            previousSample = value;
                            previousHigh = high;
                            value = high;
                        }
                        if (settings.Enhancement != "Off") value = value * 1.8f / (1 + Math.Abs(value));
                        BinaryPrimitives.WriteInt16LittleEndian(message.AsSpan(9 + i * 2), (short)Math.Clamp(value * 32768, short.MinValue, short.MaxValue));
                    }
                    BinaryPrimitives.WriteInt64LittleEndian(message.AsSpan(1), position);
                    await output.Write(message, stop);
                    position += block.Length;
                    filled = 0;
                }
            }
        }
    }
}
