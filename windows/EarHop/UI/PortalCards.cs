using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using WpfImage = System.Windows.Controls.Image;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace EarHop.Win.UI;

sealed class PortalCards : IDisposable
{
    private readonly ClipSync clip;
    private readonly Func<bool> locked;
    private readonly Dictionary<Window, DispatcherTimer> open = new();

    public PortalCards(ClipSync clip, Func<bool> locked)
    {
        this.clip = clip;
        this.locked = locked;
        clip.PortalDeparture += Departure;
        clip.PortalArrival += Arrival;
        clip.PortalProgress += Progress;
    }

    private void Arrival(EdgeRoute route, string peer, string value, bool file)
    {
        if (locked()) return;
        var body = new StackPanel();
        body.Children.Add(Kit.Text($"From {DeviceNames.Pretty(peer)}", 12, "Text2"));
        string title = file ? Path.GetFileName(value) : value.Length > 320 ? value[..320] + "…" : value;
        var label = Kit.Text(title, 14, "Text1", wrap: true);
        label.MaxHeight = 100;
        body.Children.Add(label);
        var tile = file ? PortalFlight.Preview(value, Thumbnail(value)) : null;
        if (tile != null) body.Children.Add(tile);
        Window? window = null;
        var action = Kit.Button(file ? "Open" : "Copy", () =>
        {
            if (locked()) return;
            if (file) Open(value);
            else clip.CopyPortalText(value);
            window?.Close();
        }, accent: true);
        action.Margin = new Thickness(0, 8, 0, 0);
        body.Children.Add(action);
        window = Show(body, route, arrival: true, tile);
        if (window != null) Schedule(window, TimeSpan.FromSeconds(tile != null && SystemParameters.ClientAreaAnimation ? 3.8 : 3), window.Close);
    }

    private void Departure(EdgeRoute route, string peer, string? path)
    {
        if (locked()) return;
        var body = new StackPanel();
        body.Children.Add(Kit.Text($"Sending to {DeviceNames.Pretty(peer)}", 14, "Text1", wrap: true));
        var tile = path == null ? null : PortalFlight.Preview(path, Thumbnail(path));
        if (tile != null) body.Children.Add(tile);
        if (Show(body, route, arrival: false, tile) is { } window)
            Schedule(window, TimeSpan.FromMilliseconds(970), window.Close);
    }

    private void Progress(EdgeRoute route, ClipSync.Transfer row)
    {
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
        Window? window = null;
        TextBlock? label = null;
        System.Windows.Controls.ProgressBar? bar = null;
        int ticks = 0;
        timer.Tick += (_, _) =>
        {
            if (!row.Active || locked()) { timer.Stop(); window?.Close(); return; }
            row.Rate.Sample(row.Bytes, Environment.TickCount64);
            if (++ticks < 2) return; // A quick transfer only needs its arrival or history entry.
            if (window == null)
            {
                var body = new StackPanel();
                body.Children.Add(Kit.Text(row.Name, 14, "Text1", wrap: true));
                label = Kit.Text("", 12, "Text2", wrap: true);
                body.Children.Add(label);
                bar = new System.Windows.Controls.ProgressBar { Height = 4, Maximum = 100, Margin = new Thickness(0, 6, 0, 8) };
                body.Children.Add(bar);
                body.Children.Add(Kit.Button("Cancel", () => clip.CancelFile(row)));
                window = Show(body, route, arrival: row.Incoming);
                if (window == null) { timer.Stop(); return; }
                window.Closed += (_, _) => timer.Stop();
                open[window] = timer;
            }
            double percent = row.Size == 0 ? 0 : Math.Clamp(row.Bytes * 100.0 / row.Size, 0, 100);
            string direction = row.Incoming ? "From" : "To";
            string timing = row.Rate.Speed > 0 && row.Bytes < row.Size
                ? $" · {row.Rate.Speed / 1024:0.#} KB/s · {Math.Ceiling((row.Size - row.Bytes) / row.Rate.Speed):0}s left" : "";
            label!.Text = $"{direction} {DeviceNames.Pretty(row.Peer)} · {percent:0}%{timing}";
            bar!.Value = percent;
        };
        timer.Start();
    }

