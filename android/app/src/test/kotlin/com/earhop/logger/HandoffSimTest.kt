package com.earhop.logger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Deterministic simulator for HandoffCore, the same timelines as SimTests.swift on the Mac. It models a toggle
 * Play/Pause key, audio output that looks busy for a moment after a pause, slow disconnects, and connects that fail
 * while another device still holds the earbuds.
 */
/** Connect and disconnect times for the simulator; [HandoffSimRealTimingTest] runs every timeline with the real ones. */
object SimTiming { var connectMs = 1500L; var disconnectMs = 500L }

open class HandoffSimTest {
    @Test fun delayedTabletOutputReportsPlaybackWithoutRestartingTheClaim() {
        val now = 1_700_000_000_000L
        val core = HandoffCore(HandoffSettings())
        fun tick(at: Long) = core.tick(HandoffInput(now + at, true, EarReading("both", "sim", "high"),
            false, false, emptyList(), null, profile = "airpods"))
        tick(0)
        assertTrue(tick(1200).any { it is HandoffAction.Claim })
        core.claimCancelled()
        assertFalse(core.advertisedPlaying(true))
        assertTrue(core.advertisedPlaying(true, verifiedLocalOutput = true))
        assertFalse(core.advertisedPlaying(false, verifiedLocalOutput = true))
        assertTrue(tick(22000).none { it is HandoffAction.Claim })
        core.manualRelease(now + 23000)
        assertFalse(core.advertisedPlaying(true, verifiedLocalOutput = true))
        try {
            EhState.lastFailure = HandoffFailure("airpods", "call", callRoute = true)
            assertFalse(EhState.confirmTabletMediaRoute())
            EhState.lastFailure = HandoffFailure("airpods", "waiting", tabletMedia = true)
            assertTrue(EhState.confirmTabletMediaRoute())
            assertNull(EhState.lastFailure)
        } finally { EhState.lastFailure = null }
    }

    @Test fun releasedClaimDoesNotProtectAnIdleReconnectDuringAnotherHandoff() {
        val now = 1_700_000_000_000L
        val core = HandoffCore(HandoffSettings())
        core.manualClaim(now - 25_000)
        core.claimFinished(true, true, null, now - 22_000)
        core.manualRelease(now - 17_000)
        core.releaseFinished(now - 16_000)
        fun tick(ms: Long, owns: Boolean, tabOwns: Boolean, wear: String = "both") =
            core.tick(HandoffInput(now + ms, false, EarReading(wear, "sim", "high"), owns, false, listOf(
                PeerState("tab", false, "both", tabOwns, false, "ble", now + ms),
                PeerState("phone", true, "unknown", false, false, "ble", now + ms, now)
            ), null))
        tick(500, false, true)
        assertTrue(tick(1800, true, false, "none").none { it is HandoffAction.Release })
        assertTrue(tick(2300, true, false).any { it is HandoffAction.Release })
    }

    @Test fun briefOwnerStreamGapDoesNotDefeatIncomingRequest() {
        val now = 1_700_000_000_000L
        val core = HandoffCore(HandoffSettings())
        val peer = PeerState("tab", true, "unknown", false, false, "ble", now + 3000, now + 3000)
        fun stream(ms: Long, playing: Boolean) = core.tick(HandoffInput(now + ms, playing,
            EarReading("both", "sim", "high"), true, false, if (ms < 3000) emptyList() else listOf(peer), null))
        stream(0, true)
        stream(1500, true)
        stream(3000, true)
        stream(3500, false)
        assertTrue(stream(4750, true).any { it is HandoffAction.Release })
    }

    @Test fun activeHolderWinsOverNewerIdlePeerUntilItExpires() {
        val now = 10000L
        val phone = PeerState("phone", true, "both", true, false, "ble", now - 1000, prof = "airpods")
        val tab = phone.copy(name = "tab", playing = false, seenAt = now)
        try {
            EhState.peers[phone.name] = phone
            EhState.peers[tab.name] = tab
            assertEquals(phone, EhState.holder("airpods", now))
            assertNull(EhState.holder("buds", now))
            assertEquals(tab, EhState.holder("airpods", now + 4000))
        } finally {
            EhState.peers.remove(phone.name)
            EhState.peers.remove(tab.name)
        }
    }

