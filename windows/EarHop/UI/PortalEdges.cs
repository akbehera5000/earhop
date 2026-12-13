using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using Forms = System.Windows.Forms;

namespace EarHop.Win.UI;

sealed class PortalEdges : IDisposable
{
    private readonly ClipSync clip;
    private readonly Func<string, string> kind;
    private readonly Func<string> theme;
    private readonly SynchronizationContext ui;
    private readonly Forms.Timer timer = new() { Interval = 45 };
    private readonly List<Strip> edges = [];
    private readonly PortalCards cards;
    private readonly WinEvent dragEvent;
    private readonly nint dragHook;
    private string[] peers = [], frozen = [];
    private Screen[]? screens;
    private bool locked, disposed, armed = true;
    private bool buttonHeld, moved;
    private Point pressPoint;
    private long nextPeers;
    private long lastDownAt;
    private bool nativeDrag;
    private Point dragPoint;

    public PortalEdges(ClipSync clip, Func<string, string> kind, Func<string> theme)
    {
        this.clip = clip;
        this.kind = kind;
        this.theme = theme;
        ui = SynchronizationContext.Current!;
        cards = new PortalCards(clip, () => locked);
        dragEvent = (_, message, _, _, _, _, _) =>
        {
            // This accessibility notification supplies timing only. The drop target still validates the OLE data.
            nativeDrag = message == 0x000E;
            if (nativeDrag) { armed = true; moved = true; }
            Tick();
        };
        dragHook = SetWinEventHook(0x000E, 0x000F, 0, dragEvent, 0, 0, 2); // out-of-context, skip this process
        clip.PortalChanged += Invalidate;
        SystemEvents.DisplaySettingsChanged += DisplayChanged;
        SystemEvents.SessionSwitch += SessionChanged;
        System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged += NetworkChanged;
        timer.Tick += (_, _) => Tick();
        timer.Start();
    }

    private void DisplayChanged(object? sender, EventArgs args) => ui.Post(_ =>
    {
        if (disposed) return;
        foreach (var edge in edges) edge.Dispose();
        edges.Clear();
        screens = null;
        Reset();
    }, null);

    private void NetworkChanged(object? sender, EventArgs args) => ui.Post(_ => { if (!disposed) clip.InvalidatePortal(); }, null);

    private void SessionChanged(object sender, SessionSwitchEventArgs args) => ui.Post(_ =>
    {
        if (disposed) return;
        if (args.Reason is SessionSwitchReason.SessionLock or SessionSwitchReason.SessionLogoff)
        {
            locked = true;
            Reset();
            cards.CloseAll();
        }
        else if (args.Reason is SessionSwitchReason.SessionUnlock or SessionSwitchReason.SessionLogon) locked = false;
    }, null);

    private void Tick()
    {
        bool held = (GetAsyncKeyState(1) & 0x8000) != 0;
        long now = Environment.TickCount64;
        if (held) lastDownAt = now;
        if (held && !buttonHeld) { pressPoint = Cursor.Position; moved = nativeDrag; }
        buttonHeld = held;
        if (!held) { armed = true; nativeDrag = false; }
        if (!held || locked || (GetAsyncKeyState(0x1b) & 0x8000) != 0)
        {
            if (!held && !locked && now - lastDownAt < 120) return; // Let OLE dispatch Drop before hiding its HWND.
            if (held) armed = false;
            if (frozen.Length > 0 || edges.Any(e => e.Visible)) Reset();
            return;
        }
        if (!armed) return;
        var position = Cursor.Position;
        moved |= Math.Abs(position.X - pressPoint.X) >= SystemInformation.DragSize.Width / 2 ||
                 Math.Abs(position.Y - pressPoint.Y) >= SystemInformation.DragSize.Height / 2;
        if (!moved) return;
        if (now >= nextPeers) { peers = clip.PortalDevices(); nextPeers = now + 250; }
        if (peers.Length == 0) { Reset(); return; }
        var foreground = new GuiThreadInfo { Size = Marshal.SizeOf<GuiThreadInfo>() };
        if (GetGUIThreadInfo(0, ref foreground) && (foreground.Flags & 2) != 0) { Reset(); return; }
        if (screens == null)
        {
            screens = Screen.AllScreens;
            foreach (var screen in screens)
            {
                edges.Add(new Strip(this, screen, left: true));
                edges.Add(new Strip(this, screen, left: false));
            }
        }
        foreach (var edge in edges)
        {
            edge.Place(frozen.Length, dragPoint.Y);
            if (frozen.Length > 0 && System.Windows.SystemParameters.ClientAreaAnimation) edge.Invalidate();
        }
    }

    private void Reset()
    {
        frozen = [];
        peers = [];
        nextPeers = 0;
        foreach (var edge in edges) edge.Hide();
    }

    private void Invalidate() { Reset(); cards.CloseAll(); }

