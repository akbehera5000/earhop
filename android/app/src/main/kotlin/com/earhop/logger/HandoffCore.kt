package com.earhop.logger

/** One ear reading plus where it came from: buds-rfcomm, airpods-beacon, airpods-direct, last-known, assumed or none. */
data class EarReading(val ear: String, val source: String, val confidence: String) {
    /** Only medium or high readings may pause or resume playback. */
    val trusted get() = confidence != "low" && ear != "unknown"
    val summary get() = "$ear/$source/$confidence"
    companion object { val UNKNOWN = EarReading("unknown", "none", "low") }
}

/** The explicit handoff states. Exactly one is current after every tick. Same names as the Mac. */
enum class HandoffPhase(val label: String) {
    IDLE("Ready"), OWNER_IDLE("Connected, paused"), PLAYING_WITHOUT_EARBUDS("Playing without earbuds"),
    CLAIM_PENDING("Switching here"), OWNER_PLAYING("Playing"), OWNER_PAUSED_BY_EAR_REMOVAL("Paused, earbud out"),
    RELEASE_PENDING("Letting go"), LOST_OWNERSHIP("Earbuds moved away"), CALL_PRIORITY("Call priority"), SAFE_MODE("Safe mode"),
}

sealed class HandoffAction {
    data class Claim(val reason: String, val manual: Boolean) : HandoffAction()
    data class Release(val reason: String) : HandoffAction()
    data class Pause(val reason: String) : HandoffAction()
    data class Resume(val reason: String) : HandoffAction()
    data class Info(val text: String) : HandoffAction()
    data class SafeMode(val on: Boolean) : HandoffAction()
}

data class HandoffSettings(
    var deviceName: String = "phone",
    /** Follow my attention: audio started on the device the user is using wins over a busy owner they are not using. */
    var followAttention: Boolean = false,
    var priority: List<String> = listOf("mac", "tab", "phone"),
    var live: Boolean = true,
    var cooldownMs: Long = 2000,
    var minPlayMs: Long = 1000,
    var quietMs: Long = 2000,
    var releaseAfterOutMs: Long = 120_000,
    var resumeWithinMs: Long = 120_000,
    var pauseWhenOneOut: Boolean = true,
    var safeModeAfter: Int = 3,
    /** Safe mode ends by itself after this long, or earlier when any device has the earbuds connected. */
    var safeModeMs: Long = 120_000,
    /** When false, an unknown ear state counts as "in" for claims. */
    var requireEar: Boolean = false,
    /** Android knows real call states, so a call claims even when no music plays. */
    var callNeedsPlaying: Boolean = false,
)

internal fun pinLeaseValid(stamp: Long, now: Long): Boolean =
    stamp > 0 && stamp > now - 12_000 && stamp <= now + 2_000

// The original connection request remains valid while a fallback is being tried.
internal fun connectedClaimTarget(primary: String, fallback: String, isConnected: (String) -> Boolean): String? =
    listOf(primary, fallback).firstOrNull(isConnected)

class HandoffInput(
    val now: Long, val playing: Boolean, val ear: EarReading, val owner: Boolean, val inCall: Boolean,
    val peers: Collection<PeerState>, val gate: String?,
    /** Speaker fallback has the sound on this device's own speaker while the earbuds are out. */
    val onSpeaker: Boolean = false,
    /** The user was active on this device (unlocked it) in the last 30 s. */
    val attention: Boolean = false,
    /** The earbuds this device uses ("airpods", "buds", "" unknown), to trust only the owner's reading of the same pair. */
    val profile: String = "",
    val earbudOutput: Boolean? = null,
    val callReturn: Boolean = false,
    val allowMediaClaim: Boolean = true,
    val settlingMediaRoute: Boolean = false,
)

/**
 * The handoff rule as a pure state machine, the same as HandoffCore.swift on the Mac: no Bluetooth, no keys, no
 * threads. The service feeds it one snapshot per tick and carries out the actions it returns, so every timeline can be
 * replayed in unit tests. Newest playback wins; priority only breaks a near tie; calls override; a device that let go
 * or lost the earbuds may not take them back until its own audio has really stopped.
 */