    private Window? Show(UIElement content, EdgeRoute route, bool arrival, FrameworkElement? tile = null)
    {
        if (locked()) return null;
        var body = new DockPanel();
        if (!SystemParameters.HighContrast)
        {
            var ring = new WpfImage
            {
                Width = 74, Height = 74, Margin = new Thickness(0, 0, 10, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Source = Wormhole.Source(Wormhole.Index(SystemParameters.ClientAreaAnimation, arrival))
            };
            if (SystemParameters.ClientAreaAnimation)
            {
                if (tile != null) PortalFlight.Attach(tile, ring, arrival);
                var pulse = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(Wormhole.StepMs) };
                pulse.Tick += (_, _) => ring.Source = Wormhole.Source(Wormhole.Index(true, arrival));
                ring.Loaded += (_, _) => pulse.Start();
                ring.Unloaded += (_, _) => pulse.Stop();
                var zoom = new ScaleTransform();
                ring.RenderTransform = zoom;
                ring.RenderTransformOrigin = new System.Windows.Point(.5, .5);
                var expand = new DoubleAnimation(arrival && tile != null ? .92 : .42, 1, TimeSpan.FromMilliseconds(300))
                    { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } };
                zoom.BeginAnimation(ScaleTransform.ScaleXProperty, expand);
                zoom.BeginAnimation(ScaleTransform.ScaleYProperty, expand);
            }
            DockPanel.SetDock(ring, arrival != route.Left ? Dock.Left : Dock.Right);
            body.Children.Add(ring);
        }
        body.Children.Add(content);
        var card = Kit.Card(body, new Thickness(14));
        var window = new Window
        {
            Title = "EarHop Portal", Content = card, Width = 340, SizeToContent = SizeToContent.Height,
            WindowStyle = WindowStyle.None, ResizeMode = ResizeMode.NoResize, ShowInTaskbar = false,
            ShowActivated = false, Topmost = true, FontFamily = Fluent.Font,
        };
        Fluent.Backdrop(window, acrylic: true);
        var source = new WindowInteropHelper(window);
        var screen = System.Windows.Forms.Screen.FromPoint(System.Windows.Forms.Cursor.Position);
        var area = screen.WorkingArea;
        bool left = arrival ? !route.Left : route.Left;
        window.Closed += (_, _) => { if (open.Remove(window, out var timer)) timer.Stop(); };
        open[window] = new DispatcherTimer();
        nint handle = source.EnsureHandle();
        // Move to the target monitor before showing so WPF picks up its DPI.
        SetWindowPos(handle, 0, area.Left, area.Top, 0, 0, 0x0015);
        window.Show();
        double scale = VisualTreeHelper.GetDpi(window).DpiScaleX;
        int width = (int)Math.Ceiling(window.ActualWidth * scale), height = (int)Math.Ceiling(window.ActualHeight * scale);
        int x = left ? area.Left + 8 : Math.Max(area.Left, area.Right - width - 8);
        int y = Math.Clamp(area.Top + (int)(route.Height * area.Height) - height / 2, area.Top, Math.Max(area.Top, area.Bottom - height));
        SetWindowPos(handle, 0, x, y, 0, 0, 0x0015);
        if (tile == null && SystemParameters.ClientAreaAnimation)
        {
            var slide = new TranslateTransform();
            card.RenderTransform = slide;
            slide.BeginAnimation(TranslateTransform.XProperty, new DoubleAnimation(left ? -32 : 32, 0, TimeSpan.FromMilliseconds(210)));
            card.BeginAnimation(UIElement.OpacityProperty, new DoubleAnimation(0.25, 1, TimeSpan.FromMilliseconds(210)));
        }
        return window;
    }

    private void Schedule(Window window, TimeSpan delay, Action action)
    {
        var timer = new DispatcherTimer { Interval = delay };
        timer.Tick += (_, _) => { timer.Stop(); action(); };
        open[window] = timer;
        timer.Start();
    }

    internal static BitmapSource? Thumbnail(string path)
    {
        if (Path.GetExtension(path).ToLowerInvariant() is not (".png" or ".jpg" or ".jpeg" or ".bmp" or ".gif") || !File.Exists(path)) return null;
        try
        {
            using var stream = File.OpenRead(path);
            var image = new BitmapImage();
            image.BeginInit();
            image.StreamSource = stream;
            image.DecodePixelWidth = 160;
            image.CacheOption = BitmapCacheOption.OnLoad;
            image.EndInit();
            image.Freeze();
            return image;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or FormatException or NotSupportedException or ArgumentException) { return null; }
    }

    internal static void Open(string path)
    {
        if (!File.Exists(path)) return;
        try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException) { }
    }

    public void CloseAll() { foreach (var window in open.Keys.ToArray()) window.Close(); }

    public void Dispose()
    {
        CloseAll();
        clip.PortalDeparture -= Departure;
        clip.PortalArrival -= Arrival;
        clip.PortalProgress -= Progress;
    }

    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint window, nint after, int x, int y, int width, int height, uint flags);
}
