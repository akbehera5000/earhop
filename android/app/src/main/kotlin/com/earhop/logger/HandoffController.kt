package com.earhop.logger

import android.content.Context
import android.bluetooth.BluetoothProfile
import android.os.SystemClock
import android.media.AudioManager
import android.view.KeyEvent
import java.util.concurrent.Executors

internal const val HANDOFF_PLAYBACK_DELAY_MS = 50L

internal fun isTabS7Plus(model: String): Boolean = model.startsWith("SM-T97")

internal fun airPodsTakePolls(model: String, manual: Boolean, isAirPods: Boolean, finalAttempt: Boolean, waits: Int): Int =
    if (model == "SM-T970" && manual && isAirPods && finalAttempt) waits + 30 else waits

internal fun airPodsReleaseDelay(peer: PeerState?, now: Long): Long = when {
    peer == null || peer.owner || peer.prof != "airpods" || now - peer.seenAt !in 0L until 5000L -> 2250L
    peer.verifiedReleaseAt?.let { now - it in 0L until 5000L } == true -> 750L
    else -> 1000L
}

internal fun retryStalledAirPodsLink(state: Int?, elapsedMs: Long): Boolean =
    state == BluetoothProfile.STATE_CONNECTING && elapsedMs >= 3600

internal class MediaRouteHold {
    private var readySince: Long? = null

    fun update(ready: Boolean, now: Long, interval: Long): Boolean {
        if (!ready) {
            readySince = null
            return false
        }
        val began = readySince ?: now.also { readySince = it }
        return now - began >= interval
    }
}

enum class HandoffStep(val progress: Int) { RELEASE(2), SETTLE(2), CONNECT(3), CONFIRM(4) }
data class HandoffStage(val step: HandoffStep, val text: String)

/**
 * Runs the HandoffCore decisions on this device: connect and release through Claimer (hidden Bluetooth API),
 * pause and resume with explicit media keys, the switching stages for the screen, and the transition log.
 */