    @Test fun onlyMatchingHoldersContributeToWearAndPlayback() {
        val now = 1_700_000_000_000L
        val phone = PeerState("phone", false, "both", true, false, "ble", now, prof = "airpods")
        val mac = phone.copy(name = "mac", ear = "one")
        fun requests(other: PeerState): Boolean {
            val core = HandoffCore(HandoffSettings())
            fun input(at: Long) = HandoffInput(at, true, EarReading.UNKNOWN, false, false, listOf(phone, other), null, profile = "airpods")
            core.tick(input(now))
            return core.tick(input(now + 1500)).any { it is HandoffAction.Claim }
        }
        assertTrue(requests(mac))
        assertFalse(requests(mac.copy(ear = "none")))
        assertFalse(requests(mac.copy(ear = "unknown")))
        assertTrue(requests(mac.copy(prof = "buds", playing = true, ear = "none")))
    }

    @Test fun unwornReconnectWaitsBeforeReleasingAgain() {
        val start = 1_700_000_000_000L
        val core = HandoffCore(HandoffSettings())
        val out = EarReading("none", "sim", "high")
        fun tick(offset: Long, owner: Boolean) =
            core.tick(HandoffInput(start + offset, false, out, owner, false, emptyList(), null))
        tick(0, true)
        assertTrue(tick(121_000, true).any { it is HandoffAction.Release })
        core.releaseFinished(start + 122_000)
        tick(122_000, false)
        tick(123_000, true)
        assertTrue(tick(128_000, true).isEmpty())
        assertTrue(tick(244_000, true).any { it is HandoffAction.Release })
    }

    @Test fun handoffRequiresWearAndSurvivesShortPlaybackGap() {
        val start = 1_700_000_000_000L
        val out = EarReading("none", "beacon", "high")
        for (profile in listOf("airpods", "buds")) {
            var taking = HandoffCore(HandoffSettings())
            fun tick(offset: Long, playing: Boolean = true, call: Boolean = false, allowMedia: Boolean = true, ownerWear: String = "unknown") =
                taking.tick(HandoffInput(start + offset, playing, out, false, call,
                    listOf(PeerState("tab", false, ownerWear, true, false, "test", start + offset, prof = profile)),
                    null, profile = profile, allowMediaClaim = allowMedia, settlingMediaRoute = true))
            tick(0)
            assertTrue(tick(1000, allowMedia = false).isEmpty())
            assertTrue(tick(1100, ownerWear = "none").isEmpty())
            assertFalse(taking.mediaReady)
            assertTrue(tick(1200).isEmpty())
            assertTrue(tick(1250, ownerWear = "one").any { it is HandoffAction.Claim })
            tick(3500, playing = false)
            assertTrue(taking.holdingMediaIntent)
            tick(4000, playing = false, call = true)
            assertEquals("call priority", taking.mediaClaimCancellation)
            assertFalse(taking.holdingMediaIntent)
            taking = HandoffCore(HandoffSettings())
            tick(0, ownerWear = "both")
            tick(2000, ownerWear = "both")
            tick(3000, ownerWear = "none")
            assertEquals("earbuds are out of your ears", taking.mediaClaimCancellation)
            assertFalse(taking.holdingMediaIntent)

            val returning = HandoffCore(HandoffSettings())
            fun callReturn(at: Long) = HandoffInput(at, true, out, false, false, emptyList(), null,
                profile = profile, callReturn = true)
            returning.tick(callReturn(start))
            assertFalse(returning.mediaReady)
            assertTrue(returning.tick(callReturn(start + 2000)).none { it is HandoffAction.Claim })
        }
    }

    @Test fun idleStrayOwnerYieldsWhenOriginalReleaseArrivesLate() {
        val start = 1_000_000L
        val core = HandoffCore(HandoffSettings(deviceName = "mac"))
        fun tick(offset: Long, owner: Boolean, tabOwns: Boolean, wear: String = "both"): List<HandoffAction> {
            val now = start + offset
            val peers = listOf(
                PeerState("tab", false, "both", tabOwns, false, "ble", now, prof = "airpods"),
                PeerState("phone", true, "unknown", false, false, "ble", now, start, prof = "airpods")
            )
            return core.tick(HandoffInput(now, false, EarReading(wear, "sim", "high"), owner, false, peers, null,
                profile = "airpods"))
        }
        tick(500, false, true)
        assertTrue(tick(1800, true, true).isEmpty())
        assertTrue(tick(2050, true, false, wear = "none").isEmpty())
        assertTrue(tick(2300, true, false).single() is HandoffAction.Release)
    }

