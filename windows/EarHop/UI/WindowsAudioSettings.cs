using System.Windows;
using System.Windows.Controls;
using NAudio.CoreAudioApi;

namespace EarHop.Win.UI;

sealed partial class SettingsWindow
{
    private void AudioSettings()
    {
        var audio = app.WindowsAudio;
        Head("AirPods playback");
        var activity = Kit.Text("", 12, "Text2", wrap: true);
        Add(Kit.Row("", "Low audio latency", "Keep the AirPods playback stream awake while they are connected to this PC.",
            Kit.Toggle(app.Cfg.KeepAirPodsAudioAwake, v => app.Update(c => c.KeepAirPodsAudioAwake = v))));
        Add(activity);
        Action updateMicrophone = MicrophoneSettings();
        Head("Galaxy Buds");
        Action updateBudsHandsFree = BudsHandsFreeSettings();
        Head("Mixer");
        Add(Kit.Row("", "Play selected devices", "Hear the selected devices through your AirPods, alongside Windows playback.",
            Kit.Toggle(app.Cfg.AudioMixerEnabled, v => app.Update(c => c.AudioMixerEnabled = v))));
        Add(Kit.Row("", "Show disconnected devices", null,
            Kit.Toggle(app.Cfg.MixerShowDisconnected, v => app.Update(c => c.MixerShowDisconnected = v))));
        Add(Kit.Row("", "Show disabled devices", null,
            Kit.Toggle(app.Cfg.MixerShowDisabled, v => app.Update(c => c.MixerShowDisabled = v))));
        var list = new StackPanel();
        Add(list);
        string signature = "";
        live = () =>
        {
            updateMicrophone();
            updateBudsHandsFree();
            activity.Text = audio.KeepingAwake ? "Playback stream is awake."
                : audio.OutputId == null ? "Connect AirPods to this PC to use the mixer and low audio latency." : "";
            var cfg = app.Cfg;
            var sources = audio.Endpoints.Where(e => WindowsAudio.MixerSource(e, cfg.AirPodsName)
                && (e.State == DeviceState.Active || (e.State == DeviceState.Disabled ? cfg.MixerShowDisabled : cfg.MixerShowDisconnected))).ToArray();
            string key = string.Join("|", sources.Select(e => $"{e.Id}:{e.Name}:{e.State}:{cfg.AudioMixerSources.ContainsKey(e.Id)}:{audio.Monitoring(e.Id)}"));
            if (signature == key) return;
            signature = key;
            list.Children.Clear();
            foreach (DataFlow flow in new[] { DataFlow.Capture, DataFlow.Render })
            {
                list.Children.Add(Kit.Header(flow == DataFlow.Capture ? "Input devices" : "Output devices"));
                foreach (var source in sources.Where(e => e.Flow == flow))
                {
                    bool selected = cfg.AudioMixerSources.TryGetValue(source.Id, out int volume);
                    var enabled = Kit.Toggle(selected, on => app.Update(c =>
                    {
                        if (on) c.AudioMixerSources.TryAdd(source.Id, 25);
                        else c.AudioMixerSources.Remove(source.Id);
                    }));
                    enabled.IsEnabled = source.State == DeviceState.Active || selected;
                    string? state = source.State == DeviceState.Disabled ? "Disabled" : source.State != DeviceState.Active
                        ? "Disconnected" : audio.Monitoring(source.Id) ? "Playing in AirPods" : null;
                    list.Children.Add(Kit.Row("", source.Name, state, enabled));
                    if (selected)
                        list.Children.Add(Kit.Row("", "Volume", null, NumberControl(0, 100, 5, Math.Clamp(volume, 0, 100),
                            value => app.Update(c => { if (c.AudioMixerSources.ContainsKey(source.Id)) c.AudioMixerSources[source.Id] = value; }), "%")));
                }
            }
        };
        live();
    }