/**
 * Steadies "this device has the earbuds" (pure, tested, same as OwnerFilter on the Mac). Having them shows at once.
 * Losing them shows at once when EarHop let them go (within 15 s) or another device reports it has them; otherwise the
 * loss must last 2 s. A connection check that dropped for a moment paused the music as "lost the earbuds" (2026-12-01).
 */
class OwnerFilter {
    var shown = false; private set
    private var lostSince = 0L

    fun update(raw: Boolean, now: Long, releasedAt: Long, peerOwns: Boolean): Boolean {
        if (raw) { shown = true; lostSince = 0L; return true }
        if (!shown) return false
        if (now - releasedAt < 15_000 || peerOwns) { shown = false; lostSince = 0L; return false }
        if (lostSince == 0L) lostSince = now
        if (now - lostSince >= 2_000) { shown = false; lostSince = 0L }
        return shown
    }
}

class HandoffCore(var settings: HandoffSettings) {
    enum class Pending { CLAIM, RELEASE }

    var phase = HandoffPhase.IDLE; private set
    var pending: Pending? = null; private set
    var safeMode = false; private set
    var failures = 0; private set
    /** Why this device is not taking the earbuds while it plays, or null. */
    var holdReason: String? = null; private set
    var claimBlocked = false; private set
    val ears = EarPolicy({ settings.pauseWhenOneOut }, settings.resumeWithinMs)

    private var playingSince = 0L
    private var lastLocalPlayingAt = 0L
    private var earOutSince = 0L
    private var wearResumeReadyAt = 0L
    private var lastHandoff = 0L
    private var prevOwner = false
    private var playedOnEarbuds = false
    private var preserveOnLossUntil = 0L
    private var mediaAttempted = false
    private var confirmedOut = false
    private var pendingMedia = false
    val holdingMediaIntent get() = pendingMedia && mediaReady && !cancelMediaClaim
    @Volatile var mediaReady = false; private set
    @Volatile var mediaClaimCancellation: String? = null; private set
    val cancelMediaClaim get() = mediaClaimCancellation != null
    private var blockedAt = 0L
    private var lastPauseAt = -1_000_000L
    private var lastReleaseAt = -1_000_000L
    private var lostAt = -1_000_000L
    private var ownerSince = 0L
    private var yieldedForCall: String? = null
    private var callReleaseAttempts = 0
    private var lastCallReleasePeer: Pair<String, Long>? = null
    private var callReleaseRetryAt = 0L
    private var gateLoggedAt = -1_000_000L
    private var inCallPhase = false
    /**
     * The earbuds reconnect by themselves to a device they know when the owner lets go. If that happens here while
     * another device is taking them, this device did not ask for them and gives them up at once.
     */
    private var claimStartedAt = -1_000_000L
    private var claimWearFromOwner = false
    private var claimHasWearProof = false
    @Volatile var handoffWearHold: String? = null
        private set
    private var strayOwner = false
    private var peerOwners = setOf<String>()
    private var peerLetGoAt = -1_000_000L

    private fun prio(n: String) = settings.priority.indexOf(n).let { if (it < 0) 99 else it }

    /** After a failed claim the wait doubles (2, 4, 8 s) so a failing claim cannot loop quickly. */
    private val cooldownNow get() = settings.cooldownMs shl minOf(failures, 3)

    private fun block(now: Long) { claimBlocked = true; blockedAt = now }

    private fun startClaim(reason: String, manual: Boolean, now: Long, wearFromOwner: Boolean = false): List<HandoffAction> {
        if (pending != null) return emptyList()
        lastHandoff = now
        claimStartedAt = now
        claimWearFromOwner = wearFromOwner
        claimHasWearProof = !manual
        if (reason == "playing here" && settings.live) {
            mediaAttempted = true
            pendingMedia = true
            mediaClaimCancellation = null
        }
        if (settings.live) pending = Pending.CLAIM
        return listOf(HandoffAction.Claim(reason, manual))
    }

    var pinned = false
        private set

