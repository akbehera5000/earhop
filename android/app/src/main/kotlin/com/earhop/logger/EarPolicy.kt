package com.earhop.logger

/**
 * Pause and resume rules for earbud removal, free of Android classes so they can be unit tested.
 * Pause when the buds go from "in" to "out" while playing, resume once they are back in, within a window.
 * "Out" is none, or one bud too when pauseOnOne is on.
 */
class EarPolicy(
    private val pauseOnOne: () -> Boolean,
    private val resumeWindowMs: Long = 120_000,
) {
    enum class Action { NONE, PAUSE, REMOVED_NOT_PLAYING, RESUME, ALREADY_PLAYING, EXPIRED }

    private var lastKnownEar = "unknown"
    private var lastKnownAt = 0L
    private var pausedAt = 0L
    private var pausedFrom = "none" // worst state seen since the pause: "none" or "one"

    val oneStayedIn get() = pausedAt != 0L && pausedFrom == "one"
    val waitingToResume get() = pausedAt != 0L

    fun isOut(ear: String) = ear == "none" || (pauseOnOne() && ear == "one")

    fun clear() { pausedAt = 0L }

    /** Another pair became active: its first reading is a baseline, not a removal or a return of the old pair. */
    fun newPair() { pausedAt = 0L; lastKnownEar = "unknown"; lastKnownAt = 0L }

    fun update(now: Long, ear: String, playing: Boolean, owner: Boolean): Action {
        val wasEar = lastKnownEar
        val wasAt = lastKnownAt
        if (ear != "unknown") { lastKnownEar = ear; lastKnownAt = now }
        if (!owner) return Action.NONE

        // Both buds out always counts as a removal, even if the beacon was still showing "one" because
        // it reports the second bud late.
        val becameNone = ear == "none" && wasEar != "none" && wasEar != "unknown"
        if (wasEar != "unknown" && now - wasAt < 30_000 && ((!isOut(wasEar) && isOut(ear)) || (becameNone && pausedAt == 0L))) {
            if (!playing) return Action.REMOVED_NOT_PLAYING
            pausedAt = now
            pausedFrom = if (ear == "none") "none" else "one"
            return Action.PAUSE
        }
        if (pausedAt != 0L) {
            if (now - pausedAt > resumeWindowMs) { pausedAt = 0L; return Action.EXPIRED }
            if (ear == "none") pausedFrom = "none"
            // Paused with both buds out: resume as soon as a bud is back. Paused with one bud out: wait for both.
            val back = if (pausedFrom == "none") (ear == "one" || ear == "both") else ear == "both"
            if (back) {
                // Android can keep reporting audio active briefly after our Pause.
                val mayBeStale = now - pausedAt < 3000
                pausedAt = 0L
                return if (!playing || mayBeStale) Action.RESUME else Action.ALREADY_PLAYING
            }
        }
        return Action.NONE
    }
}

/** Chooses which AirPods beacons count. Pure, so it can be unit tested. */
object BeaconPick {
    enum class Side {
        LEFT, RIGHT;
        fun opposite() = if (this == LEFT) RIGHT else LEFT
    }

    fun broadcastingSide(status: Int) = if (status and 0x20 != 0) Side.LEFT else Side.RIGHT

    fun sideAtRemoval(broadcasting: Side, first: AacpProtocol.Msg.Ear): Side? = when {
        first.primary == 0 && first.secondary == 1 -> broadcasting
        first.primary == 1 && first.secondary == 0 -> broadcasting.opposite()
        else -> null
    }

    fun batteryLevels(status: Int, pods: Int): Pair<Int, Int> {
        fun level(value: Int) = if (value <= 10) value * 10 else -1
        val primary = level(pods and 0x0F)
        val other = level(pods shr 4)
        return if (broadcastingSide(status) == Side.LEFT) primary to other else other to primary
    }

    fun inCase(status: Int): Set<Side> {
        val primary = broadcastingSide(status)
        val placed = when {
            status and 0x04 != 0 -> setOf(Side.LEFT, Side.RIGHT)
            status and 0x40 != 0 -> return setOf(primary)
            status and 0x10 != 0 -> setOf(primary.opposite())
            else -> return emptySet()
        }
        return placed.filterTo(mutableSetOf()) {
            status and (if (it == primary) 0x02 else 0x08) == 0
        }
    }

    fun wornSide(status: Int, count: Int?): Side? {
        if (count != 1) return null
        if (status and 0x50 != 0) inCase(status).singleOrNull()?.let { return it.opposite() }
        val leftIn = if (status and 0x20 != 0) status and 0x02 != 0 else status and 0x08 != 0
        return if (leftIn) Side.LEFT else Side.RIGHT
    }

    fun pickWornSide(sources: List<Pair<Side?, Double>>): Side? {
        val top = sources.maxOfOrNull { it.second } ?: return null
        return sources.filter { it.second >= top - 8 }.mapNotNull { it.first }.distinct().singleOrNull()
    }