    private Action BudsHandsFreeSettings()
    {
        string? checkedFilter = null;
        string? error = null;
        bool? enabled = null;
        ulong address = 0;
        bool busy = false;
        var change = Kit.Button("Checking…", () => _ = Set());
        var feedback = Kit.Text("", 12, "Text2", wrap: true);
        Add(Kit.Row("", "Buds microphone for calls", "Turn it off to speed up stereo handoffs. Select your PC microphone for calls while it’s off.", change));
        Add(feedback);

        async Task Read(string filter)
        {
            busy = true;
            checkedFilter = filter;
            enabled = null;
            error = null;
            try
            {
                (address, enabled) = await Task.Run(() =>
                {
                    if (!ulong.TryParse(BtAddress.Of(filter), System.Globalization.NumberStyles.HexNumber, null, out ulong paired))
                        return (0UL, (bool?)null);
                    return (paired, (bool?)HandsFreeProfile.Read(paired));
                });
            }
            catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException) { error = e.Message; }
            finally { busy = false; }
        }

        async Task Set()
        {
            if (busy || enabled is not bool old || checkedFilter != app.Cfg.BudsName) return;
            busy = true;
            try
            {
                enabled = await Task.Run(() => HandsFreeProfile.Set(address, !old));
                error = null;
                Log.Write($"windows audio: Galaxy Buds Hands-Free {(enabled == true ? "enabled" : "disabled")}");
            }
            catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException) { error = e.Message; }
            finally { busy = false; }
        }

        return () =>
        {
            if (!busy && checkedFilter != app.Cfg.BudsName) _ = Read(app.Cfg.BudsName);
            change.Content = busy ? "Checking…" : enabled is bool on ? (on ? "Turn off" : "Turn on") : "Unavailable";
            change.IsEnabled = !busy && enabled.HasValue;
            feedback.Text = error ?? "";
            feedback.Visibility = string.IsNullOrEmpty(error) ? Visibility.Collapsed : Visibility.Visible;
        };
    }

    private Action MicrophoneSettings()
    {
        Head("AirPods microphone");
        var mic = app.AirPodsMicrophone;
        var status = Kit.Text("", 12, "Text2", wrap: true);
        var settings = Kit.Button("Windows sound settings", () => Open("ms-settings:sound"));
        Add(Kit.Row("", "Use AirPods stereo microphone", "Adds an AirPods input to Windows while the direct channel is connected.",
            Kit.Toggle(app.Cfg.UseAirPodsStereoMic, v => app.Update(c => c.UseAirPodsStereoMic = v))));
        Add(Kit.Row("", "Input device", "Select the AirPods microphone in Windows or in the recording app.", settings));
        Add(status);
        var latency = Kit.Toggle(app.Cfg.KeepAirPodsMicAwake, v => app.Update(c => c.KeepAirPodsMicAwake = v));
        Add(Kit.Row("", "Low mic latency", "Keeps the AirPods microphone stream ready before an app opens it.", latency));

        bool? hfpEnabled = null;
        ulong hfpAddress = 0;
        bool hfpBusy = false;
        string? hfpError = null;
        var hfp = Kit.Button("Checking…", () => _ = ChangeHfp());
        var hfpRow = Kit.Row("", "Windows Hands-Free mode", "Disable it to keep stereo playback while using the AirPods A2DP microphone.", hfp);
        Add(hfpRow);
        var profileFeedback = Kit.Text("", 12, "Text2", wrap: true);
        Add(profileFeedback);

        async Task CheckHfp(ulong address)
        {
            hfpAddress = address;
            hfpEnabled = null;
            hfpError = null;
            if (address == 0) return;
            try
            {
                var state = await Task.Run(() => HandsFreeProfile.Read(address));
                if (hfpAddress == address) hfpEnabled = state;
            }
            catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException)
            {
                if (hfpAddress == address) hfpError = e.Message;
            }
        }

        async Task ChangeHfp()
        {
            if (hfpBusy || hfpAddress == 0 || hfpEnabled is not bool old || old && !mic.Available) return;
            hfpBusy = true;
            ulong address = hfpAddress;
            try
            {
                var state = await Task.Run(() => HandsFreeProfile.Set(address, !old));
                if (hfpAddress == address) { hfpEnabled = state; hfpError = null; }
                Log.Write($"windows audio: Hands-Free mode {(state ? "enabled" : "disabled")}");
            }
            catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException)
            {
                hfpError = e.Message;
                Log.Write($"windows audio: Hands-Free mode change failed ({e.Message})");
            }
            finally { hfpBusy = false; }
        }

        Head("Mic modes");
        string[] modes = ["Standard", "Voice Isolation", "Wide Spectrum"];
        string[] models = AirPodsMicrophone.NoiseReductionInstalled ? ["Raw", "RNNoise", "Low-cut filter"] : ["Raw", "Low-cut filter"];
        string[] enhancements = ["Off", "Speech clarity", "Level and limit"];
        var activeModes = new StackPanel();
        Add(activeModes);
        var enhancement = Kit.Segmented(enhancements, Array.IndexOf(enhancements, app.Cfg.AirPodsMicEnhancement),
            i => app.Update(c => c.AirPodsMicEnhancement = enhancements[i]));
        Add(Kit.Row("", "Voice enhancement", "Choose speech filtering and compression, or level control alone.", enhancement));
        var modeSettings = new List<(string Mode, System.Windows.Controls.CheckBox Enabled, Border Models)>();
        foreach (string mode in modes)
        {
            var enabled = Kit.Toggle(app.Cfg.AirPodsMicModes.Contains(mode), on => app.Update(c =>
            {
                if (on && !c.AirPodsMicModes.Contains(mode)) c.AirPodsMicModes.Add(mode);
                if (!on && c.AirPodsMicModes.Count > 1) c.AirPodsMicModes.Remove(mode);
                if (!c.AirPodsMicModes.Contains(c.AirPodsMicMode)) c.AirPodsMicMode = c.AirPodsMicModes[0];
            }));
            Add(Kit.Row("", $"Enable {mode}", null, enabled));
            var picker = Kit.Segmented(models, Array.IndexOf(models, app.Cfg.AirPodsMicProcessing.GetValueOrDefault(mode, "Raw")),
                i => app.Update(c => c.AirPodsMicProcessing[mode] = models[i]));
            Add(Kit.Row("", $"{mode} processing", null, picker));
            modeSettings.Add((mode, enabled, picker));
        }
        Note("Processing runs locally. RNNoise suppresses background noise, the low-cut filter reduces rumble, and Raw leaves the signal unprocessed.");

        string? activeKey = null;
        Border? active = null;
        return () =>
        {
            if (hfpAddress != app.AirPods.Address && !hfpBusy) _ = CheckHfp(app.AirPods.Address);
            hfp.Content = hfpEnabled is bool on ? on ? "Disable" : "Enable" : "Unavailable";
            hfp.IsEnabled = !hfpBusy && hfpEnabled is bool activeHfp && (!activeHfp || mic.Available);
            profileFeedback.Text = hfpError ?? (hfpEnabled == true && !mic.Available ? "Enable the stereo microphone before disabling Hands-Free mode." : "");
            profileFeedback.Visibility = profileFeedback.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            latency.IsEnabled = app.Cfg.UseAirPodsStereoMic && AirPodsMicrophone.DecoderInstalled;
            status.Text = mic.Failure ?? (mic.Recording ? mic.Receiving ? "Recording through EarHop" : "Waiting for microphone audio"
                : mic.Receiving ? "Microphone stream is ready" : mic.Available ? "Microphone available"
                : !AirPodsMicrophone.DecoderInstalled ? "The FFmpeg 7.1 microphone runtime is required." : "Microphone inactive");
            var enabled = modes.Where(app.Cfg.AirPodsMicModes.Contains).ToArray();
            string key = string.Join("|", enabled);
            if (key != activeKey)
            {
                activeKey = key;
                activeModes.Children.Clear();
                active = Kit.Segmented(enabled, Array.IndexOf(enabled, app.Cfg.AirPodsMicMode),
                    i => app.Update(c => c.AirPodsMicMode = enabled[i]));
                activeModes.Children.Add(Kit.Row("", "Active mic mode", null, active));
            }
            if (active != null) Kit.SetSegment(active, Array.IndexOf(enabled, app.Cfg.AirPodsMicMode));
            foreach (var (mode, toggle, picker) in modeSettings)
            {
                bool selected = app.Cfg.AirPodsMicModes.Contains(mode);
                UpdateToggle(toggle, !selected || enabled.Length > 1, selected);
                picker.IsEnabled = selected;
            }
        };
    }
}