class HandoffController(
    private val ctx: Context,
    private val name: String,
    val claimer: Claimer,
    private val speakerRoute: SpeakerRoute,
    /** Name filter of the active earbuds; changes when the earbuds switch (automatic detection). */
    @Volatile var filter: String,
    /** Whether earbuds whose name contains the given filter are connected here (any pair, not only the active one). */
    private val connectedTo: (String) -> Boolean,
    private val isOwner: () -> Boolean,
) {
    /** The other pair connected during an Automatic claim. The service adopts it when the claim is finished. */
    @Volatile var autoClaimedPair: String? = null
        private set
    private val prefs = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)
    private val worker = Executors.newSingleThreadExecutor()
    val core = HandoffCore(HandoffSettings(deviceName = name))
    private var lastPhase: HandoffPhase? = null
    private var lastHold: String? = null
    private val lock = Any()
    fun handoffPending() = synchronized(lock) { core.pending != null }
    fun releaseForSpeaker(pair: String): Boolean? {
        synchronized(lock) {
            if (core.pinned) return false
            core.preserveMediaOnDisconnect(System.currentTimeMillis())
        }
        return claimer.release(pair)
    }
    fun earbudsChanged() = synchronized(lock) {
        EhState.lastFailure = null
        wearPlayer = null
        core.earbudsChanged()
    }
    fun takeAutoClaimedPair(): String? = synchronized(lock) {
        if (core.pending != null) null else autoClaimedPair.also { autoClaimedPair = null }
    }
    @Volatile var budsRelease: ReleasedTo? = null
    @Volatile var airPodsReleasedForHandoffUntil = 0L

    private val auto get() = prefs.getBoolean("auto", true)
    private val autoPaused get() = System.currentTimeMillis() < prefs.getLong("autoPausedUntil", 0)
    val canAdvertiseMedia get() = auto && !autoPaused && core.mediaReady
    val canPin get() = EhState.owner && auto && !autoPaused && !EhState.call && !handoffPending()
    val pinned get() = synchronized(lock) { core.pinned }

    fun setPinned(value: Boolean) = synchronized(lock) { core.setPinned(value, eligible = canPin) }
    data class ReleasedTo(val peer: String, val profile: String, val at: Long)
    @Volatile var releasedTo: ReleasedTo? = null
        private set
    var onMediaMove: ((String, String) -> Unit)? = null
    private data class InterruptedPlayer(
        val peer: String, val filter: String, val token: android.media.session.MediaSession.Token,
        val mediaId: String?, val queueId: Long, val position: Long, @Volatile var resumeUntil: Long = 0,
        val wearPauseAt: Long = 0,
    )
    @Volatile private var interrupted: InterruptedPlayer? = null

    @Volatile private var wearPlayer: InterruptedPlayer? = null

    private fun playingSession() = AppRules.activeSessions(ctx)?.singleOrNull {
        it.playbackState?.state == android.media.session.PlaybackState.STATE_PLAYING
    }

    private fun snapshotPlayer(session: android.media.session.MediaController, peer: String = "",
                               wearPauseAt: Long = 0): InterruptedPlayer? {
        val playback = session.playbackState ?: return null
        if (playback.state != android.media.session.PlaybackState.STATE_PLAYING) return null
        val position = playback.position + if (wearPauseAt > 0L && playback.position >= 0L && playback.lastPositionUpdateTime > 0L) {
            ((wearPauseAt - playback.lastPositionUpdateTime).coerceAtLeast(0L) * playback.playbackSpeed).toLong()
        } else 0L
        return InterruptedPlayer(peer, filter, session.sessionToken, session.metadata?.description?.mediaId,
            playback.activeQueueItemId, position, wearPauseAt = wearPauseAt)
    }

    private fun captureCallPlayer(peer: String): android.media.session.MediaController? {
        val session = playingSession() ?: return null
        interrupted = snapshotPlayer(session, peer) ?: return null
        return session
    }

    private fun pauseForWear(reason: String) {
        wearPlayer = null
        val session = playingSession()
        if (session != null) {
            val player = snapshotPlayer(session, wearPauseAt = SystemClock.elapsedRealtime())
            if (player != null && runCatching { session.transportControls.pause() }.isSuccess) {
                wearPlayer = player
                EhLog.w("pause: $reason")
                return
            }
        }
        if (session == null && AppRules.activeSessions(ctx).isNullOrEmpty()) mediaKey(KeyEvent.KEYCODE_MEDIA_PAUSE)
        synchronized(lock) { core.cancelWearResume() }
    }

    private fun resumeAfterWear(reason: String) {
        val player = wearPlayer ?: return
        wearPlayer = null
        if (player.filter != filter || !EhState.owner || EhState.call || mediaOutput != MediaOutput.EARBUDS) return
        val session = matchingPausedPlayer(player) ?: return
        runCatching { session.transportControls.play() }.onSuccess { EhLog.w("resume: $reason") }
    }

    private fun matchingPausedPlayer(player: InterruptedPlayer): android.media.session.MediaController? {
        val sessions = AppRules.activeSessions(ctx) ?: return null
        if (sessions.any { it.playbackState?.state == android.media.session.PlaybackState.STATE_PLAYING }) return null
        val session = sessions.firstOrNull { it.sessionToken == player.token } ?: return null
        val state = session.playbackState ?: return null
        return session.takeIf {
            state.state == android.media.session.PlaybackState.STATE_PAUSED &&
                (player.wearPauseAt == 0L || state.lastPositionUpdateTime >= player.wearPauseAt) &&
                session.metadata?.description?.mediaId == player.mediaId && state.activeQueueItemId == player.queueId &&
                kotlin.math.abs(state.position - player.position) <= 5000
        }
    }

    fun wantsCallReturn(now: Long, playing: Boolean, call: Boolean): Boolean {
        val player = interrupted ?: return false
        if (playing || filter != player.filter || !auto || autoPaused ||
            player.resumeUntil > 0 && now >= player.resumeUntil) {
            interrupted = null
            return false
        }
        val peers = EhState.peers.values.filter { now - it.seenAt < 5000 }
        if (call || peers.any { it.call } || peers.none { it.name == player.peer }) return false
        if (player.resumeUntil == 0L) player.resumeUntil = now + 20_000
        if (matchingPausedPlayer(player) == null) {
            interrupted = null
            return false
        }
        return true
    }

    private fun resumeInterruptedPlayer() {
        val player = interrupted ?: return
        if (!wantsCallReturn(System.currentTimeMillis(), EhState.playing, EhState.call)) return
        val session = matchingPausedPlayer(player) ?: return
        interrupted = null
        runCatching { session.transportControls.play() }
            .onSuccess { EhLog.w("media: requested Play on the original Android session after call") }
    }

    private var wasOff = false
    private val buds get() = Earbuds.short(ctx)

    init { EhState.controller = this }

    private fun refreshSettings(fast: Boolean) {
        core.settings.priority = RuleStore.priority(ctx)
        core.settings.requireEar = prefs.getBoolean("requireEar", false)
        core.settings.followAttention = prefs.getBoolean("followAttention", false)
        core.settings.pauseWhenOneOut = prefs.getBoolean("pauseOnOne", true)
        // With speaker fallback the earbuds stay connected while they are out, so putting them back in is noticed and
        // the sound can move back to them; otherwise this device lets go of them after 2 minutes out.
        core.settings.releaseAfterOutMs = 120_000L
        // A full second of steady playback before switching: reliability over speed.
        core.settings.minPlayMs = if (fast && Earbuds.fixedProfile(ctx) == null) 300L else 1000L
        core.settings.live = true
    }

    fun testPause() {
        EhLog.w("handoff: test pause")
        pausePlayback()
    }

    fun clearSafeMode() {
        synchronized(lock) { core.clearSafeMode() }
        EhState.safeMode = false
        EhLog.w("handoff: auto switching resumed")
    }

    /** Pause whatever is playing: the explicit pause key plus a brief audio focus grab so players like YouTube stop. */
    private fun pausePlayback() {
        mediaKey(KeyEvent.KEYCODE_MEDIA_PAUSE)
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val req = android.media.AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(android.media.AudioAttributes.Builder()
                    .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                    .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC).build())
                .setOnAudioFocusChangeListener { }.build()
            am.requestAudioFocus(req)
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                try { am.abandonAudioFocusRequest(req) } catch (x: Exception) { }
            }, 1500)
        } catch (e: Exception) { EhLog.w("handoff: focus pause failed ${e.message}") }
    }

    private fun mediaKey(code: Int) {
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
            am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
        } catch (e: Exception) { EhLog.w("handoff: media key failed ${e.message}") }
    }

    private data class PeerPin(val stamp: Long, val until: Long, val profile: String)
    private val peerPins = HashMap<String, PeerPin>()

    fun receivePin(dev: String, profile: String, pinned: Boolean, stamp: Long) {
        val offset = ClockGuard.shared.offset(dev) ?: return
        val now = System.currentTimeMillis()
        if (!pinLeaseValid(stamp, now + offset)) return
        synchronized(lock) {
            val peer = EhState.peers[dev] ?: return
            if (stamp <= (peerPins[dev]?.stamp ?: 0) ||
                pinned && (!peer.owner || peer.prof != profile || now - peer.seenAt >= 5000)) return
            peerPins[dev] = PeerPin(stamp, if (pinned) minOf(stamp - offset, now) + 12_000 else 0, profile)
        }
    }

    fun invalidatePin(dev: String, stamp: Long) = synchronized(lock) {
        peerPins[dev]?.let { peerPins[dev] = it.copy(stamp = maxOf(stamp, it.stamp), until = 0) }
    }

    private fun pinnedOwner(profile: String): String? = synchronized(lock) {
        val now = System.currentTimeMillis()
        EhState.peers.values.firstOrNull { peer ->
            peer.owner && peer.prof == profile &&
                peerPins[peer.name]?.let { it.profile == profile && it.until > now } == true
        }?.name
    }

    private fun ownerPeer(profile: String? = null) = EhState.holder(profile)?.name

    /** When another device was last seen holding the earbuds (for the settle wait before a claim). */
    @Volatile private var lastPeerOwnerAt = 0L
    @Volatile private var lastMediaOwner: ReleasedTo? = null
    private val checkingCallReturn = java.util.concurrent.atomic.AtomicBoolean()

    private fun run(list: List<HandoffAction>) {
        for (a in list) when (a) {
            is HandoffAction.Claim -> claim(a.reason, a.manual)
            is HandoffAction.Release -> release(a.reason)
            is HandoffAction.Pause -> {
                if (a.reason.startsWith("earbud removed")) {
                    pauseForWear(a.reason)
                    continue
                }
                EhLog.w("pause: ${a.reason}")
                val player = if (a.reason.startsWith("call on ")) captureCallPlayer(a.reason.removePrefix("call on ")) else null
                if (player != null) runCatching { player.transportControls.pause() }.onFailure {
                    interrupted = null
                    pausePlayback()
                } else pausePlayback()
            }
            is HandoffAction.Resume -> resumeAfterWear(a.reason)
            is HandoffAction.Info -> EhLog.w("info: ${a.text}")
            is HandoffAction.SafeMode -> {
                EhState.safeMode = a.on
                EhLog.w(if (a.on) "safe: auto switching paused after ${core.failures} failed switches" else "info: auto switching resumed")
            }
        }
    }

    private fun claim(reason: String, manual: Boolean) {
        val buds = Earbuds.short(ctx)
        val requestedAt = SystemClock.elapsedRealtime()
        val profile = if (Earbuds.isBuds(ctx)) "buds" else "airpods"
        val previousOwner = ownerPeer(profile) ?: lastMediaOwner?.takeIf {
            it.profile == profile && System.currentTimeMillis() - it.at < 3000
        }?.peer
        EhLog.w("claim: taking the $buds ($reason)")
        // Galaxy Buds can take several seconds to accept a connection after leaving another device.
        val waits = if (Earbuds.isBuds(ctx)) 80 else 40
        val automatic = Earbuds.automatic(ctx)
        val mediaMove = reason == "playing here"
        val automaticMedia = automatic && mediaMove
        val confirmConnection = !automatic || mediaMove
        val returning = interrupted?.resumeUntil?.let { it > 0L } == true
        val activeProfile = if (Earbuds.isBuds(ctx)) "buds" else "airpods"
        val claimFilter = filter
        val takingPlayer = if (mediaMove && !returning) playingSession()?.let {
            snapshotPlayer(it, wearPauseAt = requestedAt)
        } else null
        fun explicitlyPaused() = takingPlayer?.let { !EhState.playing && matchingPausedPlayer(it) != null } == true
        if (mediaMove) settlingMediaRoute = true
        fun superseded(): Boolean {
            val selected = Earbuds.choice(ctx)
            return reason == "call here" && !EhState.call || pinnedOwner(activeProfile) != null || (!manual && core.handoffWearHold != null) || selected != "auto" && selected != activeProfile || mediaMove && filter != claimFilter ||
                mediaMove && (core.cancelMediaClaim || explicitlyPaused() || autoPaused || !auto || EhState.call ||
                    mediaOutput == MediaOutput.OTHER && !returning)
        }
        worker.execute {
            var ok = false
            var attempts = 0
            var askedForCallLink = false
            var callConnectAccepted = false
            var blocked = false
            var routeUnconfirmed = false
            val tablet = isTabS7Plus(android.os.Build.MODEL)
            val verifyMedia = mediaMove && android.os.Build.VERSION.SDK_INT >= 28 && (returning || !tablet)
            val verifyTabletRoute = mediaMove && tablet && !verifyMedia
            val verifyCall = reason == "call here"
            val audio = ctx.getSystemService(AudioManager::class.java)
            var requestedFilter: String? = null
            var connectedAt = 0L
            var connectRequestedAt = 0L
            var requestedProfile = activeProfile
            var fallbackProfile: String? = null
            fun confirmRoute(target: String, activate: Boolean): Boolean {
                if (superseded() || !connectedTo(target)) return false
                if (!verifyMedia && !verifyTabletRoute) return true
                if (connectedAt == 0L) {
                    connectedAt = SystemClock.elapsedRealtime()
                    if (connectRequestedAt > 0) EhLog.w("claim: $buds A2DP connected in ${connectedAt - connectRequestedAt} ms")
                }
                if (!verifyTabletRoute && (activate || speakerRoute.musicOutput(target) == MediaOutput.SPEAKER)) {
                    claimer.makeActive(target)
                    if (speakerRoute.musicOutput(target) == MediaOutput.SPEAKER) {
                        speakerRoute.toEarbuds(target) { !superseded() && connectedTo(target) }
                    }
                }
                val confirmed = runCatching {
                    if (verifyTabletRoute) {
                        val routeStartedAt = SystemClock.elapsedRealtime()
                        val hold = MediaRouteHold()
                        var requestedRoute = false
                        var selected = false
                        while (!superseded() && connectedTo(target) && audio.mode == AudioManager.MODE_NORMAL) {
                            val now = SystemClock.elapsedRealtime()
                            val output = speakerRoute.musicOutput(target)
                            if (hold.update(output == MediaOutput.EARBUDS, now, 250)) {
                                selected = true
                                break
                            }
                            if (output == MediaOutput.OTHER || now - routeStartedAt >= 4000) break
                            if (!requestedRoute && output == MediaOutput.SPEAKER && now - routeStartedAt >= 750) {
                                requestedRoute = true
                                speakerRoute.toEarbuds(target) {
                                    !superseded() && connectedTo(target) && audio.mode == AudioManager.MODE_NORMAL &&
                                        SystemClock.elapsedRealtime() - routeStartedAt < 4000
                                }
                            }
                            Thread.sleep(100)
                        }
                        selected
                    } else claimer.verifyMediaRoute(target, HANDOFF_PLAYBACK_DELAY_MS, ::superseded)
                }.getOrDefault(false) && connectedTo(target) && audio.mode == AudioManager.MODE_NORMAL
                routeUnconfirmed = !confirmed
                return confirmed
            }
            var releaseDeadline = 0L
            var overallReleaseDeadline = 0L
            var waitingOn: String? = null
            fun routedHere() = isOwner() && (!mediaMove || activeProfile != "airpods" ||
                speakerRoute.musicOutput(claimFilter) == MediaOutput.EARBUDS)
            fun waitForRelease(): Boolean {
                if (manual || routedHere()) return !superseded()
                var holder = ownerPeer(activeProfile)
                while (holder != null && !superseded() && !routedHere()) {
                    val now = SystemClock.elapsedRealtime()
                    if (overallReleaseDeadline == 0L) overallReleaseDeadline = now + 13_000
                    if (holder != waitingOn) {
                        releaseDeadline = minOf(now + if (waitingOn == null) 8000 else 5000, overallReleaseDeadline)
                        waitingOn = holder
                        EhState.stage = HandoffStage(HandoffStep.RELEASE, "Waiting for $holder to let go")
                        EhLog.w("claim: waiting for $holder to let go")
                    }
                    if (now >= releaseDeadline) break
                    Thread.sleep(75)
                    holder = ownerPeer(activeProfile)
                }
                return !superseded() && (holder == null || routedHere())
            }
            try {
                // Connecting while another device still holds the earbuds is slow and often fails, so give it up to 8 s to let go.
                val holder = ownerPeer(activeProfile)
                val fromTablet = (holder ?: previousOwner)?.let { DeviceBook.kind(ctx, it) == DeviceKind.TABLET } == true
                if (!manual && activeProfile == "airpods" && holder != null) {
                    EhState.airPodsHandoffUntil = SystemClock.elapsedRealtime() + 15_000
                }
                waitForRelease()
                // The earbuds need a moment to finish with the old device (its "let go" can come before their link is
                // down). Connecting at once skipped their connect chime and left the playing audio muffled (2026-11-30).
                // Also when its "let go" came just before this claim, or was missed: a device held them in the last 3 s.
                if (!superseded() && !manual && ownerPeer(activeProfile) == null && !isOwner() &&
                    (holder != null || System.currentTimeMillis() - lastPeerOwnerAt < 3000)) {
                    EhState.stage = HandoffStage(HandoffStep.SETTLE, "Letting the $buds settle")
                    if (activeProfile == "airpods" && mediaMove) {
                        // A fast release report can precede the AirPods' audio profile teardown.
                        val started = SystemClock.elapsedRealtime()
                        while (!superseded() && !isOwner()) {
                            val peer = (holder ?: previousOwner)?.let { EhState.peers[it] }
                            val settle = airPodsReleaseDelay(peer, System.currentTimeMillis())
                            if (SystemClock.elapsedRealtime() - started >= settle) {
                                EhLog.w("claim: AirPods release settled after $settle ms")
                                break
                            }
                            Thread.sleep(50)
                        }
                    } else {
                        Thread.sleep(if (verifyCall && holder != null) 300L else if (!confirmConnection) 1500L else if (activeProfile == "buds") 750L else 1000L)
                    }
                }
                val maxAttempts = 2
                for (attempt in 1..maxAttempts) {
                    if (superseded() || verifyCall && !EhState.call) break
                    if (!confirmConnection && !verifyCall && isOwner()) { ok = true; break }
                    val lateHolder = !manual && ownerPeer(activeProfile) != null
                    if (!waitForRelease()) break
                    if (lateHolder) {
                        Thread.sleep(300)
                        if (!waitForRelease()) break
                    }
                    attempts = attempt
                    EhState.stage = HandoffStage(HandoffStep.CONNECT, "Connecting here")
                    if (!isOwner() && !(verifyCall && claimer.callRouteMatches(claimFilter))) {
                        requestedFilter = claimFilter
                        connectRequestedAt = SystemClock.elapsedRealtime()
                        connectedAt = 0L
                        val take = claimer.take(claimFilter)
                        if (verifyCall && take == true) callConnectAccepted = true
                        if (take == null) {
                            blocked = true
                            if (confirmConnection && !verifyCall) break
                        }
                    }
                    if (verifyCall) {
                        if (!askedForCallLink && !claimer.callRouteMatches(claimFilter)) {
                            askedForCallLink = true
                            claimer.requestCallLink(claimFilter)
                        }
                        EhState.stage = HandoffStage(HandoffStep.CONFIRM, "Waiting for $buds call audio")
                        val ringingDeadline = SystemClock.elapsedRealtime() + 45_000
                        while (!superseded() && EhState.call && audio.mode == AudioManager.MODE_RINGTONE &&
                            SystemClock.elapsedRealtime() < ringingDeadline) Thread.sleep(150)
                        if (audio.mode == AudioManager.MODE_RINGTONE || !EhState.call || superseded()) break
                        val routeStarted = SystemClock.elapsedRealtime()
                        var airPodsLinkExpected = activeProfile == "airpods" && callConnectAccepted
                        while (!superseded() && EhState.call) {
                            if (claimer.callRouteMatches(claimFilter)) { ok = true; break }
                            airPodsLinkExpected = airPodsLinkExpected || activeProfile == "airpods" && connectedTo(claimFilter)
                            if (!waitingForCallRoute(SystemClock.elapsedRealtime() - routeStarted, airPodsLinkExpected)) break
                            Thread.sleep(150)
                        }
                        if (ok || isOwner() || blocked) break
                        continue
                    }
                    EhState.stage = HandoffStage(HandoffStep.CONFIRM, when {
                        verifyMedia -> "Confirming stereo output"
                        verifyTabletRoute -> "Confirming $buds audio output"
                        else -> "Confirming connection"
                    })
                    var consecutive = 0
                    val disconnected = MediaRouteHold()
                    // The Tab S7+ can finish an accepted AirPods connection after the final normal timeout.
                    val polls = airPodsTakePolls(android.os.Build.MODEL, manual, activeProfile == "airpods",
                        attempt == maxAttempts && !blocked && requestedFilter == claimFilter, waits)
                    val confirmAirPodsNow = verifyMedia && activeProfile == "airpods" && !isTabS7Plus(android.os.Build.MODEL)
                    for (i in 0 until polls) {
                        if (superseded()) break
                        if (!manual && !isOwner() && ownerPeer(activeProfile) != null && !waitForRelease()) break
                        Thread.sleep(150)
                        val connected = if (confirmAirPodsNow) connectedTo(claimFilter) else isOwner()
                        consecutive = if (connected) consecutive + 1 else 0
                        // The stereo probe already requires a stable route after the AirPods connect.
                        if (consecutive >= if (!confirmAirPodsNow && (verifyMedia || !mediaMove && confirmConnection)) 4 else 1) {
                            ok = confirmRoute(claimFilter, automaticMedia || routeUnconfirmed)
                            if (verifyMedia || verifyTabletRoute) EhLog.w("claim: $buds media route ${if (ok) "confirmed" else "unconfirmed"}")
                            break
                        }
                        if (mediaMove && attempt == 1) {
                            val link = claimer.mediaConnectionState(claimFilter)
                            val now = SystemClock.elapsedRealtime()
                            if (disconnected.update(link == BluetoothProfile.STATE_DISCONNECTED, now, 2400)) {
                                EhLog.w("claim: $buds link stayed disconnected after connect request")
                                break
                            }
                            if (fromTablet && !tablet && activeProfile == "airpods" && connectRequestedAt > 0 &&
                                retryStalledAirPodsLink(link, now - connectRequestedAt)) {
                                EhLog.w("claim: $buds link still connecting after ${now - connectRequestedAt} ms, retrying")
                                break
                            }
                        }
                    }
                    if (ok) break
                    if (attempt < maxAttempts && !superseded()) EhLog.w("claim: not connected yet, retrying once")
                }
                // Automatic earbuds: the active pair did not come and nobody else holds any earbuds, so maybe you switched
                // pairs. Try the other pair once; if it connects, the service makes it the active pair and the other
                // devices follow it (they learn the pair from the device holding it).
                if (manual && !superseded() && !mediaMove && !verifyCall && !ok && !blocked && ownerPeer() == null &&
                    !isOwner() && Earbuds.automatic(ctx)) {
                    val other = Earbuds.otherFilter(ctx)
                    val otherName = if (Earbuds.isBuds(ctx)) "AirPods" else "Buds"
                    EhLog.w("claim: the $buds did not connect and no device holds earbuds, trying the $otherName (Automatic)")
                    EhState.stage = HandoffStage(HandoffStep.CONNECT, "Trying the $otherName")
                    requestedFilter = other
                    requestedProfile = if (activeProfile == "buds") "airpods" else "buds"
                    attempts++
                    claimer.take(other)
                    val otherWaits = if (Earbuds.isBuds(ctx)) 40 else 80
                    var checkedPrimary = false
                    for (i in 0 until otherWaits) {
                        if (superseded()) break
                        Thread.sleep(150)
                        // A delayed callback from the original connect can arrive while we wait for the fallback.
                        val target = connectedClaimTarget(claimFilter, other) {
                            (it != claimFilter || !checkedPrimary) && connectedTo(it)
                        } ?: continue
                        ok = confirmRoute(target, activate = true)
                        if (target == other) {
                            if (ok) fallbackProfile = requestedProfile
                            break
                        }
                        checkedPrimary = true
                        if (ok) break
                    }
                    if (fallbackProfile != null) EhLog.w("claim: the $otherName connected, using them from now on")
                }
                if (!ok && !verifyCall && !superseded() && connectedTo(claimFilter)) {
                    ok = confirmRoute(claimFilter, activate = true)
                }
                if (ok && verifyMedia && !superseded()) RuleStore.applyVolume(ctx)
            } catch (e: Exception) { EhLog.w("claim: error ${e.message}") }
            val attemptedPair = requestedFilter
            if ((!ok || superseded()) && mediaMove && !EhState.call && attemptedPair != null &&
                connectedTo(attemptedPair)) runCatching { releaseForSpeaker(attemptedPair) }
            settlingMediaRoute = false
            if (superseded() || verifyCall && (!EhState.call || audio.mode == AudioManager.MODE_RINGTONE)) {
                EhLog.w("claim: cancelled (${core.mediaClaimCancellation ?: core.handoffWearHold ?: if (explicitlyPaused()) "player paused" else "call, route or selection changed"})")
                val selected = Earbuds.choice(ctx)
                if (selected != "auto" && selected != requestedProfile) {
                    requestedFilter?.let { runCatching { claimer.release(it) } }
                }
                EhState.stage = null
                synchronized(lock) { core.claimCancelled() }
                if (manual) { manualDone?.invoke(false); manualDone = null }
                return@execute
            }
            val holder = ownerPeer(activeProfile)
            val failure = if (ok) null else when {
                blocked -> "Bluetooth connection was blocked by the phone. Connect from Bluetooth settings"
                verifyCall -> "Android did not route call audio to the $buds"
                routeUnconfirmed && audio.mode != AudioManager.MODE_NORMAL -> "$buds are in call audio mode. Stereo media is unavailable."
                routeUnconfirmed -> "$buds connected, but Android did not keep media routed to them"
                holder != null -> "$holder is still connected to the $buds"
                else -> "the $buds did not accept the connection. Connect from Bluetooth settings"
            }
            EhState.stage = null
            EhState.lastFailure = failure?.let { HandoffFailure(activeProfile, it, callRoute = verifyCall && !blocked,
                tabletMedia = verifyTabletRoute && !blocked && attempts > 0) }
            val acts = synchronized(lock) {
                if (ok) autoClaimedPair = fallbackProfile
                if (!ok && verifyCall && isOwner()) {
                    core.claimCancelled()
                    emptyList()
                } else core.claimFinished(ok, manual, failure, System.currentTimeMillis())
            }
            val audioOnEarbuds = if (ok && mediaMove && !verifyMedia && !verifyTabletRoute && !superseded()) {
                if (speakerRoute.musicOutput(claimFilter) == MediaOutput.SPEAKER) {
                    speakerRoute.toEarbuds(claimFilter) {
                        !superseded() && connectedTo(claimFilter) && speakerRoute.musicOutput(claimFilter) != MediaOutput.OTHER
                    }
                }
                speakerRoute.musicOutput(claimFilter) == MediaOutput.EARBUDS
            } else ok && (verifyMedia || verifyTabletRoute)
            if (mediaMove || verifyCall) {
                val route = when {
                    !ok -> "unverified"
                    verifyCall -> "call"
                    verifyMedia -> "stereo"
                    audioOnEarbuds -> "earbuds"
                    else -> "bluetooth-only"
                }
                if (ok && verifyMedia && activeProfile == "airpods") {
                    EhState.airPodsStereoProbedAt = SystemClock.elapsedRealtime()
                }
                EhLog.w("audio move: $activeProfile route=$route attempts=$attempts elapsedMs=${SystemClock.elapsedRealtime() - requestedAt}")
            }
            if (ok && mediaMove && !manual && fallbackProfile == null) {
                if (returning) resumeInterruptedPlayer()
                else if (audioOnEarbuds && previousOwner != null) onMediaMove?.invoke(previousOwner, activeProfile)
            }
            if (ok) {
                val connected = when (fallbackProfile) { "airpods" -> "AirPods"; "buds" -> "Buds"; else -> buds }
                EhLog.w("claim: $connected connected here ($reason)")
                EhState.record("claim", reason)
                if (!verifyMedia && !verifyCall) RuleStore.applyVolume(ctx)
            }
            run(acts)
            if (manual) { manualDone?.invoke(ok); manualDone = null }
        }
    }

    /** When EarHop last let the earbuds go or changed pairs: a loss right after it is real (OwnerFilter). */
    @Volatile var letGoAt = 0L

    private fun release(reason: String) {
        letGoAt = System.currentTimeMillis()
        val profile = if (Earbuds.isBuds(ctx)) "buds" else "airpods"
        releasedTo = EhState.peers.keys.firstOrNull {
            reason == "$it started playing" || reason == "$it is playing" ||
                reason == "the earbuds came here by themselves while $it was taking them"
        }
            ?.let { ReleasedTo(it, profile, letGoAt) }
        val releasedAt = letGoAt
        val releaseFilter = filter
        val destination = releasedTo?.peer
        val buds = Earbuds.short(ctx)
        val budsDestination = if (profile == "buds") releasedTo?.peer ?:
            EhState.peers.keys.firstOrNull { reason == "call on $it" } else null
        EhLog.w("release: letting go of the $buds ($reason)")
        // An open Galaxy Buds status channel keeps the link busy and slows the disconnect, so close it first.
        val airPods = !Earbuds.isBuds(ctx)
        val handoff = airPods && reason != "manual" && reason != "out of ears"
        if (airPods) EhState.aacpClient?.suspendForRelease()
        if (handoff) EhState.airPodsHandoffUntil = SystemClock.elapsedRealtime() + 15_000
        worker.execute {
            EhState.stage = HandoffStage(HandoffStep.RELEASE, "Releasing $buds")
            val t0 = System.currentTimeMillis()
            EhState.budsClient?.suspend(5000)
            try { claimer.release(releaseFilter); Thread.sleep(300) } catch (e: Exception) { EhLog.w("release: error ${e.message}") }
            var still = connectedTo(releaseFilter)
            var waited = 0
            while (still && waited < if (destination == null) 3000 else 1200) {
                Thread.sleep(150); waited += 150; still = connectedTo(releaseFilter)
            }
            val receiver = destination?.let { EhState.peers[it] }
            if (still && filter == releaseFilter && letGoAt == releasedAt && !EhState.call &&
                receiver != null && receiver.playing && !receiver.owner &&
                System.currentTimeMillis() - receiver.seenAt < 5000) {
                EhLog.w("release: still connected, retrying for $destination")
                runCatching { claimer.release(releaseFilter) }
                val deadline = SystemClock.elapsedRealtime() + 1200
                while (still && SystemClock.elapsedRealtime() < deadline) {
                    Thread.sleep(150)
                    still = connectedTo(releaseFilter)
                }
            }
            if (profile == "buds" && letGoAt != releasedAt) {
                EhState.stage = null
                synchronized(lock) { core.releaseFinished(System.currentTimeMillis()) }
                return@execute
            }
            EhLog.w("release: took ${System.currentTimeMillis() - t0} ms, still connected=$still")
            EhState.lastFailure = if (still) HandoffFailure(profile, "the $buds are still connected to this device") else null
            if (!still) {
                if (handoff) airPodsReleasedForHandoffUntil = SystemClock.elapsedRealtime() + 3000
                if (budsDestination != null) budsRelease = ReleasedTo(budsDestination, profile, System.currentTimeMillis())
                EhState.record("release", reason)
            }
            EhState.stage = null
            synchronized(lock) {
                core.releaseFinished(System.currentTimeMillis(), stillConnected = still)
            }
            // Only a manual release reports back to the screen, tile or widget that asked for it.
            if (reason == "manual") { manualDone?.invoke(!still); manualDone = null }
        }
    }

    @Volatile private var manualDone: ((Boolean) -> Unit)? = null

    /** Take or Release from the screen, a tile or the widget. Always allowed, even in safe mode or while gated. */
    fun manual(take: Boolean, done: ((Boolean) -> Unit)? = null) {
        if (take) pinnedOwner(if (Earbuds.isBuds(ctx)) "buds" else "airpods")?.let { holder ->
            val message = "Earbuds are pinned on ${ClipSync.pretty(holder)}"
            EhLog.w("hold: $message")
            EhState.lastFailure = HandoffFailure(if (Earbuds.isBuds(ctx)) "buds" else "airpods", message)
            done?.invoke(false)
            return
        }
        val acts = synchronized(lock) { if (take) core.manualClaim(System.currentTimeMillis()) else core.manualRelease(System.currentTimeMillis()) }
        if (acts.isEmpty()) { done?.invoke(false); return }
        manualDone = done
        EhLog.w("handoff: manual ${if (take) "take" else "release"}")
        run(acts)
    }

    /** Set by the service before each tick: speaker fallback has the sound on this device's speaker. */
    @Volatile var onSpeaker = false
    @Volatile var mediaOutput = MediaOutput.UNKNOWN
    @Volatile private var settlingMediaRoute = false
    /** Set by the service before each tick: the user unlocked this device in the last 30 s. */
    @Volatile var attention = false

    fun tick(playing: Boolean, ear: EarReading, owner: Boolean, call: Boolean, peers: Collection<PeerState>, fast: Boolean = false) {
        val paused = autoPaused
        if (!owner || call || onSpeaker && EhState.playing || !auto || paused) wearPlayer = null
        if (!auto || paused) {
            synchronized(lock) { core.setPinned(false, false) }
            if (!wasOff) EhLog.w("handoff: automatic switching ${if (paused && auto) "paused" else "off"}")
            wasOff = true
            EhState.phase = if (owner) HandoffPhase.OWNER_IDLE else HandoffPhase.IDLE
            EhState.holdReason = "automatic switching is ${if (paused && auto) "paused" else "off"}"
            return
        }
        if (wasOff) { wasOff = false; EhLog.w("handoff: automatic switching on") }
        refreshSettings(fast)
        val activeProfile = if (Earbuds.isBuds(ctx)) "buds" else "airpods"
        val now = System.currentTimeMillis()
        ownerPeer(activeProfile)?.let {
            lastPeerOwnerAt = now
            lastMediaOwner = ReleasedTo(it, activeProfile, now)
        }
        if (owner && !handoffPending() && interrupted?.resumeUntil?.let { it > 0 } == true &&
            checkingCallReturn.compareAndSet(false, true)) {
            val player = interrupted
            worker.execute {
                try {
                    if (player != null && interrupted === player &&
                        claimer.verifyMediaRoute(player.filter, HANDOFF_PLAYBACK_DELAY_MS) {
                            interrupted !== player || EhState.call || EhState.playing
                        }) resumeInterruptedPlayer()
                } finally {
                    checkingCallReturn.set(false)
                }
            }
        }
        val gate = RuleStore.gate(ctx)
        val profile = if (Earbuds.isBuds(ctx)) "buds" else "airpods"
        val (input, acts) = synchronized(lock) {
            val heard = peers.map { peer ->
                if (peerPins[peer.name]?.let { it.profile == profile && it.until > now } == true)
                    peer.copy(pinned = true)
                else peer
            }
            val snapshot = HandoffInput(now, playing, ear, owner, call, heard, gate, onSpeaker, attention, profile,
                earbudOutput = mediaOutput == MediaOutput.EARBUDS,
                callReturn = interrupted?.resumeUntil?.let { it > 0L } == true && !EhState.playing,
                allowMediaClaim = mediaOutput != MediaOutput.OTHER, settlingMediaRoute = settlingMediaRoute)
            snapshot to core.tick(snapshot)
        }
        if (core.phase != lastPhase || acts.isNotEmpty()) {
            val names = acts.joinToString("; ") { it.toString() }
            EhLog.w("sm: ${lastPhase?.name?.lowercase() ?: "start"} -> ${core.phase.name.lowercase()} ${core.describe(input, if (Earbuds.isBuds(ctx)) "buds" else "airpods")}" +
                if (names.isEmpty()) "" else " actions=[$names]")
            lastPhase = core.phase
        }
        if (core.holdReason != lastHold) {
            core.holdReason?.let { EhLog.w("hold: not taking the $buds: $it") }
            lastHold = core.holdReason
        }
        EhState.phase = core.phase
        EhState.holdReason = core.holdReason
        EhState.safeMode = core.safeMode
        run(acts)
    }
}
