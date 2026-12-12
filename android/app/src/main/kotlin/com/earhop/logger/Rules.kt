package com.earhop.logger

import android.app.Notification
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.service.notification.NotificationListenerService
import java.util.Calendar

/** Media and call signals from the notification access the user enabled. */
class EarMediaListener : NotificationListenerService() {
    override fun onListenerConnected() {
        callKeys.clear()
        activeNotifications?.filter { it.notification.category == Notification.CATEGORY_CALL }?.forEach { callKeys.add(it.key) }
    }

    override fun onListenerDisconnected() { callKeys.clear() }

    override fun onNotificationRemoved(sbn: android.service.notification.StatusBarNotification) {
        callKeys.remove(sbn.key)
    }

    companion object {
        private val callKeys = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
        val hasActiveCall get() = callKeys.isNotEmpty()
    }

    /** A notification that can make a sound arrived (not ongoing, not EarHop's own, not silent): see AppRules.realPlaying. */
    override fun onNotificationPosted(sbn: android.service.notification.StatusBarNotification, rankingMap: RankingMap) {
        if (sbn.packageName == packageName) return
        if (sbn.notification.category == Notification.CATEGORY_CALL) callKeys.add(sbn.key) else callKeys.remove(sbn.key)
        if (sbn.isOngoing) return
        val r = Ranking()
        if (rankingMap.getRanking(sbn.key, r) && r.importance < android.app.NotificationManager.IMPORTANCE_DEFAULT) return
        AppRules.notificationAt = System.currentTimeMillis()
    }
}

/** Settings that shape automatic switching. All values live in the "earhop" preferences and are per device. */
object RuleStore {
    val devices = listOf("mac", "tab", "phone")
    private fun p(ctx: Context) = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)

    /** The priority order: any device names (as many as there are), then mac, tab and phone if missing. */
    fun priority(ctx: Context): List<String> {
        val saved = (p(ctx).getString("priority", "") ?: "").split(",").map { it.trim() }.filter { DeviceNames.valid(it) }.distinct()
        return saved + devices.filter { it !in saved }
    }

    fun setPriority(ctx: Context, list: List<String>) { p(ctx).edit().putString("priority", list.joinToString(",")).apply() }

    fun rules(ctx: Context): AutoGate.Rules {
        val pr = p(ctx)
        return AutoGate.Rules(
            quietEnabled = pr.getBoolean("quietOn", false),
            quietStartMin = pr.getInt("quietStart", 22 * 60),
            quietEndMin = pr.getInt("quietEnd", 7 * 60),
            wifiOnly = pr.getBoolean("wifiOnly", false),
            wifiNames = pr.getStringSet("wifiNames", emptySet()) ?: emptySet(),
            respectDnd = pr.getBoolean("respectDnd", false),
        )
    }

    @Suppress("DEPRECATION")
    fun ssid(ctx: Context): String? = try {
        val wm = ctx.applicationContext.getSystemService(Context.WIFI_SERVICE) as android.net.wifi.WifiManager
        val s = wm.connectionInfo?.ssid?.trim('"')
        if (s == null || s == "<unknown ssid>" || s.isEmpty()) null else s
    } catch (e: Exception) { null }

    fun dndOn(ctx: Context): Boolean = try {
        val f = (ctx.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).currentInterruptionFilter
        f != NotificationManager.INTERRUPTION_FILTER_ALL && f != NotificationManager.INTERRUPTION_FILTER_UNKNOWN
    } catch (e: Exception) { false }

    @Volatile private var gateAt = 0L
    @Volatile private var gateCached: String? = null

    /**
     * Reason automatic claiming should hold off right now, or null. Reading the Wi-Fi name and Do Not Disturb costs
     * system calls, so the answer is reused for 0.5 s: checked twice a second while the loop runs four times.
     */
    fun gate(ctx: Context): String? {
        val now = System.currentTimeMillis()
        if (now - gateAt < 500) return gateCached
        val c = Calendar.getInstance()
        gateCached = AutoGate.reason(rules(ctx), c.get(Calendar.HOUR_OF_DAY) * 60 + c.get(Calendar.MINUTE), ssid(ctx), dndOn(ctx))
        gateAt = now
        return gateCached
    }

    /** Per-device volume profile. */
    fun applyVolume(ctx: Context) {
        val pr = p(ctx)
        if (!pr.getBoolean("volumeOn", false)) return
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val pct = pr.getInt("volumePct", 40).coerceIn(0, 100)
            am.setStreamVolume(AudioManager.STREAM_MUSIC, am.getStreamMaxVolume(AudioManager.STREAM_MUSIC) * pct / 100, 0)
            EhLog.w("volume profile: set to $pct%")
        } catch (e: Exception) { EhLog.w("volume profile failed ${e.message}") }
    }
}

/** Per-app rules. Needs notification access, otherwise every app counts. */
object AppRules {
    private var cachedAt = 0L
    private var cached: Set<String>? = null

    fun hasAccess(ctx: Context): Boolean =
        android.provider.Settings.Secure.getString(ctx.contentResolver, "enabled_notification_listeners")
            ?.contains(ctx.packageName) == true

