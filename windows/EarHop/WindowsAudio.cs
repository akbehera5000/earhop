using System.Runtime.InteropServices;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace EarHop.Win;

sealed class WindowsAudio : IDisposable
{
    public sealed record Endpoint(string Id, string Name, DataFlow Flow, DeviceState State);
    private readonly Dictionary<string, Monitor> monitors = new();
    private readonly Dictionary<string, DateTime> retry = new();
    private WasapiOut? keepAwake;
    private MMDevice? output;
    private DateTime nextRefresh;
    private string? failure;
    public bool Inspecting { get; set; }
    public IReadOnlyList<Endpoint> Endpoints { get; private set; } = Array.Empty<Endpoint>();
    public string? OutputId => output?.ID;
    public bool KeepingAwake => keepAwake?.PlaybackState == PlaybackState.Playing;
    public bool Monitoring(string id) => monitors.TryGetValue(id, out var monitor) && monitor.Playing;
    public static bool MixerSource(Endpoint e, string airPodsName) => e.Flow == DataFlow.Capture
        || !e.Name.Contains(airPodsName, StringComparison.OrdinalIgnoreCase);

    public void Update(Config config, bool ownsAirPods)
    {
        if (!ownsAirPods) Stop();
        if (!Inspecting && !config.AudioMixerEnabled && !config.KeepAirPodsAudioAwake) { Stop(); return; }
        if (DateTime.UtcNow < nextRefresh) return;
        nextRefresh = DateTime.UtcNow.AddSeconds(1);
        try
        {
            using var devices = new MMDeviceEnumerator();
            var endpoints = new List<Endpoint>();
            foreach (DataFlow flow in new[] { DataFlow.Capture, DataFlow.Render })
                foreach (var device in devices.EnumerateAudioEndPoints(flow, DeviceState.All))
                {
                    using var endpoint = device;
                    try { endpoints.Add(new(endpoint.ID, endpoint.FriendlyName, flow, endpoint.State)); }
                    catch (COMException) { }
                }
            Endpoints = endpoints;
            failure = null;
            var target = ownsAirPods
                ? endpoints.FirstOrDefault(e => e.Flow == DataFlow.Render && e.State == DeviceState.Active
                    && e.Name.Contains(config.AirPodsName, StringComparison.OrdinalIgnoreCase)
                    && !e.Name.Contains("Hands-Free", StringComparison.OrdinalIgnoreCase)) : null;
            if (OutputId != target?.Id)
            {
                Stop();
                if (target != null) output = devices.GetDevice(target.Id);
            }
            if (output == null) return;
            UpdateKeepAwake(config.KeepAirPodsAudioAwake);
            var wanted = config.AudioMixerEnabled
                ? endpoints.Where(e => e.Id != output.ID && e.State == DeviceState.Active && MixerSource(e, config.AirPodsName)
                    && config.AudioMixerSources.ContainsKey(e.Id)).ToDictionary(e => e.Id)
                : new Dictionary<string, Endpoint>();
            foreach (string id in monitors.Keys.Where(id => !wanted.ContainsKey(id) || !monitors[id].Playing).ToArray())
            {
                monitors[id].Dispose();
                monitors.Remove(id);
            }
            foreach (var (id, source) in wanted)
            {
                int volume = Math.Clamp(config.AudioMixerSources[id], 0, 100);
                if (monitors.TryGetValue(id, out var monitor)) { monitor.Volume = volume; continue; }
                if (retry.TryGetValue(id, out var retryAt) && DateTime.UtcNow < retryAt) continue;
                try
                {
                    monitors[id] = new Monitor(devices.GetDevice(id), output, source.Flow, volume);
                    retry.Remove(id);
                    Log.Write($"windows audio: monitoring {source.Flow.ToString().ToLowerInvariant()}");
                }
                catch (Exception e) when (e is COMException or InvalidOperationException or ArgumentException or NotSupportedException)
                {
                    retry[id] = DateTime.UtcNow.AddSeconds(8);
                    Log.Write($"windows audio: monitor could not start ({e.Message})");
                }
            }
        }
        catch (Exception e) when (e is COMException or InvalidOperationException)
        {
            Stop();
            if (failure != e.Message) Log.Write($"windows audio: {e.Message}");
            failure = e.Message;
        }
    }

    private void UpdateKeepAwake(bool requested)
    {
        if (requested && KeepingAwake) return;
        keepAwake?.Dispose();
        keepAwake = null;
        if (!requested || output == null) return;
        try
        {
            keepAwake = new WasapiOut(output, AudioClientShareMode.Shared, true, 60);
            keepAwake.Init(new Silence(output.AudioClient.MixFormat));
            keepAwake.Play();
            Log.Write("windows audio: AirPods playback keep-alive started");
        }
        catch (Exception e) when (e is COMException or InvalidOperationException or ArgumentException or NotSupportedException)
        {
            keepAwake?.Dispose();
            keepAwake = null;
            Log.Write($"windows audio: playback keep-alive could not start ({e.Message})");
        }
    }

    public void Stop()
    {
        foreach (var monitor in monitors.Values) monitor.Dispose();
        monitors.Clear();
        if (keepAwake != null)
        {
            keepAwake.Dispose();
            Log.Write("windows audio: AirPods playback keep-alive stopped");
        }
        keepAwake = null;
        output?.Dispose();
        output = null;
    }

    public void Dispose() => Stop();

    private sealed class Silence(WaveFormat format) : IWaveProvider
    {
        public WaveFormat WaveFormat => format;
        public int Read(byte[] buffer, int offset, int count) { Array.Clear(buffer, offset, count); return count; }
    }

    private sealed class Monitor : IDisposable
    {
        private readonly MMDevice input;
        private readonly WasapiCapture capture;
        private readonly WasapiOut player;
        private readonly VolumeSampleProvider gain;
        private bool captureStopped;
        public bool Playing => !Volatile.Read(ref captureStopped) && player.PlaybackState == PlaybackState.Playing;
        public int Volume { set => gain.Volume = value / 100f; }

        public Monitor(MMDevice input, MMDevice output, DataFlow flow, int volume)
        {
            this.input = input;
            WasapiCapture? recorder = null;
            WasapiOut? renderer = null;
            try
            {
                capture = recorder = flow == DataFlow.Render ? new WasapiLoopbackCapture(input) : new WasapiCapture(input, true, 45);
                var format = capture.WaveFormat is WaveFormatExtensible extended ? extended.ToStandardWaveFormat() : capture.WaveFormat;
                var buffer = new BufferedWaveProvider(format)
                {
                    BufferDuration = TimeSpan.FromMilliseconds(240), DiscardOnBufferOverflow = true, ReadFully = true
                };
                capture.DataAvailable += (_, args) => buffer.AddSamples(args.Buffer, 0, args.BytesRecorded);
                capture.RecordingStopped += (_, _) => Volatile.Write(ref captureStopped, true);
                gain = new VolumeSampleProvider(buffer.ToSampleProvider());
                Volume = volume;
                player = renderer = new WasapiOut(output, AudioClientShareMode.Shared, true, 70);
                player.Init(gain.ToWaveProvider());
                capture.StartRecording();
                player.Play();
            }
            catch
            {
                renderer?.Dispose();
                recorder?.Dispose();
                input.Dispose();
                throw;
            }
        }

        public void Dispose()
        {
            capture.Dispose();
            player.Dispose();
            input.Dispose();
        }
    }
}