    fun setPinned(value: Boolean, eligible: Boolean) {
        pinned = value && eligible && settings.live && pending == null
    }

    private fun startRelease(reason: String, now: Long): List<HandoffAction> {
        if (pending != null) return emptyList()
        lastHandoff = now
        pinned = false
        if (settings.live) { pending = Pending.RELEASE; block(now); lastReleaseAt = now }
        return listOf(HandoffAction.Release(reason))
    }

    private fun pause(reason: String, now: Long): HandoffAction { lastPauseAt = now; return HandoffAction.Pause(reason) }

    /** A pause before letting go, skipped when EarHop paused a moment ago. */
    private fun pauseBeforeRelease(reason: String, now: Long): List<HandoffAction> =
        if (now - lastPauseAt < 6000) listOf(HandoffAction.Info("already paused by EarHop, letting go without a second key"))
        else listOf(pause(reason, now))

    // ---- results from the service ----

    /**
     * The active pair changed (Automatic earbuds): the old pair's ear state and "out of ears" time no longer apply.
     * Without this, a change of pair read as an earbud removal and paused, then resumed (2026-12-01).
     */
    fun earbudsChanged() {
        pinned = false
        claimHasWearProof = false
        ears.newPair()
        wearResumeReadyAt = 0L
        earOutSince = 0L
        ownerSince = 0L
        pairChanged = true
        confirmedOut = false
        mediaAttempted = false
        playedOnEarbuds = false
    }

    private var pairChanged = false

    fun manualClaim(now: Long) = startClaim("manual", true, now)
    fun manualRelease(now: Long) = startRelease("manual", now)

    private var safeSince = 0L

    fun claimFinished(ok: Boolean, manual: Boolean, failure: String?, now: Long): List<HandoffAction> {
        if (pending == Pending.CLAIM) pending = null
        pendingMedia = false
        mediaClaimCancellation = null
        lastHandoff = now
        if (ok) {
            failures = 0
            mediaAttempted = false
            claimBlocked = false
            if (manual && safeMode) { safeMode = false; return listOf(HandoffAction.SafeMode(false)) }
            return emptyList()
        }
        failures++
        val out = mutableListOf<HandoffAction>(HandoffAction.Info("Claim failed ($failures in a row): ${failure ?: "the earbuds did not connect"}"))
        if (failures >= settings.safeModeAfter && !manual && !safeMode) { safeMode = true; safeSince = now; out += HandoffAction.SafeMode(true) }
        return out
    }

    fun preserveMediaOnDisconnect(now: Long) { preserveOnLossUntil = now + 8_000 }

    fun claimCancelled() {
        if (pending == Pending.CLAIM) pending = null
        pendingMedia = false
        mediaClaimCancellation = null
    }

    fun releaseFinished(now: Long, stillConnected: Boolean = false) {
        if (stillConnected && yieldedForCall != null && callReleaseAttempts < 3) {
            yieldedForCall = null
            callReleaseRetryAt = now + 1000
        }
        if (pending == Pending.RELEASE) pending = null
        lastHandoff = now
        lastReleaseAt = now
    }

    fun cancelWearResume() { ears.clear() }

    fun clearSafeMode() { safeMode = false; failures = 0 }

    /**
     * What this device tells the others. Right after it let go or lost the earbuds its audio is stale, so it does not
     * announce "playing": the others must not take that as a new start.
     */
    fun advertisedPlaying(playing: Boolean, verifiedLocalOutput: Boolean = false) =
        playing && !claimBlocked && (!mediaAttempted || pendingMedia || verifiedLocalOutput)

    // ---- tick ----