    /**
     * In-ear count from the beacon's status and battery bytes, or null when unknown: a bud whose battery reads 0xF is
     * not reporting, so its in-ear flag says nothing (a false "one" paused and resumed with both in, 2026-12-01).
     */
    fun inEar(status: Int, pods: Int): Int? {
        var n = 0
        if (status and 0x02 != 0) n++
        if (status and 0x08 != 0) n++
        val silentBud = (pods shr 4) > 10 || (pods and 0x0F) > 10
        return if (n == 2 || !silentBud) n else null
    }

    /**
     * Your own AirPods are the strongest signal nearby. Only sources within 8 dB of the strongest (smoothed) signal
     * count, so a weaker pair (someone else's) cannot change the reading. Among those the lowest in-ear count wins,
     * because your earbuds can broadcast from more than one address and a removal shows on one first.
     */
    fun pick(sources: List<Pair<Int, Double>>): Int? {
        val top = sources.maxOfOrNull { it.second } ?: return null
        return sources.filter { it.second >= top - 8 }.minOfOrNull { it.first }
    }
}

/**
 * Speaker fallback, free of Android classes so it can be unit tested. With the earbuds connected but out of your ears,
 * audio that you start sends the sound to this device's own speaker; putting a bud back in sends it to the earbuds
 * again, without stopping playback. Only a start while the buds are out counts: audio that was already playing when
 * they came out is paused by EarPolicy, not moved.
 */
enum class MediaOutput { SPEAKER, EARBUDS, OTHER, UNKNOWN }

class SpeakerPolicy {
    enum class Action { TO_SPEAKER, TO_EARBUDS }

    @Volatile var onSpeaker = false; private set
    private var wear = "unknown"
    private var lastKnownWear = "unknown"
    private var wearSince = 0L
    private var attempted: Action? = null
    private var attempts = 0
    private var retryAt = 0L
    private var pending: Action? = null
    private var sawSelectedOutput = false

    /** Returns true when the two verified routing attempts were spent. */
    @Synchronized fun routed(action: Action, ok: Boolean): Boolean {
        if (pending != action) return false
        pending = null
        if (ok) {
            onSpeaker = action == Action.TO_SPEAKER
            attempts = 2
        }
        return !ok && attempts == 2
    }

    @Synchronized fun cancelled(action: Action) {
        if (pending != action) return
        pending = null
        attempts--
    }

    @Synchronized fun update(now: Long, enabled: Boolean, owner: Boolean, ear: EarReading, output: MediaOutput, call: Boolean,
                             recoverPlayback: Boolean = false): Action? {
        if (!owner) {
            onSpeaker = false
            sawSelectedOutput = false
            wear = "unknown"
            lastKnownWear = "unknown"
            attempted = null
            attempts = 0
            pending = null
            return null
        }
        val verifiedWear = if (!ear.trusted) "unknown" else if (ear.ear == "none") "none" else "both"
        if (verifiedWear != wear) {
            if (verifiedWear != "unknown" && verifiedWear != lastKnownWear) {
                lastKnownWear = verifiedWear
                attempted = null
                attempts = 0
                pending = null
            }
            wear = verifiedWear
            wearSince = now
        }
        if (output == MediaOutput.EARBUDS || output == MediaOutput.OTHER) sawSelectedOutput = true
        if (output == MediaOutput.OTHER || output == MediaOutput.EARBUDS && onSpeaker) {
            onSpeaker = false
            if (wear == "none") {
                attempted = Action.TO_SPEAKER
                attempts = 2
            }
        }
        if (call || output == MediaOutput.UNKNOWN || now - wearSince < 1000) return null
        val action = when {
            enabled && wear == "none" && output == MediaOutput.EARBUDS -> Action.TO_SPEAKER
            output == MediaOutput.SPEAKER && ((onSpeaker && (!enabled || wear == "both")) ||
                (recoverPlayback && !sawSelectedOutput && wear == "both")) -> Action.TO_EARBUDS
            else -> return null
        }
        if (pending != null || action == attempted && (attempts >= 2 || now < retryAt)) return null
        if (action != attempted) attempts = 0
        attempted = action
        attempts++
        retryAt = now + 2000
        pending = action
        return action
    }
}

/**
 * Low battery alerts: at 20 % and again at 10 % for each part (left, right, case), once each until it charges or rises
 * above 25 %. Same rule as BatteryAlerts in SpeakerFallback.swift. Pure, unit tested.
 */
class BatteryAlerts {
    private val fired = HashMap<String, Int>()

    /** The threshold just crossed (20 or 10) for this part, or null. */
    fun update(part: String, level: Int, charging: Boolean): Int? {
        if (level < 0) return null
        if (charging || level > 25) { fired.remove(part); return null }
        val f = fired[part] ?: 101
        if (level <= 10 && f > 10) { fired[part] = 10; return 10 }
        if (level <= 20 && f > 20) { fired[part] = 20; return 20 }
        return null
    }
}
