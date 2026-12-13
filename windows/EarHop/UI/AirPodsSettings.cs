using System.Windows;
using System.Windows.Controls;
using WpfSlider = System.Windows.Controls.Slider;

namespace EarHop.Win.UI;

sealed partial class SettingsWindow
{
    private Action AirPodsControls()
    {
        var link = app.AirPods;
        var refresh = new List<Action>();
        var status = Kit.Text("", 12, "Text2", wrap: true);
        Head("AirPods Pro controls");
        Add(status);

        void Toggle(string title, AirPodsSetting id, string? description = null)
        {
            var toggle = Kit.Toggle(false, v => _ = link.SetControl(id, AirPodsProtocol.Boolean(v)));
            Add(Kit.Row("", title, description, toggle));
            refresh.Add(() => UpdateToggle(toggle, link.Ready, link.Value(id) == 1));
        }

        void Choices(string title, AirPodsSetting id, string[] labels, byte[] values)
        {
            var choices = Kit.Segmented(labels, -1, i => _ = link.SetControl(id, values[i]));
            Add(Kit.Row("", title, null, choices));
            refresh.Add(() =>
            {
                choices.IsEnabled = link.Ready;
                Kit.SetSegment(choices, link.Value(id) is byte value ? Array.IndexOf(values, value) : -1);
            });
        }

        Toggle("Conversation Awareness", AirPodsSetting.ConversationAwareness);
        var conversationVolume = NumberControl(10, 90, 5, Math.Clamp(app.Cfg.ConversationMediaPercent, 10, 90),
            v => app.Update(c => c.ConversationMediaPercent = v), "%");
        Add(Kit.Row("", "Lower media to", "Volume during conversations while these AirPods play from this PC.", conversationVolume));
        refresh.Add(() => conversationVolume.IsEnabled = link.Ready && link.Value(AirPodsSetting.ConversationAwareness) == 1);
        Toggle("Noise cancellation with one AirPod", AirPodsSetting.OneBudAnc);
        Toggle("Personalized Volume", AirPodsSetting.PersonalizedVolume);
        Toggle("Allow Off in listening modes", AirPodsSetting.AllowOff);

        Head("Stem controls");
        Choices("Double-press speed", AirPodsSetting.PressSpeed, ["Default", "Slower", "Slowest"], [0, 1, 2]);
        Choices("Press-and-hold duration", AirPodsSetting.HoldDuration, ["Default", "Shorter", "Shortest"], [0, 1, 2]);
        var stemModes = new StackPanel();
        var resetStem = Kit.Button("Use ANC + Transparency", () => _ = link.SetControl(AirPodsSetting.StemModes, 6));
        Add(Kit.Row("", "Press and hold cycles through", "Choose at least two listening modes.", resetStem));
        refresh.Add(() =>
        {
            resetStem.Visibility = link.Value(AirPodsSetting.StemModes).HasValue ? Visibility.Collapsed : Visibility.Visible;
            resetStem.IsEnabled = link.Ready;
        });
        Add(stemModes);
        string[] modes = ["Off", "Noise Cancellation", "Transparency", "Adaptive"];
        for (int i = 0; i < modes.Length; i++)
        {
            int bit = 1 << i;
            var toggle = Kit.Toggle(false, selected =>
            {
                if (link.Value(AirPodsSetting.StemModes) is not byte mask) return;
                int updated = selected ? mask | bit : mask & ~bit;
                if (AirPodsProtocol.ValidStemModes(updated)) _ = link.SetControl(AirPodsSetting.StemModes, (byte)updated);
            });
            stemModes.Children.Add(Kit.Row("", modes[i], null, toggle));
            refresh.Add(() =>
            {
                byte? mask = link.Value(AirPodsSetting.StemModes);
                bool on = mask is byte current && (current & bit) != 0;
                bool canRemove = !on || AirPodsProtocol.ValidStemModes(mask.GetValueOrDefault() & ~bit);
                UpdateToggle(toggle, link.Ready && mask.HasValue && canRemove && (bit != 1 || link.Value(AirPodsSetting.AllowOff) == 1), on);
            });
        }
        Head("Microphone and sounds");
        Choices("Microphone side", AirPodsSetting.MicSide, ["Automatic", "Left", "Right"], [0, 2, 1]);
        var tones = NumberControl(0, 100, 5, link.Value(AirPodsSetting.ToneVolume) ?? 50,
            v => _ = link.SetControl(AirPodsSetting.ToneVolume, (byte)v), "%");
        Add(Kit.Row("", "Tone volume", "Adjusts AirPods chimes, including the connection sound.", tones));
        refresh.Add(() =>
        {
            tones.IsEnabled = link.Ready;
            if (link.Value(AirPodsSetting.ToneVolume) is byte value) ShowNumber(tones, Math.Clamp((int)value, 0, 100), "%");
        });

        Head("Hearing Assistance");
        Note("Set up Hearing Aid and Media Assist on your iPhone or iPad first. EarHop uses the configuration reported by the AirPods.");
        HearingToggle("Hearing Aid", () => link.HearingAidEnabled, v => link.SetHearing(aid: v));
        HearingToggle("Media Assist for calls", () => link.MediaAssistCalls, v => link.SetHearing(calls: v));
        HearingToggle("Media Assist for music and video", () => link.MediaAssistMedia, v => link.SetHearing(media: v));

        void HearingToggle(string label, Func<bool?> read, Func<bool, Task> save)
        {
            var toggle = Kit.Toggle(false, v => _ = save(v));
            Add(Kit.Row("", label, null, toggle));
            refresh.Add(() => UpdateToggle(toggle, link.Ready && link.HearingEnrolled
                && link.HearingAidEnabled.HasValue && link.MediaAssistMedia.HasValue, read() == true));
        }

        return () =>
        {
            status.Text = link.Ready ? "Connected through the WPods service."
                : "Connect your AirPods to this PC for direct controls. Leave the WPods service running and quit its desktop app.";
            foreach (var update in refresh) update();
        };
    }