    fun tick(i: HandoffInput): List<HandoffAction> {
        val now = i.now
        val earbudOutput = i.earbudOutput ?: i.owner
        if (!i.owner) pinned = false
        val out = mutableListOf<HandoffAction>()
        if (pairChanged) {
            prevOwner = i.owner
            strayOwner = false
            pairChanged = false
        }
        try {
            // Read before this tick updates it: the output can drop out for a moment when the earbuds leave.
            val playedJustNow = i.playing || now - lastLocalPlayingAt < 1500
            // Unblock only after a real stop: quiet for 2 s, counted from at least 4 s after the block.
            if (claimBlocked && !i.playing && now - lastLocalPlayingAt >= 2000 && now - blockedAt >= 4000) claimBlocked = false
            if (!i.playing && pending == null && now - lastLocalPlayingAt >= 2000) mediaAttempted = false
            if (i.ear.trusted && i.ear.ear == "none") { if (earOutSince == 0L) earOutSince = now } else earOutSince = 0L
            if (i.owner) { if (ownerSince == 0L) ownerSince = now } else ownerSince = 0L
            val fresh = i.peers.filter { now - it.seenAt < 5000 }
            fun sameEarbuds(peer: PeerState) = peer.prof.isEmpty() || i.profile.isEmpty() || peer.prof == i.profile
            // Keep the holder's original start through a brief audio gap during an incoming request.
            if (i.playing) {
                if (playingSince == 0L) playingSince = now
                lastLocalPlayingAt = now
            } else if (!i.owner || now - lastLocalPlayingAt >= 2000 ||
                fresh.none { !it.owner && it.playing && sameEarbuds(it) }) playingSince = 0L
            val wearOwners = fresh.filter { it.owner && sameEarbuds(it) }
            val ownerWear = if (i.owner || wearOwners.isEmpty()) null else wearOwners.singleOrNull()?.ear
                ?: if (wearOwners.all { it.ear == "one" || it.ear == "both" }) "one" else "unknown"
            val wear = ownerWear ?: if (i.ear.trusted) i.ear.ear else "unknown"
            val worn = wear == "one" || wear == "both"
            val reportedOut = wearOwners.any { it.ear == "none" } ||
                (wear == "none" && (i.owner || !claimWearFromOwner || pending != Pending.CLAIM))
            // The original report can bridge teardown. A confirmed removal by either holder ends the claim.
            val bridgingRelease = claimHasWearProof && pending == Pending.CLAIM &&
                now - claimStartedAt < 15_000 && !reportedOut
            handoffWearHold = when {
                reportedOut -> "earbuds are out of your ears"
                worn || bridgingRelease -> null
                else -> "waiting for the earbuds to be worn"
            }
            val locallyWorn = i.ear.trusted && (i.ear.ear == "one" || i.ear.ear == "both")
            if (wear == "none") confirmedOut = true
            if (confirmedOut && worn) { mediaAttempted = false; confirmedOut = false }
            val eligibleMedia = handoffWearHold == null && (i.callReturn || i.allowMediaClaim)
            fun peerWantsEarbuds(peer: PeerState) = locallyWorn && !peer.owner && peer.playing && sameEarbuds(peer)
            fun newMediaTaker(peer: PeerState) = peerWantsEarbuds(peer) && peer.playingSince > ownerSince
            // A fresh device that had the earbuds a tick ago and has them no more let go of them just now.
            val ownersNow = wearOwners.map { it.name }.toSet()
            val peerJustLetGo = (peerOwners - ownersNow).any { name ->
                fresh.any { it.name == name && !it.owner && sameEarbuds(it) }
            }
            if (peerJustLetGo) peerLetGoAt = now
            peerOwners = ownersNow
            val asked = pending == Pending.CLAIM ||
                (claimStartedAt > lastReleaseAt && now - claimStartedAt < 30_000)
            if (!i.owner) strayOwner = false
            else if (!prevOwner) {
                val handoffJustNow = now - peerLetGoAt < 15_000 || now - lastReleaseAt < 15_000
                strayOwner = !asked && handoffJustNow
            } else if (peerJustLetGo && !asked && !i.playing && now - ownerSince < 5000 &&
                fresh.any { !it.owner && it.playing && sameEarbuds(it) && it.playingSince in 1L..ownerSince }) {
                // The old owner's BLE release can arrive after our unsolicited reconnect.
                strayOwner = true
            }
            // Safe mode is a pause, not a stop: it ends after safeModeMs, or as soon as some device has the earbuds,
            // which shows they work again (they were often just in the case while a call tried to take them).
            if (safeMode && (now - safeSince >= settings.safeModeMs || i.owner || fresh.any { it.owner })) {
                safeMode = false; failures = 0
                out += HandoffAction.SafeMode(false)
            }
            val cooled = now - lastHandoff >= cooldownNow
            inCallPhase = false

            val cp = fresh.firstOrNull { it.call }
            val canRequestMedia = i.gate == null && !safeMode && !claimBlocked && !i.inCall && cp == null
            mediaReady = canRequestMedia && eligibleMedia && (!mediaAttempted || pendingMedia || i.callReturn)
            if (pendingMedia && !cancelMediaClaim) {
                // Bluetooth output can briefly go quiet while the player recreates its stream.
                val quietFor = now - lastLocalPlayingAt
                mediaClaimCancellation = when {
                    i.inCall || cp != null -> "call priority"
                    !canRequestMedia -> "automatic switching is held"
                    handoffWearHold != null -> handoffWearHold
                    !i.allowMediaClaim && !i.callReturn -> "selected output changed"
                    !i.playing && quietFor >= (if (i.settlingMediaRoute) 4000L else 1000L) -> "playback stopped"
                    else -> null
                }
            }
            if (cancelMediaClaim) mediaReady = false

            val pinnedPeer = i.peers.firstOrNull { it.owner && sameEarbuds(it) && it.pinned }
            // A call can interrupt playback, but a pinned owner keeps the link.
            if (cp != null && !i.inCall && !(i.owner && pinned)) {
                inCallPhase = true
                ears.clear()
                holdReason = "call on ${cp.name}"
                if (lastCallReleasePeer?.first != cp.name) {
                    yieldedForCall = null
                    callReleaseAttempts = 0
                    callReleaseRetryAt = 0L
                }
                lastCallReleasePeer = cp.name to now
                if (i.owner && locallyWorn && sameEarbuds(cp) && (!cp.owner || (i.playing && earbudOutput)) && callReleaseAttempts < 3 && yieldedForCall != cp.name && pending == null && now >= callReleaseRetryAt) {
                    callReleaseAttempts++
                    yieldedForCall = cp.name
                    if (i.playing && earbudOutput) out += pauseBeforeRelease("call on ${cp.name}", now)
                    out += startRelease("call on ${cp.name}", now)
                }
                return out
            }
            lastCallReleasePeer?.let { (name, seen) ->
                if (fresh.any { it.name == name && !it.call } || now - seen >= 15_000) {
                    lastCallReleasePeer = null
                    yieldedForCall = null
                    callReleaseAttempts = 0
                    callReleaseRetryAt = 0L
                }
            }
            if (i.inCall) {
                inCallPhase = true
                ears.clear()
                holdReason = pinnedPeer?.let { "earbuds pinned on ${it.name}" } ?: if (i.owner) null else handoffWearHold
                if (!i.owner && pinnedPeer == null && (i.playing || !settings.callNeedsPlaying) &&
                    cooled && pending == null && !safeMode && handoffWearHold == null) {
                    out += startClaim("call here", false, now, wearFromOwner = ownerWear != null)
                }
                return out
            }

            // Ear removal pause and resume. Low confidence readings never act.
            if (i.owner && i.onSpeaker && !earbudOutput && i.playing && !i.callReturn) ears.clear()
            val waitingForRoute = ears.waitingToResume && !earbudOutput && i.ear.ear != "none"
            // The next device can announce playback only after receiving this owner's in-ear report.
            if (!i.owner || !ears.waitingToResume || !locallyWorn) wearResumeReadyAt = 0L
            else if (wearResumeReadyAt == 0L) wearResumeReadyAt = now
            // With one bud still worn, peers could already request playback before reinsertion.
            val skipIdleWait = ears.oneStayedIn &&
                i.ear.confidence == "high" && i.ear.ear == "both"
            val waitingForPeer = wearResumeReadyAt != 0L && settings.live && !pinned &&
                (pending == Pending.RELEASE || (!i.playing && fresh.any {
                    newMediaTaker(it) || (!skipIdleWait && !it.owner && sameEarbuds(it) && now - wearResumeReadyAt < 2500)
                }))
            when (ears.update(now, if (i.ear.trusted && !waitingForRoute && !waitingForPeer) i.ear.ear else "unknown",
                i.playing && !i.callReturn && earbudOutput, i.owner && (earbudOutput || ears.waitingToResume))) {
                EarPolicy.Action.PAUSE -> out += pause("earbud removed (${i.ear.summary})", now)
                EarPolicy.Action.RESUME -> out += HandoffAction.Resume("earbuds back in (${i.ear.summary})")
                EarPolicy.Action.ALREADY_PLAYING -> out += HandoffAction.Info("earbuds back in, audio is already playing")
                EarPolicy.Action.EXPIRED -> out += HandoffAction.Info("resume window expired")
                else -> {}
            }

            // Lost the earbuds without asking for it (another device took them, Quick Connect, out of range).
            if (prevOwner && !i.owner) {
                lostAt = now
                val preserveMedia = now < preserveOnLossUntil
                preserveOnLossUntil = 0
                val ours = preserveMedia || pending == Pending.RELEASE || now - lastReleaseAt < 15000
                val pausedRecently = now - lastPauseAt < 6000
                // The output often drops out for a moment as the sound moves to the speakers, so "playing a moment ago" counts.
                if (playedOnEarbuds && playedJustNow && !ours && !pausedRecently) out += pause("lost the earbuds", now)
                else if (playedOnEarbuds && playedJustNow && !preserveMedia) out += HandoffAction.Info("earbuds left, audio was already paused by EarHop")
                if (playedOnEarbuds && !preserveMedia) block(now)
            }

            if (i.owner && pinned) { holdReason = null; return out }

            // The owner blocks a claim only while it still plays and started after us, or played a moment ago.
            val ownerBusy = pinnedPeer ?: fresh.firstOrNull {
                // Follow my attention: the user is here and not on the owner, so the owner's audio does not hold the earbuds.
                if (!sameEarbuds(it)) return@firstOrNull false
                if (it.owner && it.pinned && it.prof == i.profile) return@firstOrNull true
                it.owner && !(settings.followAttention && i.attention && !it.att) && if (it.playing) !(it.playingSince != 0L && playingSince != 0L && playingSince > it.playingSince + 1000)
                else now - it.lastPlayingAt < settings.quietMs
            }
            // Priority only breaks a near tie (both started within 2.5 s). Otherwise the newest playback wins.
            val outranker = fresh.firstOrNull {
                !it.owner && it.playing && sameEarbuds(it) &&
                    prio(it.name) < prio(settings.deviceName) &&
                    it.playingSince != 0L && playingSince != 0L && Math.abs(it.playingSince - playingSince) <= 2500
            }
            // Reliability over speed: the newcomer must have played steadily for the full minimum before the owner yields.
            val relNeed = settings.minPlayMs
            val playedLongEnough = playingSince != 0L && now - playingSince >= settings.minPlayMs

            holdReason = null
            if (!i.owner && i.playing && pending == null) holdReason = when {
                safeMode -> "safe mode after repeated failures"
                claimBlocked -> "just let go, waiting for this device's audio to stop"
                ownerBusy != null -> "${ownerBusy.name} is still playing"
                outranker != null -> "${outranker.name} has priority"
                mediaAttempted && !i.callReturn -> "waiting for new playback or earbud insertion"
                !i.allowMediaClaim -> "keeping the selected audio output"
                handoffWearHold != null -> handoffWearHold
                i.gate != null -> "held: ${i.gate}"
                !cooled -> "cooling down after the last switch"
                !playedLongEnough -> "waiting for playback to settle"
                else -> null
            }

            if (!i.owner && i.playing && cooled && pending == null && !safeMode && !claimBlocked && ownerBusy == null &&
                outranker == null && eligibleMedia && (!mediaAttempted || i.callReturn) && playedLongEnough) {
                if (i.gate != null) {
                    if (now - gateLoggedAt > 60000) { gateLoggedAt = now; out += HandoffAction.Info("auto claim held: ${i.gate}") }
                } else {
                    out += startClaim("playing here", false, now, wearFromOwner = ownerWear != null)
                }
            } else if (i.owner && cooled && pending == null && earOutSince != 0L && now - maxOf(earOutSince, ownerSince) >= settings.releaseAfterOutMs &&
                // While the sound plays on the speaker (speaker fallback) the earbuds stay, so it can move back to them;
                // once that has been quiet as long, they are let go as usual.
                (!i.onSpeaker || now - lastLocalPlayingAt >= settings.releaseAfterOutMs)) {
                out += startRelease("out of ears", now)
            } else if (i.owner && cooled && pending == null && i.playing && playingSince != 0L) {
                // Another device started after this one: pause first, then let go, so the two never stream together.
                val taker = fresh.firstOrNull {
                    peerWantsEarbuds(it) && it.playingSince != 0L && now - it.playingSince >= relNeed &&
                        ((it.playingSince > playingSince + 1000 && it.playingSince > ownerSince) ||
                            // Follow my attention: the user moved to that device and is not on this one.
                            (settings.followAttention && it.att && !i.attention))
                }
                if (taker != null) {
                    if (earbudOutput) out += pauseBeforeRelease("${taker.name} started playing", now)
                    out += startRelease("${taker.name} started playing", now)
                }
            } else if (i.owner && strayOwner && pending == null && !i.playing && ownerSince != 0L && now - ownerSince < 20_000 &&
                fresh.any { peerWantsEarbuds(it) && it.playingSince != 0L && now - it.playingSince >= relNeed }) {
                // The earbuds came here by themselves in the middle of a handoff (seen with Galaxy Buds on 2026-11-08: the
                // Mac let go for the phone and the Buds reconnected to the idle tablet first). Hand them on at once.
                val taker = fresh.first { peerWantsEarbuds(it) && it.playingSince != 0L && now - it.playingSince >= relNeed }
                strayOwner = false
                out += startRelease("the earbuds came here by themselves while ${taker.name} was taking them", now)
            } else if (i.owner && cooled && pending == null && !i.playing && now - lastLocalPlayingAt >= settings.quietMs) {
                // Audio that was already playing when this device got the earbuds is not a new start.
                val taker = fresh.firstOrNull {
                    newMediaTaker(it) && now - it.playingSince >= relNeed
                }
                if (taker != null) out += startRelease("${taker.name} is playing", now)
            }
            return out
        } finally {
            prevOwner = i.owner
            playedOnEarbuds = i.owner && earbudOutput
            phase = computePhase(i)
        }
    }