    @Test fun reinsertionDoesNotResumeTheOldDeviceDuringHandoff() {
        val start = 1_000_000L
        for ((owner, receiver) in listOf("phone" to "tab", "tab" to "phone", "mac" to "phone")) {
            for (profile in listOf("airpods", "buds")) {
                for (request in listOf(false, true)) {
                    val core = HandoffCore(HandoffSettings(deviceName = owner, live = true))
                    fun tick(offset: Long, wear: String, playing: Boolean, requestedAt: Long = 0L) = core.tick(
                        HandoffInput(start + offset, playing, EarReading(wear, "sim", "high"), true, false,
                            listOf(PeerState(receiver, requestedAt != 0L, "unknown", false, false, "ble",
                                start + offset, requestedAt, prof = profile)), null, profile = profile, earbudOutput = true)
                    )
                    tick(0, "both", true)
                    assertTrue(tick(1000, "none", true).any { it is HandoffAction.Pause })
                    assertTrue(tick(6000, "none", false).isEmpty())
                    assertTrue(tick(8000, "both", false).isEmpty())
                    val requestedAt = if (request) start + 9200 else 0L
                    assertTrue(tick(9200, "both", false, requestedAt).isEmpty())
                    if (request) {
                        assertTrue(tick(10_250, "both", false, requestedAt).single() is HandoffAction.Release)
                        assertTrue(tick(10_750, "both", false, requestedAt).isEmpty())
                    } else {
                        assertTrue(tick(10_500, "both", false).single() is HandoffAction.Resume)
                    }
                }
            }
        }
    }

    @Test fun androidResumesOnDirectReturnUnlessPeerNeedsThePair() {
        for (profile in listOf("airpods", "buds")) {
            fun returns(peerPlaying: Boolean = false, bothOut: Boolean = false, output: Boolean = true,
                        active: Boolean = true, device: String = "phone"): Boolean {
                val core = HandoffCore(HandoffSettings(deviceName = device))
                fun tick(at: Long, wear: String, playing: Boolean, routed: Boolean = true) = core.tick(
                    HandoffInput(at, playing, EarReading(wear, profile, "high"), true, false,
                        listOf(PeerState("mac", peerPlaying && at >= 10300, "unknown", false, false, "ble",
                            at, if (peerPlaying) 10290L else 0L, prof = profile)), null,
                        profile = profile, earbudOutput = routed))
                tick(10000, "both", active)
                assertEquals(active, tick(10100, "one", active).any { it is HandoffAction.Pause })
                if (bothOut) tick(10200, "none", false)
                return tick(10300, "both", false, output).any { it is HandoffAction.Resume }
            }
            assertTrue(returns())
            assertFalse(returns(peerPlaying = true))
            assertFalse(returns(bothOut = true))
            assertFalse(returns(output = false))
            assertFalse(returns(active = false))
            assertTrue(returns(device = "tab"))
            assertFalse(returns(device = "tab", peerPlaying = true))
        }
    }

    @Test fun airPodsResumeOnlyAfterWearPausedPlayback() {
        for (removal in listOf("one", "none")) {
            val core = HandoffCore(HandoffSettings())
            val start = 1_000_000L
            fun tick(offset: Long, wearing: String, playing: Boolean) = core.tick(
                HandoffInput(start + offset, playing, EarReading(wearing, "airpods-direct", "high"),
                    true, false, emptyList(), null, profile = "airpods", earbudOutput = true)
            )
            tick(0, "both", true)
            tick(250, "both", false)
            assertFalse(tick(500, removal, false).any { it is HandoffAction.Pause })
            assertFalse(tick(8_000, "both", false).any { it is HandoffAction.Resume })
            tick(10_000, "both", true)
            assertTrue(tick(11_000, removal, true).any { it is HandoffAction.Pause })
            assertTrue(tick(15_000, "both", false).any { it is HandoffAction.Resume })
            assertFalse(tick(16_000, "both", false).any { it is HandoffAction.Resume })
        }
    }

    @org.junit.Before open fun timing() { SimTiming.connectMs = 1500L; SimTiming.disconnectMs = 500L }