    private static void UpdateToggle(System.Windows.Controls.CheckBox toggle, bool enabled, bool on)
    {
        toggle.IsEnabled = enabled;
        if (toggle.IsChecked == on) return;
        Kit.Quiet = true;
        toggle.IsChecked = on;
        Kit.Quiet = false;
    }

    private static StackPanel NumberControl(int min, int max, int step, int value, Action<int> save, string unit)
    {
        var slider = new WpfSlider
        {
            Width = 120, Minimum = min, Maximum = max, TickFrequency = step, SmallChange = step,
            LargeChange = step, Value = value, IsMoveToPointEnabled = true
        };
        var label = Kit.Text($"{value}{unit}", 12, "Text2");
        label.MinWidth = 34;
        label.Margin = new Thickness(8, 0, 0, 0);
        var panel = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal };
        panel.Children.Add(slider);
        panel.Children.Add(label);
        var timer = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromMilliseconds(350) };
        timer.Tick += (_, _) => { timer.Stop(); if (slider.IsEnabled) save((int)Math.Round(slider.Value)); };
        slider.Unloaded += (_, _) => timer.Stop();
        slider.ValueChanged += (_, _) =>
        {
            label.Text = $"{Math.Round(slider.Value)}{unit}";
            if (Kit.Quiet) return;
            timer.Stop();
            timer.Start();
        };
        panel.Tag = timer;
        return panel;
    }

    private static void ShowNumber(StackPanel panel, int value, string unit)
    {
        var slider = (WpfSlider)panel.Children[0];
        if (slider.IsMouseCaptureWithin || ((System.Windows.Threading.DispatcherTimer)panel.Tag).IsEnabled || slider.Value == value) return;
        Kit.Quiet = true;
        slider.Value = value;
        ((TextBlock)panel.Children[1]).Text = $"{value}{unit}";
        Kit.Quiet = false;
    }
}