    private fun computePhase(i: HandoffInput): HandoffPhase = when {
        pending == Pending.CLAIM -> HandoffPhase.CLAIM_PENDING
        pending == Pending.RELEASE -> HandoffPhase.RELEASE_PENDING
        inCallPhase -> HandoffPhase.CALL_PRIORITY
        i.owner -> if (ears.waitingToResume) HandoffPhase.OWNER_PAUSED_BY_EAR_REMOVAL else if (i.playing) HandoffPhase.OWNER_PLAYING else HandoffPhase.OWNER_IDLE
        safeMode -> HandoffPhase.SAFE_MODE
        i.now - lostAt < 10000 -> HandoffPhase.LOST_OWNERSHIP
        i.playing -> HandoffPhase.PLAYING_WITHOUT_EARBUDS
        else -> HandoffPhase.IDLE
    }

    /** One line describing the inputs, for the transition log. */
    fun describe(i: HandoffInput, profile: String): String {
        val peers = i.peers.filter { i.now - it.seenAt < 5000 }.joinToString(",") {
            val since = if (it.playingSince != 0L) "%.1fs".format((i.now - it.playingSince) / 1000.0) else "-"
            "${it.name}(owner=${if (it.owner) 1 else 0} playing=${if (it.playing) 1 else 0} since=$since)"
        }
        return "dev=${settings.deviceName} profile=$profile playing=${if (i.playing) 1 else 0} owner=${if (i.owner) 1 else 0} " +
            "ear=${i.ear.summary} call=${if (i.inCall) 1 else 0} peers=[$peers]"
    }
}