    @Test fun moveNoticeCannotInitiateReverseHandoff() {
        val token = java.util.UUID.randomUUID().toString()
        assertEquals(listOf("offer", "buds", token), AudioMove.parse("offer|buds|$token"))
        assertNull(AudioMove.parse("offer|unknown|$token"))
        assertNull(AudioMove.parse("back|buds|$token"))
        assertNull(AudioMove.parse("ready|buds|$token"))
    }

    @Test fun changingActivePairDoesNotPauseForLostOwnership() {
        val core = HandoffCore(HandoffSettings(deviceName = "phone"))
        val now = 1_700_000_000_000L
        val ear = EarReading("both", "sim", "high")
        core.tick(HandoffInput(now, true, ear, true, false, emptyList(), null))
        core.earbudsChanged()
        val actions = core.tick(HandoffInput(now + 250, true, ear, false, false, emptyList(), null))
        assertFalse(actions.any { it is HandoffAction.Pause })
        assertFalse(core.claimBlocked)
    }

    class Dev(val name: String, val toggle: Boolean, settings: HandoffSettings) {
        val core = HandoffCore(settings)
        var playerOn = false
        var staleUntil = 0L
        var stuck = false
        var ignoresPause = false
        /** While audio moves from the earbuds to the speakers the output drops for a moment, then starts again. */
        var dropUntil = 0L
        var ear = EarReading("both", "sim", "high")
        var inCall = false
        var gate: String? = null
        var online = true
        var pauses = 0; var resumes = 0; var claims = 0; var releases = 0
        var speakerMs = 0L
        val seen = HashMap<String, Pair<Long, Long>>() // since, last
    }

    class World {
        var now = 1_700_000_000_000L
        var holder: String? = null
        val devs = mutableListOf<Dev>()
        var connectMs = SimTiming.connectMs
        var disconnectMs = SimTiming.disconnectMs
        /** The earbuds reconnect by themselves to this device 0.5 s after the next release (once), as Galaxy Buds do. */
        var strayTo: String? = null
        private val timers = mutableListOf<Pair<Long, () -> Unit>>()

        fun add(name: String, toggle: Boolean = false, tweak: (HandoffSettings) -> Unit = {}): Dev {
            val s = HandoffSettings(deviceName = name, requireEar = true)
            tweak(s)
            return Dev(name, toggle, s).also { devs += it }
        }

        private var lastHolder: String? = null

        fun playing(d: Dev) = now >= d.dropUntil && (d.stuck || d.playerOn || now < d.staleUntil)
        private fun stop(d: Dev) { if (d.playerOn) { d.playerOn = false; d.staleUntil = now + 2000 } }
        fun play(d: Dev) { d.playerOn = true }
        fun pause(d: Dev) = stop(d)
        private fun after(ms: Long, f: () -> Unit) { timers += Pair(now + ms, f) }

        private fun apply(d: Dev, acts: List<HandoffAction>) {
            for (a in acts) when (a) {
                is HandoffAction.Pause -> { d.pauses++; if (!d.ignoresPause) { if (d.toggle && !d.playerOn) d.playerOn = true else stop(d) } }
                is HandoffAction.Resume -> { d.resumes++; if (d.toggle && d.playerOn) stop(d) else d.playerOn = true }
                is HandoffAction.Claim -> {
                    d.claims++
                    val start = now
                    fun attempt() {
                        val holderOnline = devs.firstOrNull { it.name == holder }?.online ?: false
                        if (holder == null || holder == d.name || !holderOnline || now - start >= 8000 || a.manual) {
                            after(connectMs) {
                                val ok = holder == null || holder == d.name
                                if (ok) holder = d.name
                                apply(d, d.core.claimFinished(ok, a.manual, if (ok) null else "held", now))
                            }
                        } else after(250) { attempt() }
                    }
                    attempt()
                }
                is HandoffAction.Release -> {
                    d.releases++
                    after(disconnectMs) {
                        if (holder == d.name) {
                            holder = null
                            strayTo?.let { s -> strayTo = null; after(500) { if (holder == null) holder = s } }
                        }
                        d.core.releaseFinished(now)
                    }
                }
                else -> {}
            }
        }

