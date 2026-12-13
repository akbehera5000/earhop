using System.Diagnostics;
using Windows.Media.Control;

namespace EarHop.Win;

/// <summary>Explicit Pause and Play through Windows' media sessions (the media overlay that browsers, Spotify and
/// players publish). Never a Play/Pause toggle (AGENTS.md section 9, mistakes 1 and 13): Pause goes only to sessions
/// that report Playing, and Play only with a fresh ticket for the same paused session and item.</summary>
static class MediaControl
{
    private sealed record MediaItem(string Title, string Artist, string Album, int Track);
    private sealed class ResumeTicket(GlobalSystemMediaTransportControlsSession session, MediaItem item)
    {
        public GlobalSystemMediaTransportControlsSession Session { get; } = session;
        public MediaItem Item { get; } = item;
        public DateTime Expires { get; } = DateTime.UtcNow.AddMinutes(2);
        public volatile bool Invalid;
    }

    private static readonly List<ResumeTicket> tickets = new();
    private static int generation;
    private static readonly object commandLock = new();
    private static Task commandTail = Task.CompletedTask;
    private static GlobalSystemMediaTransportControlsSessionManager? commandManager;

    private static GlobalSystemMediaTransportControlsSessionManager? focusManager;
    private static HashSet<string>? previousMedia;
    private static bool checkingFocus;

    public static async Task FollowPlayback(bool enabled)
    {
        if (!enabled) { previousMedia = null; return; }
        if (checkingFocus) return;
        checkingFocus = true;
        try
        {
            focusManager ??= await GlobalSystemMediaTransportControlsSessionManager.RequestAsync();
            var playing = focusManager.GetSessions().Where(s =>
                s.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing).ToList();
            var keys = playing.Select(s => s.SourceAppUserModelId).ToHashSet();
            var previous = previousMedia;
            previousMedia = keys;
            if (previous == null) return;
            var started = keys.Except(previous).ToList();
            string? winner = started.Count == 1 ? started[0] : focusManager.GetCurrentSession()?.SourceAppUserModelId;
            if (winner == null || !started.Contains(winner)) return;
            foreach (var session in playing.Where(s => s.SourceAppUserModelId != winner && previous.Contains(s.SourceAppUserModelId)))
            {
                if (session.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing)
                    await session.TryPauseAsync();
            }
        }
        catch (Exception e)
        {
            Log.Write($"media: playback focus unavailable ({e.GetType().Name})");
            focusManager = null;
            previousMedia = null;
        }
        finally { checkingFocus = false; }
    }

    // Keep a quick remove/reinsert in order while the player acknowledges Pause.
    private static Task QueueCommand(Func<Task> command)
    {
        lock (commandLock)
            return commandTail = commandTail.ContinueWith(_ => command(), CancellationToken.None,
                TaskContinuationOptions.None, TaskScheduler.Default).Unwrap();
    }

    public static Task WarmUp() => QueueCommand(async () =>
    {
        try { commandManager ??= await GlobalSystemMediaTransportControlsSessionManager.RequestAsync(); }
        catch (Exception e) { Log.Write($"media: session warm-up failed ({e.GetType().Name})"); }
    });

    public static Task Pause(string why)
    {
        var timing = Stopwatch.StartNew();
        return QueueCommand(() => Pause(why, timing));
    }

    public static void InvalidateResume()
    {
        Interlocked.Increment(ref generation);
        _ = QueueCommand(() => { ClearTickets(); return Task.CompletedTask; });
    }

    private static void ClearTickets()
    {
        foreach (var ticket in tickets)
        {
            ticket.Session.MediaPropertiesChanged -= MediaChanged;
            ticket.Session.PlaybackInfoChanged -= PlaybackChanged;
        }
        lock (tickets) tickets.Clear();
    }

    private static void MediaChanged(GlobalSystemMediaTransportControlsSession session, MediaPropertiesChangedEventArgs args)
        => InvalidateSession(session);

    private static void InvalidateSession(GlobalSystemMediaTransportControlsSession session)
    {
        lock (tickets)
            foreach (var ticket in tickets.Where(t => Equals(t.Session, session))) ticket.Invalid = true;
    }

