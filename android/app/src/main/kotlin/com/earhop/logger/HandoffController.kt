package com.earhop.logger

import android.content.Context
import android.bluetooth.BluetoothProfile
import android.os.SystemClock
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.view.KeyEvent
import java.util.concurrent.Executors

internal const val HANDOFF_PLAYBACK_DELAY_MS = 50L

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
    fun earbudsChanged() = synchronized(lock) { core.earbudsChanged() }
    fun takeAutoClaimedPair(): String? = synchronized(lock) {
        if (core.pending != null) null else autoClaimedPair.also { autoClaimedPair = null }
    }
    @Volatile var airPodsReleasedForHandoff = false

    private val auto get() = prefs.getBoolean("auto", true)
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

    /** Resume with the explicit play key. Never a toggle, so it can never pause audio that is already playing. */
    private fun resumePlayback() {
        mediaKey(KeyEvent.KEYCODE_MEDIA_PLAY)
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            if (!am.isMusicActive) EhLog.w("handoff: play key sent but nothing plays yet (the player may ignore media keys)")
        }, 2000)
    }

    private fun mediaKey(code: Int) {
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
            am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
        } catch (e: Exception) { EhLog.w("handoff: media key failed ${e.message}") }
    }

    private fun ownerPeer(profile: String? = null): String? {
        val now = System.currentTimeMillis()
        return EhState.peers.values.firstOrNull {
            it.owner && now - it.seenAt < 5000 && (profile == null || it.prof.isEmpty() || it.prof == profile)
        }?.name
    }

    /** When another device was last seen holding the earbuds (for the settle wait before a claim). */
    @Volatile private var lastPeerOwnerAt = 0L

    private fun run(list: List<HandoffAction>) {
        for (a in list) when (a) {
            is HandoffAction.Claim -> claim(a.reason, a.manual)
            is HandoffAction.Release -> release(a.reason)
            is HandoffAction.Pause -> { EhLog.w("pause: ${a.reason}"); pausePlayback() }
            is HandoffAction.Resume -> { EhLog.w("resume: ${a.reason}"); resumePlayback() }
            is HandoffAction.Info -> EhLog.w("info: ${a.text}")
            is HandoffAction.SafeMode -> {
                EhState.safeMode = a.on
                EhLog.w(if (a.on) "safe: auto switching paused after ${core.failures} failed switches" else "info: auto switching resumed")
            }
        }
    }

    private fun claim(reason: String, manual: Boolean) {
        EhLog.w("claim: taking the $buds ($reason)")
        // Galaxy Buds can take several seconds to accept a connection after leaving another device.
        val waits = if (Earbuds.isBuds(ctx)) 80 else 40
        val automatic = Earbuds.automatic(ctx)
        val automaticMedia = automatic && reason == "playing here"
        val confirmConnection = !automatic || automaticMedia
        val activeProfile = if (Earbuds.isBuds(ctx)) "buds" else "airpods"
        val claimFilter = filter
        fun superseded(): Boolean {
            val selected = Earbuds.choice(ctx)
            return selected != "auto" && selected != activeProfile
        }
        worker.execute {
            var ok = false
            var blocked = false
            var routeUnconfirmed = false
            val verifyMedia = confirmConnection && reason == "playing here" && android.os.Build.VERSION.SDK_INT >= 28
            val verifyCall = activeProfile == "airpods" && reason == "call here"
            val audio = ctx.getSystemService(AudioManager::class.java)
            var mediaHold: AudioFocusRequest? = null
            var requestedFilter: String? = null
            var requestedProfile = activeProfile
            var fallbackProfile: String? = null
            try {
                // Connecting while another device still holds the earbuds is slow and often fails, so give it up to 8 s to let go.
                val holder = ownerPeer(activeProfile)
                if (!manual && activeProfile == "airpods" && holder != null) {
                    EhState.airPodsHandoffUntil = SystemClock.elapsedRealtime() + 15_000
                }
                if (!manual && holder != null && !isOwner()) {
                    EhState.stage = HandoffStage(HandoffStep.RELEASE, "Waiting for $holder to let go")
                    val t0 = System.currentTimeMillis()
                    while (!superseded() && System.currentTimeMillis() - t0 < 8000 && ownerPeer(activeProfile) != null && !isOwner()) Thread.sleep(150)
                    EhLog.w("claim: waited ${System.currentTimeMillis() - t0} ms for $holder to let go")
                }
                // The earbuds need a moment to finish with the old device (its "let go" can come before their link is
                // down). Connecting at once skipped their connect chime and left the playing audio muffled (2026-11-30).
                // Also when its "let go" came just before this claim, or was missed: a device held them in the last 3 s.
                if (!superseded() && !manual && ownerPeer(activeProfile) == null && !isOwner() &&
                    (holder != null || System.currentTimeMillis() - lastPeerOwnerAt < 3000)) {
                    EhState.stage = HandoffStage(HandoffStep.SETTLE, "Letting the $buds settle")
                    if (activeProfile == "airpods" && verifyMedia) {
                        // A fast release report can precede the AirPods' audio profile teardown.
                        val deadline = android.os.SystemClock.elapsedRealtime() + 2250
                        while (!superseded() && android.os.SystemClock.elapsedRealtime() < deadline && !isOwner()) Thread.sleep(100)
                    } else {
                        Thread.sleep(if (!confirmConnection) 1500L else if (activeProfile == "buds") 750L else 1000L)
                    }
                }
                for (attempt in 1..2) {
                    if (superseded() || verifyCall && !EhState.call) break
                    if (!confirmConnection && !verifyCall && isOwner()) { ok = true; break }
                    if (confirmConnection && !manual && ownerPeer(activeProfile) != null && !isOwner()) break
                    EhState.stage = HandoffStage(HandoffStep.CONNECT, "Connecting here")
                    if (attempt == 1 && verifyMedia) {
                        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).build())
                            .build()
                        if (runCatching { audio.requestAudioFocus(request) }.getOrNull() == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                            mediaHold = request
                            EhLog.w("media: holding $buds playback until stereo settles")
                        }
                    }
                    if (!isOwner() && !(verifyCall && claimer.callRouteMatches(claimFilter))) {
                        requestedFilter = claimFilter
                        if (claimer.take(claimFilter) == null) {
                            blocked = true
                            if (confirmConnection && !verifyCall) break
                        }
                    }
                    if (verifyCall) {
                        EhState.stage = HandoffStage(HandoffStep.CONFIRM, "Waiting for AirPods call audio")
                        val ringingDeadline = SystemClock.elapsedRealtime() + 45_000
                        while (!superseded() && EhState.call && audio.mode == AudioManager.MODE_RINGTONE &&
                            SystemClock.elapsedRealtime() < ringingDeadline) Thread.sleep(150)
                        if (audio.mode == AudioManager.MODE_RINGTONE || !EhState.call || superseded()) break
                        val routeDeadline = SystemClock.elapsedRealtime() + 3000
                        while (!superseded() && EhState.call && SystemClock.elapsedRealtime() < routeDeadline) {
                            if (claimer.callRouteMatches(claimFilter)) { ok = true; break }
                            Thread.sleep(150)
                        }
                        if (ok || isOwner() || blocked) break
                        continue
                    }
                    EhState.stage = HandoffStage(HandoffStep.CONFIRM, if (verifyMedia) "Confirming stereo output" else "Confirming connection")
                    var consecutive = 0
                    val disconnected = MediaRouteHold()
                    for (i in 0 until waits) {
                        if (superseded()) break
                        Thread.sleep(150)
                        consecutive = if (isOwner()) consecutive + 1 else 0
                        if (consecutive >= if (confirmConnection) 4 else 1) {
                            if (verifyMedia) {
                                if (automaticMedia || routeUnconfirmed) claimer.makeActive(claimFilter)
                                ok = runCatching {
                                    claimer.verifyMediaRoute(claimFilter, if (mediaHold != null) HANDOFF_PLAYBACK_DELAY_MS else 0L, ::superseded)
                                }.getOrDefault(false) && isOwner() && audio.mode == AudioManager.MODE_NORMAL
                                routeUnconfirmed = !ok
                                EhLog.w("claim: $buds media route ${if (ok) "confirmed" else "unconfirmed"}")
                            } else ok = true
                            break
                        }
                        if (verifyMedia && attempt == 1 && disconnected.update(
                                ready = claimer.mediaConnectionState(filter) == BluetoothProfile.STATE_DISCONNECTED,
                                now = SystemClock.elapsedRealtime(), interval = 2400)
                        ) {
                            EhLog.w("claim: $buds link stayed disconnected after connect request")
                            break
                        }
                    }
                    if (ok) break
                    if (attempt == 1) EhLog.w("claim: not connected yet, retrying once")
                }
                // Automatic earbuds: the active pair did not come and nobody else holds any earbuds, so maybe you switched
                // pairs. Try the other pair once; if it connects, the service makes it the active pair and the other
                // devices follow it (they learn the pair from the device holding it).
                if (!superseded() && !verifyCall && !ok && !blocked && ownerPeer() == null &&
                    (!automaticMedia || !isOwner()) && Earbuds.automatic(ctx)) {
                    val other = Earbuds.otherFilter(ctx)
                    val otherName = if (Earbuds.isBuds(ctx)) "AirPods" else "Buds"
                    EhLog.w("claim: the $buds did not connect and no device holds earbuds, trying the $otherName (Automatic)")
                    EhState.stage = HandoffStage(HandoffStep.CONNECT, "Trying the $otherName")
                    requestedFilter = other
                    requestedProfile = if (activeProfile == "buds") "airpods" else "buds"
                    claimer.take(other)
                    val otherWaits = if (Earbuds.isBuds(ctx)) 40 else 80
                    for (i in 0 until otherWaits) {
                        if (superseded()) break
                        Thread.sleep(150)
                        if (!connectedTo(other)) continue
                        if (verifyMedia) {
                            claimer.makeActive(other)
                            ok = runCatching {
                                claimer.verifyMediaRoute(other, if (mediaHold != null) HANDOFF_PLAYBACK_DELAY_MS else 0L, ::superseded)
                            }.getOrDefault(false)
                            routeUnconfirmed = !ok
                            EhLog.w("claim: $otherName media route ${if (ok) "confirmed" else "unconfirmed"}")
                        } else ok = true
                        break
                    }
                    EhLog.w(if (ok) "claim: the $otherName connected, using them from now on" else "claim: the $otherName did not connect either")
                    if (ok) fallbackProfile = requestedProfile
                }
                if (ok && verifyMedia && !superseded()) RuleStore.applyVolume(ctx)
            } catch (e: Exception) { EhLog.w("claim: error ${e.message}") } finally {
                mediaHold?.let {
                    if (automaticMedia && !ok && !superseded()) mediaKey(KeyEvent.KEYCODE_MEDIA_PAUSE)
                    runCatching { audio.abandonAudioFocusRequest(it) }
                    EhLog.w("media: released $buds playback hold")
                }
            }
            if (superseded() || verifyCall && (!EhState.call || audio.mode == AudioManager.MODE_RINGTONE)) {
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
                verifyCall -> "Android did not route call audio to the AirPods"
                routeUnconfirmed && audio.mode != AudioManager.MODE_NORMAL -> "$buds are in call audio mode. Stereo media is unavailable."
                routeUnconfirmed -> "$buds connected, but Android did not keep media routed to them"
                holder != null -> "$holder is still connected to the $buds"
                else -> "the $buds did not accept the connection. Connect from Bluetooth settings"
            }
            EhState.stage = null
            EhState.lastFailure = failure
            val acts = synchronized(lock) {
                if (ok) autoClaimedPair = fallbackProfile
                if (!ok && verifyCall && isOwner()) {
                    core.claimCancelled()
                    emptyList()
                } else core.claimFinished(ok, manual, failure, System.currentTimeMillis())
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
            try { claimer.release(filter); Thread.sleep(300) } catch (e: Exception) { EhLog.w("release: error ${e.message}") }
            var still = isOwner()
            var waited = 0
            while (still && waited < 3000) { Thread.sleep(150); waited += 150; still = isOwner() }
            EhLog.w("release: took ${System.currentTimeMillis() - t0} ms, still connected=$still")
            EhState.lastFailure = if (still) "the $buds are still connected to this device" else null
            if (!still) {
                if (handoff) airPodsReleasedForHandoff = true
                EhState.record("release", reason)
            }
            EhState.stage = null
            synchronized(lock) { core.releaseFinished(System.currentTimeMillis()) }
            // Only a manual release reports back to the screen, tile or widget that asked for it.
            if (reason == "manual") { manualDone?.invoke(!still); manualDone = null }
        }
    }

    @Volatile private var manualDone: ((Boolean) -> Unit)? = null

    /** Take or Release from the screen, a tile or the widget. Always allowed, even in safe mode or while gated. */
    fun manual(take: Boolean, done: ((Boolean) -> Unit)? = null) {
        val acts = synchronized(lock) { if (take) core.manualClaim(System.currentTimeMillis()) else core.manualRelease(System.currentTimeMillis()) }
        if (acts.isEmpty()) { done?.invoke(false); return }
        manualDone = done
        EhLog.w("handoff: manual ${if (take) "take" else "release"}")
        run(acts)
    }

    /** Set by the service before each tick: speaker fallback has the sound on this device's speaker. */
    @Volatile var onSpeaker = false
    /** Set by the service before each tick: the user unlocked this device in the last 30 s. */
    @Volatile var attention = false

    fun tick(playing: Boolean, ear: EarReading, owner: Boolean, call: Boolean, peers: Collection<PeerState>, fast: Boolean = false) {
        val paused = System.currentTimeMillis() < prefs.getLong("autoPausedUntil", 0)
        if (!auto || paused) {
            if (!wasOff) EhLog.w("handoff: automatic switching ${if (paused && auto) "paused" else "off"}")
            wasOff = true
            EhState.phase = if (owner) HandoffPhase.OWNER_IDLE else HandoffPhase.IDLE
            EhState.holdReason = "automatic switching is ${if (paused && auto) "paused" else "off"}"
            return
        }
        if (wasOff) { wasOff = false; EhLog.w("handoff: automatic switching on") }
        refreshSettings(fast)
        if (ownerPeer(if (Earbuds.isBuds(ctx)) "buds" else "airpods") != null) lastPeerOwnerAt = System.currentTimeMillis()
        val gate = if (!owner) RuleStore.gate(ctx) else null
        val input = HandoffInput(System.currentTimeMillis(), playing, ear, owner, call, peers, gate, onSpeaker, attention,
            if (Earbuds.isBuds(ctx)) "buds" else "airpods")
        val acts = synchronized(lock) { core.tick(input) }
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
        if (owner) EhState.lastFailure = null
        run(acts)
    }
}