        fun step() {
            val due = timers.filter { it.first <= now }
            timers.removeAll { it.first <= now }
            due.forEach { it.second() }
            if (holder != lastHolder) devs.firstOrNull { it.name == lastHolder && it.playerOn }?.dropUntil = now + 750
            lastHolder = holder
            val snap = devs.map { Triple(it, it.core.advertisedPlaying(playing(it)), holder == it.name) }
            for (d in devs) {
                if (!d.online) continue
                val peers = snap.filter { it.first !== d && it.first.online }.map { (o, pl, own) ->
                    val prev = d.seen[o.name] ?: Pair(0L, 0L)
                    val rec = if (pl) Pair(if (prev.first == 0L) now else prev.first, now) else Pair(0L, prev.second)
                    d.seen[o.name] = rec
                    PeerState(o.name, pl, o.ear.ear, own, o.inCall, "sim", now, rec.first, rec.second)
                }
                apply(d, d.core.tick(HandoffInput(now, playing(d), d.ear, holder == d.name, d.inCall, peers, d.gate)))
                if (d.playerOn && holder != d.name) d.speakerMs += 250
            }
            now += 250
        }

        fun run(seconds: Double) = repeat((seconds * 4).toInt()) { step() }
    }

    /** The 2026-11-08 hop: the Mac lets go for the phone and the Buds reconnect by themselves to the idle tablet. */
    @Test fun strayReconnectIsHandedOn() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone"); val tab = w.add("tab")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        w.strayTo = "tab"
        w.play(phone); w.run(25.0)
        assertEquals(1, tab.releases); assertEquals(0, tab.claims)
        assertEquals("phone", w.holder)
        assertEquals(1, mac.pauses); assertEquals(0, tab.pauses)
    }

    /** Connecting the earbuds by hand to an idle device is kept, also while another device plays without them. */
    @Test fun manualConnectWhileAnotherPlaysIsKept() {
        val w = World(); val phone = w.add("phone"); val tab = w.add("tab")
        phone.gate = "quiet hours"
        w.play(phone); w.run(10.0)
        w.holder = "tab"; w.run(20.0)
        assertEquals("tab", w.holder); assertEquals(0, tab.releases)
    }

    @Test fun macOwnsPhoneStartsPlaying() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        w.play(phone); w.run(15.0)
        assertEquals("phone", w.holder)
        assertEquals(1, mac.pauses); assertFalse(mac.playerOn)
        assertTrue(mac.speakerMs < 1000)
        w.pause(phone); w.run(30.0)
        assertEquals("phone", w.holder); assertEquals(0, mac.claims)
    }

    @Test fun phoneOwnsMacStartsPlaying() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone")
        w.holder = "phone"; w.play(phone); w.run(5.0)
        w.play(mac); w.run(15.0)
        assertEquals("mac", w.holder)
        assertEquals(1, phone.pauses); assertFalse(phone.playerOn); assertTrue(mac.playerOn)
    }

    @Test fun ownerPausesAndAnotherStartsWithinTwoSeconds() {
        val w = World(); val mac = w.add("mac", false); val phone = w.add("phone")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        w.pause(mac); w.run(1.0); w.play(phone); w.run(15.0)
        assertEquals("phone", w.holder); assertFalse(mac.playerOn)
    }

    @Test fun stuckPlayingOwnerDoesNotBlockOrReclaim() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone")
        w.holder = "phone"; w.play(phone); w.run(5.0)
        phone.stuck = true
        w.play(mac); w.run(15.0)
        assertEquals("mac", w.holder)
        w.run(60.0)
        assertEquals("mac", w.holder); assertEquals(0, phone.claims)
    }

    @Test fun slowDisconnectStillHandsOver() {
        val w = World(); w.disconnectMs = 7000
        val mac = w.add("mac", true); val phone = w.add("phone")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        w.play(phone); w.run(25.0)
        assertEquals("phone", w.holder)
        assertEquals(0, phone.core.failures); assertFalse(phone.core.safeMode)
        assertEquals(1, mac.pauses); assertFalse(mac.playerOn)
    }

    @Test fun silentHolderDoesNotLoopDuringSpeakerPlayback() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone")
        w.holder = "mac"; mac.online = false
        w.play(phone); w.run(90.0)
        assertEquals(1, phone.claims)
        phone.core.manualClaim(w.now)
        assertEquals(HandoffCore.Pending.CLAIM, phone.core.pending)
    }

    @Test fun speakerPlaybackRespectsSelectedOutputAndAnUnusedBluetoothDisconnect() {
        val core = HandoffCore(HandoffSettings(deviceName = "phone"))
        val low = EarReading("both", "assumed", "low")
        val high = EarReading("both", "test", "high")
        val base = 1_700_000_000_000L
        fun tick(ms: Long, ear: EarReading, owner: Boolean = false, allowMediaClaim: Boolean = true) =
            core.tick(HandoffInput(base + ms, true, ear, owner, false, emptyList(), null,
                earbudOutput = false, allowMediaClaim = allowMediaClaim))

        tick(0, low, allowMediaClaim = false)
        assertTrue(tick(5000, low, allowMediaClaim = false).isEmpty())
        tick(6000, high, allowMediaClaim = false)
        assertTrue(tick(7000, high, allowMediaClaim = false).isEmpty())
        assertTrue(tick(8000, high).any { it is HandoffAction.Claim })
        core.claimFinished(false, false, null, base + 9000)
        assertTrue(tick(30_000, high).isEmpty())
        tick(31_000, low, owner = true)
        assertTrue(tick(32_000, low).none { it is HandoffAction.Pause })
    }

    @Test fun gateSuppressesIntentAndActiveClaimsCancelWhenPlaybackStopsOrPeerCalls() {
        val now = 1_700_000_000_000L
        val core = HandoffCore(HandoffSettings(deviceName = "phone"))
        val worn = EarReading("both", "test", "high")
        fun tick(ms: Long, playing: Boolean = true, gate: String? = null, peers: List<PeerState> = emptyList(),
                 settlingRoute: Boolean = false) =
            core.tick(HandoffInput(now + ms, playing, worn, false, false, peers, gate, settlingMediaRoute = settlingRoute))

        tick(0, gate = "quiet hours")
        tick(2000, gate = "quiet hours")
        assertFalse(core.mediaReady)
        assertTrue(tick(3000).any { it is HandoffAction.Claim })
        tick(4500, playing = false)
        assertTrue(core.cancelMediaClaim)
        assertFalse(core.mediaReady)
        core.claimCancelled()
        tick(7000, playing = false)
        tick(8000)
        assertTrue(tick(10000).any { it is HandoffAction.Claim })
        val peerCall = PeerState("mac", false, "unknown", false, true, "wifi", now + 10250)
        tick(11500, playing = false, settlingRoute = true)
        assertFalse(core.cancelMediaClaim)
        tick(12000, playing = false, peers = listOf(peerCall), settlingRoute = true)
        assertEquals("call priority", core.mediaClaimCancellation)
        assertFalse(core.mediaReady)
    }

    @Test fun intentionalSpeakerFallbackDisconnectDoesNotPauseThePlayer() {
        val core = HandoffCore(HandoffSettings(deviceName = "phone"))
        val base = 1_700_000_000_000L
        val out = EarReading("none", "test", "high")
        core.tick(HandoffInput(base, true, out, true, false, emptyList(), null, earbudOutput = true))
        core.preserveMediaOnDisconnect(base + 250)
        val actions = core.tick(HandoffInput(base + 500, true, out, false, false, emptyList(), null, earbudOutput = false))
        assertTrue(actions.none { it is HandoffAction.Pause })
        assertFalse(core.claimBlocked)
    }

    @Test fun safeModeEndsByItself() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone") { it.safeModeAfter = 1 }
        w.holder = "mac"; mac.online = false
        w.play(phone); w.run(90.0)
        assertTrue(phone.core.safeMode)
        w.run(120.0)
        assertFalse(phone.core.safeMode)
        assertEquals(1, phone.claims)
    }

    @Test fun safeModeEndsWhenEarbudsAreSeenAgain() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone") { it.safeModeAfter = 1 }
        w.holder = "mac"; mac.online = false
        w.play(phone); w.run(90.0)
        assertTrue(phone.core.safeMode)
        mac.online = true
        w.run(3.0)
        assertFalse(phone.core.safeMode)
    }

    @Test fun pinKeepsWearBehaviorAndBlocksCalls() {
        val w = World()
        val owner = w.add("mac")
        val phone = w.add("phone")
        w.holder = "mac"; w.play(owner); w.run(5.0)
        owner.core.setPinned(true, true)
        owner.ear = EarReading("one", "sim", "high")
        w.run(1.0)
        assertEquals(1, owner.pauses)
        owner.ear = EarReading("both", "sim", "high")
        w.run(1.0)
        assertEquals(1, owner.resumes)
        w.play(phone); w.run(3.0)
        assertEquals("mac", w.holder)
        assertEquals(0, owner.releases)
        phone.inCall = true; w.run(15.0)
        assertEquals("mac", w.holder)
        assertTrue(owner.core.pinned)
        assertEquals(0, owner.releases)
        owner.core.setPinned(false, true)
        w.run(15.0)
        assertEquals("phone", w.holder)
    }

    @Test fun pinClearsOnManualReleaseOwnershipLossOrPairChange() {
        val core = HandoffCore(HandoffSettings(deviceName = "phone"))
        val now = 1_700_000_000_000L
        val input = HandoffInput(now, true, EarReading("both", "sim", "high"), true, false, emptyList(), null)
        core.tick(input)
        core.setPinned(true, true)
        assertTrue(core.manualRelease(now).any { it is HandoffAction.Release })
        assertFalse(core.pinned)
        core.releaseFinished(now + 250)
        assertFalse(core.pinned)
        core.setPinned(true, true)
        core.tick(HandoffInput(now + 500, false, input.ear, false, false, emptyList(), null))
        assertFalse(core.pinned)
        core.setPinned(true, true)
        core.earbudsChanged()
        assertFalse(core.pinned)
    }

    @Test fun failedPriorityReleaseRetriesTwiceAndResetsForNextCall() {
        val core = HandoffCore(HandoffSettings())
        val start = 1_700_000_000_000L
        fun releases(offset: Long, call: Boolean = true, heard: Boolean = true): Boolean {
            val now = start + offset
            val peer = PeerState("mac", false, "both", false, call, "sim", now)
            return core.tick(HandoffInput(now, true, EarReading("both", "sim", "high"), true, false, if (heard) listOf(peer) else emptyList(), null))
                .any { it is HandoffAction.Release }
        }
        assertTrue(releases(0))
        core.releaseFinished(start + 500, stillConnected = true)
        assertFalse(releases(1000))
        assertTrue(releases(1500))
        core.releaseFinished(start + 2000, stillConnected = true)
        assertTrue(releases(3000))
        core.releaseFinished(start + 3500, stillConnected = true)
        assertFalse(releases(5000))
        releases(11_000, heard = false)
        assertFalse(releases(12_000))
        releases(13_000, call = false)
        assertTrue(releases(14_000))
    }

    @Test fun latePrimaryConnectionTakesPrecedenceOverFallback() {
        val connected = mutableSetOf<String>()
        fun target() = connectedClaimTarget("airpods", "buds") { it in connected }
        assertEquals(null, target())
        connected += "buds"
        assertEquals("buds", target())
        connected += "airpods"
        assertEquals("airpods", target())
    }

    @Test fun remotePinBlocksMediaAndCallClaims() {
        val core = HandoffCore(HandoffSettings())
        val start = 1_700_000_000_000L
        fun actions(offset: Long, call: Boolean): List<HandoffAction> {
            val now = start + offset
            val peer = PeerState("mac", false, "both", true, false, "sim", now, prof = "airpods", pinned = true)
            return core.tick(HandoffInput(now, true, EarReading("both", "sim", "high"), false, call, listOf(peer), null, profile = "airpods"))
        }
        actions(0, false)
        assertFalse(actions(3000, false).any { it is HandoffAction.Claim })
        assertFalse(actions(4000, true).any { it is HandoffAction.Claim })
        assertTrue(isTabS7Plus("SM-T970"))
        assertFalse(isTabS7Plus("V2413"))
        assertTrue(pinLeaseValid(start, start))
        assertFalse(pinLeaseValid(start - 12_000, start))
        assertFalse(pinLeaseValid(start + 2001, start))
        assertEquals(emptySet<String>() to setOf("mac"),
            ClipRoute.plan("settings", 256, "both", setOf("mac"), setOf("mac"), setOf("mac"), 1024))
    }

    @Test fun callOnPhoneTakesEarbuds() {
        val w = World(); val mac = w.add("mac", true) { it.callNeedsPlaying = true }; val phone = w.add("phone")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        phone.inCall = true; w.run(15.0)
        assertEquals("phone", w.holder)
        assertEquals(1, mac.pauses); assertFalse(mac.playerOn)
    }

    @Test fun manualTakeWorksWhileGated() {
        val w = World(); val phone = w.add("phone")
        phone.gate = "quiet hours"; w.play(phone); w.run(5.0)
        assertEquals(0, phone.claims)
        phone.core.manualClaim(w.now)
        assertEquals(HandoffCore.Pending.CLAIM, phone.core.pending)
    }

    @Test fun earRemovalDuringHandoffPausesOnce() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        w.play(phone); w.run(0.25)
        mac.ear = mac.ear.copy(ear = "none"); w.run(15.0)
        assertEquals(1, mac.pauses); assertFalse(mac.playerOn)
        assertEquals("mac", w.holder); assertEquals(0, phone.claims)
        assertTrue(phone.playerOn)
    }

    @Test fun quickConnectMoveIsNotUndone() {
        val w = World(); val mac = w.add("mac", true); w.add("phone")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        w.holder = "phone"; w.run(20.0)
        assertEquals(1, mac.pauses); assertFalse(mac.playerOn)
        assertEquals("phone", w.holder); assertEquals(0, mac.claims)
    }

    @Test fun earPauseResumeAndLowConfidenceNeverActs() {
        val w = World(); val phone = w.add("phone")
        w.holder = "phone"; w.play(phone); w.run(3.0)
        phone.ear = phone.ear.copy(ear = "one"); w.run(2.0)
        assertEquals(1, phone.pauses); assertFalse(phone.playerOn)
        phone.ear = phone.ear.copy(ear = "both"); w.run(2.0)
        assertEquals(1, phone.resumes); assertTrue(phone.playerOn)
        phone.ear = EarReading("none", "last-known", "low"); w.run(3.0)
        assertEquals(1, phone.pauses); assertTrue(phone.playerOn)
    }

    @Test fun noSecondPauseAfterLosingEarbuds() {
        val w = World(); val mac = w.add("mac", true)
        w.holder = "mac"; w.play(mac); w.run(3.0)
        mac.ear = mac.ear.copy(ear = "none"); w.run(0.5)
        w.holder = null; w.run(5.0)
        assertEquals(1, mac.pauses); assertFalse(mac.playerOn)
    }

    @Test fun oldOwnerAudioThatIgnoresPauseDoesNotPingPong() {
        val w = World(); val mac = w.add("mac", false); val phone = w.add("phone")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        mac.ignoresPause = true
        w.play(phone); w.run(30.0)
        assertEquals("phone", w.holder); assertEquals(0, phone.releases); assertEquals(0, mac.claims)
    }

    @Test fun flickeringPeerIsNotASteadyStart() {
        val w = World(); val mac = w.add("mac", false); val phone = w.add("phone")
        w.holder = "mac"; w.play(mac); w.run(5.0)
        repeat(20) { w.play(phone); w.run(0.5); phone.playerOn = false; phone.staleUntil = 0L; w.run(0.5) }
        assertEquals("mac", w.holder); assertEquals(0, mac.releases)
    }

    /** Own reading unknown, the owner reports the same earbuds in both ears: that counts (same as SimTests.swift). */
    @Test fun handoffWorksOnlyWhenOwnerWearIsKnown() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone")
        mac.ear = EarReading("unknown", "none", "low")
        w.holder = "phone"; w.play(phone); w.run(5.0)
        w.play(mac); w.run(15.0)
        assertEquals("mac", w.holder); assertEquals(1, phone.pauses)
        val w2 = World(); val mac2 = w2.add("mac", true); val phone2 = w2.add("phone")
        mac2.ear = EarReading("unknown", "none", "low"); phone2.ear = EarReading("unknown", "none", "low")
        w2.holder = "phone"; w2.play(phone2); w2.run(5.0)
        w2.play(mac2); w2.run(10.0)
        assertEquals(0, mac2.claims); assertEquals("phone", w2.holder)
    }

    @Test fun priorityBreaksNearTie() {
        val w = World(); val mac = w.add("mac", true); val phone = w.add("phone")
        w.play(mac); w.play(phone); w.run(10.0)
        assertEquals("mac", w.holder)
    }
}

/** Fix 6: every timeline again with the real connect and disconnect times seen on the Buds (7 s and 1.5 s). */
class HandoffSimRealTimingTest : HandoffSimTest() {
    @org.junit.Before override fun timing() { SimTiming.connectMs = 7000L; SimTiming.disconnectMs = 1500L }
}