    fun activeSessions(ctx: Context): List<android.media.session.MediaController>? = runCatching {
        val manager = ctx.getSystemService(MediaSessionManager::class.java)
        manager.getActiveSessions(ComponentName(ctx, EarMediaListener::class.java))
    }.getOrNull()

    private fun playingPackages(ctx: Context): Set<String>? {
        val now = System.currentTimeMillis()
        if (now - cachedAt < 800) return cached
        cachedAt = now
        cached = activeSessions(ctx)?.filter { it.playbackState?.state == PlaybackState.STATE_PLAYING }
            ?.map { it.packageName }?.toSet()
        return cached
    }

    private fun set(ctx: Context, key: String) = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE).getStringSet(key, emptySet()) ?: emptySet()

    /** Music is active, but not only because of an ignored app. */
    fun effectivePlaying(ctx: Context, musicActive: Boolean): Boolean {
        if (!musicActive) return false
        val ignored = set(ctx, "ignoredApps")
        if (ignored.isEmpty()) return true
        val pk = playingPackages(ctx)
        return !fromIgnored(pk, if (pk.isNullOrEmpty()) foregroundApp(ctx) else null, ignored)
    }

    /**
     * Whether the sound playing now comes only from apps that never switch. Apps that report their playback (a media
     * session) are judged by that; sound without one (Instagram and the like) is put down to the app on screen, when
     * usage access tells it. Unknown: not ignored, so the sound counts as before. Pure, unit tested.
     */
    fun fromIgnored(sessions: Set<String>?, foreground: String?, ignored: Set<String>): Boolean = when {
        ignored.isEmpty() -> false
        !sessions.isNullOrEmpty() -> sessions.all { it in ignored }
        foreground != null -> foreground in ignored
        else -> false
    }

    fun hasUsageAccess(ctx: Context): Boolean = try {
        val ops = ctx.getSystemService(Context.APP_OPS_SERVICE) as android.app.AppOpsManager
        ops.unsafeCheckOpNoThrow(android.app.AppOpsManager.OPSTR_GET_USAGE_STATS, android.os.Process.myUid(), ctx.packageName) ==
            android.app.AppOpsManager.MODE_ALLOWED
    } catch (e: Exception) { false }

    @Volatile private var fgApp: String? = null
    private var fgQueriedAt = 0L

    /** The app on screen, from usage events (needs usage access), or null. Read at most once a second. */
    fun foregroundApp(ctx: Context): String? {
        val now = System.currentTimeMillis()
        if (now - fgQueriedAt < 1000) return fgApp
        val since = if (fgQueriedAt == 0L) now - 6 * 3_600_000L else fgQueriedAt - 2000
        fgQueriedAt = now
        try {
            val um = ctx.getSystemService(Context.USAGE_STATS_SERVICE) as android.app.usage.UsageStatsManager
            val ev = um.queryEvents(since, now)
            val e = android.app.usage.UsageEvents.Event()
            while (ev.hasNextEvent()) {
                ev.getNextEvent(e)
                if (e.eventType == android.app.usage.UsageEvents.Event.ACTIVITY_RESUMED) fgApp = e.packageName
            }
        } catch (e: Exception) { }
        return fgApp
    }

    private var mediaSince: Long? = null
    /** When the last notification that can make a sound arrived (EarMediaListener). */
    @Volatile var notificationAt = 0L

    /** OEMs can hide other players. In that case, require sustained sound before advertising playback. */
    fun handoffPlaying(ctx: Context, audio: AudioManager, now: Long, suppress: Boolean): Boolean {
        if (suppress || !audio.isMusicActive) {
            mediaSince = null
            return false
        }
        val usages = runCatching { audio.activePlaybackConfigurations.map { it.audioAttributes.usage } }.getOrDefault(emptyList())
        if (onlyTransientAudio(usages)) {
            mediaSince = null
            return false
        }
        val since = mediaSince ?: now.also { mediaSince = it }
        val session = !playingPackages(ctx).isNullOrEmpty()
        return fixedMediaCounts(session, now - since, notificationAt in (since - 3000)..(since + 1000))
    }

    fun fixedMediaCounts(mediaSession: Boolean, continuousMs: Long, nearNotification: Boolean): Boolean =
        mediaSession || continuousMs >= if (nearNotification) 4000 else 1750

    fun isCall(mode: Int, hasCallNotification: Boolean): Boolean =
        mode == AudioManager.MODE_IN_CALL || mode == AudioManager.MODE_RINGTONE ||
            (mode == AudioManager.MODE_IN_COMMUNICATION && hasCallNotification)

    fun onlyTransientAudio(usages: List<Int>): Boolean = usages.isNotEmpty() && usages.none {
        it == AudioAttributes.USAGE_MEDIA || it == AudioAttributes.USAGE_GAME || it == AudioAttributes.USAGE_UNKNOWN
    }

    /** A preferred app is playing, so claim without waiting out the minimum play time. */
    fun preferredPlaying(ctx: Context): Boolean {
        val pref = set(ctx, "preferredApps")
        if (pref.isEmpty()) return false
        return playingPackages(ctx)?.any { it in pref } ?: false
    }
}