    private void Enter(Point point)
    {
        if (frozen.Length != 0) return;
        var current = clip.PortalDevices();
        if (current.Length == 0) return;
        frozen = current;
        dragPoint = point;
        Log.Write($"portal: native drag found {frozen.Length} eligible target(s)");
        foreach (var edge in edges) edge.Place(frozen.Length, point.Y);
    }

    private bool CanDrop(string? id) => id != null && !locked && clip.PortalDevices().Contains(id);

    private sealed class Strip : Forms.Form
    {
        private readonly PortalEdges owner;
        private readonly Screen screen;
        private readonly bool left;
        private int hovered = -1;
        private bool acceptsData;
        private int Row => Math.Max(1, Math.Min(Scale(78), screen.WorkingArea.Height / Math.Max(1, owner.frozen.Length)));
        private int Scale(int value) => Math.Max(1, value * (int)(IsHandleCreated ? GetDpiForWindow(Handle) : 96) / 96);

        public Strip(PortalEdges owner, Screen screen, bool left)
        {
            this.owner = owner;
            this.screen = screen;
            this.left = left;
            FormBorderStyle = Forms.FormBorderStyle.None;
            StartPosition = Forms.FormStartPosition.Manual;
            TopMost = true;
            ShowInTaskbar = false;
            AllowDrop = true;
            DoubleBuffered = true;
        }

        protected override bool ShowWithoutActivation => true;
        protected override Forms.CreateParams CreateParams
        {
            get { var cp = base.CreateParams; cp.ExStyle |= 0x08000080; return cp; } // no activate, tool window
        }

        public void Place(int count, int y)
        {
            var area = screen.WorkingArea;
            int width = count == 0 ? Scale(8) : Math.Min(area.Width, Scale(220));
            int height = count == 0 ? area.Height : Math.Min(area.Height, count * Row);
            int top = count == 0 ? area.Top : Math.Clamp(y - height / 2, area.Top, area.Bottom - height);
            var bounds = new Rectangle(left ? area.Left : area.Right - width, top, width, height);
            if (Bounds != bounds) Bounds = bounds;
            double opacity = count == 0 ? 0.015 : 0.98;
            if (Opacity != opacity) Opacity = opacity;
            if (count == 0) hovered = -1;
            if (!Visible) Show();
        }

        private static bool Supported(Forms.DragEventArgs e) => (e.AllowedEffect & Forms.DragDropEffects.Copy) != 0 &&
            e.Data != null && (e.Data.GetDataPresent(Forms.DataFormats.FileDrop, false) || e.Data.GetDataPresent(Forms.DataFormats.UnicodeText, false));

        protected override void OnDragEnter(Forms.DragEventArgs e)
        {
            e.Effect = Forms.DragDropEffects.None;
            try { acceptsData = Supported(e); if (acceptsData) { owner.Enter(new Point(e.X, e.Y)); OnDragOver(e); } }
            catch (Exception ex) when (ex is COMException or ArgumentException or InvalidOperationException) { owner.Reset(); }
        }

        protected override void OnDragOver(Forms.DragEventArgs e)
        {
            if (!acceptsData) { e.Effect = Forms.DragDropEffects.None; return; }
            if (owner.frozen.Length == 1)
            {
                owner.dragPoint = new Point(e.X, e.Y);
                foreach (var strip in owner.edges) strip.Place(1, e.Y);
            }
            int index = RowAt(e);
            if (index != hovered) { hovered = index; Invalidate(); }
            e.Effect = (e.AllowedEffect & Forms.DragDropEffects.Copy) != 0 &&
                index >= 0 && owner.CanDrop(owner.frozen[index]) ? Forms.DragDropEffects.Copy : Forms.DragDropEffects.None;
        }

        private int RowAt(Forms.DragEventArgs e) => Bounds.Contains(e.X, e.Y) && (e.Y - Top) / Row < owner.frozen.Length ? (e.Y - Top) / Row : -1;

        protected override void OnDragLeave(EventArgs e)
        {
            acceptsData = false;
            hovered = -1;
            Invalidate();
        }