    private static void PlaybackChanged(GlobalSystemMediaTransportControlsSession session, PlaybackInfoChangedEventArgs args)
    {
        try
        {
            if (session.GetPlaybackInfo()?.PlaybackStatus != GlobalSystemMediaTransportControlsSessionPlaybackStatus.Paused)
                InvalidateSession(session);
        }
        catch (Exception) { InvalidateSession(session); }
    }

    private static async Task<MediaItem?> ReadItem(GlobalSystemMediaTransportControlsSession session)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));
        try
        {
            var item = await session.TryGetMediaPropertiesAsync().AsTask(timeout.Token);
            return string.IsNullOrWhiteSpace(item?.Title) ? null : new(item.Title, item.Artist, item.AlbumTitle, item.TrackNumber);
        }
        catch (Exception) { return null; }
    }

    private static async Task Pause(string why, Stopwatch timing)
    {
        try
        {
            ClearTickets();
            int current = Volatile.Read(ref generation);
            var mgr = commandManager ??= await GlobalSystemMediaTransportControlsSessionManager.RequestAsync();
            var playing = mgr.GetSessions().Where(s => s.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing).ToList();
            if (playing.Count == 0) { Log.Write($"media: pause ({why}): nothing reports playing"); return; }
            foreach (var s in playing)
            {
                if (s.GetPlaybackInfo()?.PlaybackStatus != GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing) continue;
                bool earPause = why.StartsWith("earbud removed", StringComparison.Ordinal);
                Task<MediaItem?>? item = earPause ? ReadItem(s) : null;
                long dispatch = timing.ElapsedMilliseconds;
                bool ok = await s.TryPauseAsync();
                Log.Write($"media: pause {s.SourceAppUserModelId} ({why}) {(ok ? "accepted" : "refused")} (dispatch {dispatch} ms, command {timing.ElapsedMilliseconds - dispatch} ms)");
                if (!ok || item == null || await item is not { } before) continue;
                for (int i = 0; i < 6 && s.GetPlaybackInfo()?.PlaybackStatus ==
                    GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing; i++) await Task.Delay(25);
                if (s.GetPlaybackInfo()?.PlaybackStatus != GlobalSystemMediaTransportControlsSessionPlaybackStatus.Paused ||
                    await ReadItem(s) != before || current != Volatile.Read(ref generation)) continue;
                var ticket = new ResumeTicket(s, before);
                lock (tickets) tickets.Add(ticket);
                s.MediaPropertiesChanged += MediaChanged;
                s.PlaybackInfoChanged += PlaybackChanged;
            }
        }
        catch (Exception e) { commandManager = null; Log.Write($"media: pause failed: {e.Message}"); }
    }

    public static Task Resume(string why, Func<bool> routeReady)
    {
        var timing = Stopwatch.StartNew();
        int current = Volatile.Read(ref generation);
        return QueueCommand(() => Resume(why, routeReady, current, timing));
    }

    private static async Task Resume(string why, Func<bool> routeReady, int current, Stopwatch timing)
    {
        try
        {
            if (tickets.Count == 0)
            {
                Log.Write($"media: resume ({why}): EarHop paused nothing recently");
                return;
            }
            var mgr = commandManager ??= await GlobalSystemMediaTransportControlsSessionManager.RequestAsync();
            var sessions = mgr.GetSessions();
            foreach (var ticket in tickets)
            {
                var s = ticket.Session;
                if (ticket.Invalid || DateTime.UtcNow >= ticket.Expires || !sessions.Contains(s) ||
                    await ReadItem(s) != ticket.Item || !routeReady() || ticket.Invalid ||
                    current != Volatile.Read(ref generation) ||
                    s.GetPlaybackInfo()?.PlaybackStatus != GlobalSystemMediaTransportControlsSessionPlaybackStatus.Paused) continue;
                long dispatch = timing.ElapsedMilliseconds;
                bool ok = await s.TryPlayAsync();
                Log.Write($"media: play {s.SourceAppUserModelId} ({why}) {(ok ? "accepted" : "refused")} (dispatch {dispatch} ms, command {timing.ElapsedMilliseconds - dispatch} ms)");
            }
        }
        catch (Exception e) { commandManager = null; Log.Write($"media: resume failed: {e.Message}"); }
        finally { ClearTickets(); }
    }
}
