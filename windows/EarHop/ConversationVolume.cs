using NAudio.CoreAudioApi;
using System.Runtime.InteropServices;

namespace EarHop.Win;

sealed class ConversationVolume : IDisposable
{
    private MMDevice? output;
    private float original, applied;
    private DateTime restoreAt;
    private bool userChangedVolume;

    public void Report(int level, int percent, string deviceFilter)
    {
        if (level is 8 or 9) { Restore(); userChangedVolume = false; return; }
        restoreAt = DateTime.UtcNow.AddSeconds(12);
        if (userChangedVolume) return;
        try
        {
            if (output == null)
            {
                using var devices = new MMDeviceEnumerator();
                var selected = devices.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
                if (!selected.FriendlyName.Contains(deviceFilter, StringComparison.OrdinalIgnoreCase))
                {
                    selected.Dispose();
                    return;
                }
                output = selected;
                original = applied = output.AudioEndpointVolume.MasterVolumeLevelScalar;
            }
            var volume = output.AudioEndpointVolume;
            if (Math.Abs(volume.MasterVolumeLevelScalar - applied) > 0.005)
            {
                userChangedVolume = true;
                Restore();
                return;
            }
            float factor = Math.Clamp(percent, 10, 90) / 100f;
            volume.MasterVolumeLevelScalar = original * (1 - (1 - factor) * level / 7f);
            applied = volume.MasterVolumeLevelScalar;
        }
        catch (Exception e) when (e is COMException or InvalidOperationException)
        {
            Restore();
            Log.Write($"conversation volume: {e.Message}");
        }
    }

    public void Tick(bool active)
    {
        if (!active || DateTime.UtcNow >= restoreAt) { Restore(); userChangedVolume = false; }
    }

    private void Restore()
    {
        if (output is not { } device) return;
        output = null;
        try
        {
            var volume = device.AudioEndpointVolume;
            if (Math.Abs(volume.MasterVolumeLevelScalar - applied) <= 0.005)
                volume.MasterVolumeLevelScalar = original;
        }
        catch (Exception e) when (e is COMException or InvalidOperationException) { Log.Write($"conversation restore: {e.Message}"); }
        finally { device.Dispose(); }
    }

    public void Dispose() => Restore();
}