        protected override void OnDragDrop(Forms.DragEventArgs e)
        {
            e.Effect = Forms.DragDropEffects.None;
            try
            {
                int index = RowAt(e);
                if (index < 0 || !Supported(e)) return;
                if (PortalPeers.DropTarget(owner.frozen, index, owner.clip.PortalDevices()) is not { } peer || owner.locked) return;
                var data = e.Data!;
                string[] files = data.GetDataPresent(Forms.DataFormats.FileDrop, false) &&
                    data.GetData(Forms.DataFormats.FileDrop, false) is string[] paths ? paths.ToArray() : [];
                string? text = files.Length == 0 && data.GetDataPresent(Forms.DataFormats.UnicodeText, false)
                    ? data.GetData(Forms.DataFormats.UnicodeText, false) as string : null;
                var area = screen.WorkingArea;
                var route = new EdgeRoute(left, Math.Clamp((e.Y - area.Top) / (double)Math.Max(1, area.Height - 1), 0, 1));
                if (files.Length == 0 && (text == null || PortalProtocol.EncodeText(route, text) == null)) return;
                e.Effect = Forms.DragDropEffects.Copy;
                Log.Write($"portal: native drop for {peer} ({(files.Length == 0 ? "text" : $"{files.Length} file(s)")})");
                owner.ui.Post(_ =>
                {
                    if (!owner.CanDrop(peer)) return;
                    owner.clip.SharePortal(peer, route, files, text);
                }, null);
            }
            catch (Exception ex) when (ex is COMException or ArgumentException or InvalidOperationException) { }
            finally { owner.armed = false; owner.Reset(); }
        }

        protected override void OnPaint(Forms.PaintEventArgs e)
        {
            bool contrast = SystemInformation.HighContrast;
            bool dark = owner.theme() != "light" && (owner.theme() == "dark" || Fluent.SystemDark());
            Color surface = contrast ? SystemColors.Window : dark ? Color.FromArgb(25, 27, 36) : Color.FromArgb(242, 245, 252);
            Color text = contrast ? SystemColors.WindowText : dark ? Color.White : Color.FromArgb(25, 29, 44);
            e.Graphics.Clear(surface);
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            using var font = new Font("Segoe UI", 10, FontStyle.Bold);
            using var detail = new Font("Segoe UI", 8);
            int rowHeight = Row;
            int phase = Wormhole.Index(System.Windows.SystemParameters.ClientAreaAnimation);
            int diameter = Math.Max(3, Math.Min(rowHeight - Scale(4), Scale(74)));
            for (int i = 0; i < owner.frozen.Length; i++)
            {
                int top = rowHeight * i;
                var r = new Rectangle(Scale(8), top + (rowHeight - diameter) / 2, diameter, diameter);
                if (i == hovered) { using var highlight = new SolidBrush(contrast ? SystemColors.Highlight : Color.FromArgb(105, 86, 145, 225)); e.Graphics.FillRectangle(highlight, 0, top, Width, rowHeight); }
                if (contrast)
                {
                    using var outline = new Pen(i == hovered ? SystemColors.HighlightText : text, Scale(3));
                    e.Graphics.DrawEllipse(outline, r);
                }
                else
                {
                    var bounds = r;
                    if (i != hovered) bounds.Inflate(-diameter / 14, -diameter / 14);
                    e.Graphics.DrawImage(Wormhole.Tile((phase + i * 7) % Wormhole.Frames), bounds);
                }
                string peer = owner.frozen[i];
                int x = r.Right + Scale(10);
                Forms.TextRenderer.DrawText(e.Graphics, DeviceNames.Pretty(peer), font, new Rectangle(x, top + rowHeight / 5, Math.Max(1, Width - x), rowHeight / 2),
                    i == hovered && contrast ? SystemColors.HighlightText : text, Forms.TextFormatFlags.EndEllipsis | Forms.TextFormatFlags.SingleLine);
                Forms.TextRenderer.DrawText(e.Graphics, DeviceNames.Pretty(owner.kind(peer)), detail, new Rectangle(x, top + rowHeight * 3 / 5, Math.Max(1, Width - x), rowHeight / 3),
                    i == hovered && contrast ? SystemColors.HighlightText : text, Forms.TextFormatFlags.EndEllipsis | Forms.TextFormatFlags.SingleLine);
            }
        }
    }

    public void Dispose()
    {
        disposed = true;
        if (dragHook != 0) UnhookWinEvent(dragHook);
        timer.Dispose();
        clip.PortalChanged -= Invalidate;
        SystemEvents.DisplaySettingsChanged -= DisplayChanged;
        SystemEvents.SessionSwitch -= SessionChanged;
        System.Net.NetworkInformation.NetworkChange.NetworkAddressChanged -= NetworkChanged;
        foreach (var edge in edges) edge.Dispose();
        cards.Dispose();
    }

    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(nint window);
    [StructLayout(LayoutKind.Sequential)]
    private struct GuiThreadInfo
    {
        public int Size, Flags;
        public nint Active, Focus, Capture, MenuOwner, MoveSize, Caret;
        public int Left, Top, Right, Bottom;
    }
    [DllImport("user32.dll")] private static extern bool GetGUIThreadInfo(int thread, ref GuiThreadInfo info);
    private delegate void WinEvent(nint hook, uint message, nint hwnd, int item, int child, uint thread, uint at);
    [DllImport("user32.dll")] private static extern nint SetWinEventHook(uint from, uint to, nint module, WinEvent callback, uint process, uint thread, uint flags);
    [DllImport("user32.dll")] private static extern bool UnhookWinEvent(nint hook);
}
