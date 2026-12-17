package com.earhop.logger

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Stage 3 features: file streams, battery alerts, shared settings. */
class FeaturesTest {
    @Test fun homeArtworkFollowsWearAndPlaybackForBothPairs() {
        for (stem in listOf(false, true)) {
            val worn = BudsView.Bud(86, "wearing")
            val charging = BudsView.Bud(72, "case", true)
            val pair = BudsView.Model(worn, worn, stem = stem, playing = true)
            assertTrue(pair.showWaveMotion)
            assertFalse(pair.copy(playing = false).showWaveMotion)
            assertFalse(pair.copy(left = charging).caseOpen)
            assertTrue(pair.copy(left = charging, lidOpen = true).caseOpen)
            assertFalse(pair.copy(lidOpen = true).caseOpen)
            assertTrue(pair.showsSound(worn))
            assertFalse(pair.showsSound(charging))
            assertFalse(pair.copy(stowed = true).showsSound(worn))
            assertTrue(pair.copy(right = charging, lidOpen = true).caseOpen)
            assertFalse(pair.copy(left = charging, right = charging).showWaveMotion)
            assertFalse(pair.copy(stowed = true).caseOpen)
            assertEquals("case", pair.copy(stowed = true).place(worn))
        }
    }

    @Test fun phoneLidReportsAreIndependentOfWear() {
        val report = hex("071901242073aa9a33")
        assertTrue(BudsPresentation.openLid(0x2024, report))
        assertFalse(BudsPresentation.openLid(0x2024, report.copyOf(8)))
        assertFalse(BudsPresentation.openLid(0x2014, report))
        report[8] = 0x3b
        assertFalse(BudsPresentation.openLid(0x2024, report))
        val state = BudsProtocol.State()
        for (code in listOf(0x13,0x14,0x31,0x41)) {
            BudsProtocol.apply(BudsProtocol.Msg(BudsProtocol.ID_STATUS, byteArrayOf(0,80,81,0,0,code.toByte(),72)), state)
            assertEquals(1, state.wearing)
            assertEquals(code == 0x13 || code == 0x31, state.copy().lidOpen)
        }
    }

    private fun hex(s: String) = ByteArray(s.length / 2) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

    @Test fun remoteIllustrationFollowsTheOwnersPlacementAndPlayback() {
        val shared = BudsPresentation("wearing", "case", true)
        assertFalse(shared.copy(playing = false).forPeer("one", true).playing)
        assertFalse(shared.forPeer("one", false).playing)
        assertEquals("airpods" to shared, BudsPresentation.decode(shared.encode("airpods")))
        assertEquals(shared, shared.forPeer("one", true))
        assertFalse(shared.forPeer("one", false).playing)
        assertEquals(BudsPresentation.fallback("none", false), shared.forPeer("none", false))
        assertNull(BudsPresentation.decode("airpods,wearing,case,2"))
        assertEquals(setOf("tab") to setOf("phone"), ClipRoute.plan(BudsPresentation.KIND, 180, "both",
            setOf("phone", "tab"), setOf("phone", "tab"), setOf("phone"), 65_536))
    }

    @Test fun disconnectedIllustrationStowsBudsWithoutChangingConnectedPlacement() {
        val bud = BudsView.Bud(battery = 80, place = "wearing")
        assertEquals("case", BudsView.Model(stowed = true).place(bud))
        assertEquals("wearing", BudsView.Model(here = true).place(bud))
        assertEquals("wearing", BudsView.Model().place(bud))
    }

    @Test fun tabS7PlusManualAirPodsRetryCanFinishAfterTheNormalTimeout() {
        val usualPolls = 40
        val observedConnectionOnRetry = 64
        assertTrue(airPodsTakePolls("SM-T970", true, true, true, usualPolls) >= observedConnectionOnRetry)
        assertEquals(usualPolls, airPodsTakePolls("SM-T970", true, true, false, usualPolls))
        assertEquals(usualPolls, airPodsTakePolls("SM-T970", false, true, true, usualPolls))
        assertEquals(usualPolls, airPodsTakePolls("SM-T970", true, false, true, usualPolls))
        assertEquals(usualPolls, airPodsTakePolls("V2413", true, true, true, usualPolls))
    }

    @Test fun airPodsReleaseSettlesSoonerWhenThePeerConfirms() {
        val now = 20_000L
        val peer = PeerState("mac", false, "both", false, false, "ble", now - 100, prof = "airpods")
        val confirmed = peer.copy(verifiedReleaseAt = now - 250)
        assertEquals(750L, airPodsReleaseDelay(confirmed, now))
        assertEquals(1000L, airPodsReleaseDelay(confirmed.copy(verifiedReleaseAt = now - 5000), now))
        assertEquals(2250L, airPodsReleaseDelay(confirmed.copy(owner = true), now))
        assertEquals(1000L, airPodsReleaseDelay(peer, now))
        assertEquals(2250L, airPodsReleaseDelay(peer.copy(owner = true), now))
        assertEquals(2250L, airPodsReleaseDelay(peer.copy(prof = "buds"), now))
        assertEquals(2250L, airPodsReleaseDelay(peer.copy(seenAt = now - 5000), now))
        assertEquals(2250L, airPodsReleaseDelay(null, now))
    }

    @Test fun stalledAirPodsConnectionRetriesBeforeTheFullFirstAttempt() {
        val connecting = android.bluetooth.BluetoothProfile.STATE_CONNECTING
        val connected = android.bluetooth.BluetoothProfile.STATE_CONNECTED
        assertFalse(retryStalledAirPodsLink(connecting, 3_599))
        assertTrue(retryStalledAirPodsLink(connecting, 3_600))
        assertFalse(retryStalledAirPodsLink(connected, 6_000))
        assertFalse(retryStalledAirPodsLink(null, 6_000))
    }

    @Test fun connectedAirPodsGetTimeForLateCallAudioAndCanClearItsFailure() {
        assertFalse(waitingForCallRoute(3250, false))
        assertTrue(waitingForCallRoute(3250, true))
        assertTrue(waitingForCallRoute(10_600, true))
        assertFalse(waitingForCallRoute(12_000, true))
        val previous = EhState.lastFailure
        try {
            EhState.lastFailure = HandoffFailure("buds", "Buds call", callRoute = true)
            assertFalse(EhState.confirmAirPodsCallRoute())
            EhState.lastFailure = HandoffFailure("airpods", "Release failed")
            assertFalse(EhState.confirmAirPodsCallRoute())
            EhState.lastFailure = HandoffFailure("airpods", "Call route pending", callRoute = true)
            assertTrue(EhState.confirmAirPodsCallRoute())
            assertNull(EhState.lastFailure)
        } finally {
            EhState.lastFailure = previous
        }
    }

    @Test fun newerBeaconDoesNotReplaceExactAirPodBatteryOrExplicitDisconnect() {
        val beacon = AirPodBatteryReading(70, 90_000L, estimated = true)
        val shared = AirPodBatteryReading(76, 2000L, peer = "mac")
        assertEquals(AirPodBatteryReading(74, 1000L), airPodBatteryReading(74, 1000, false, shared, beacon))
        assertEquals(shared, airPodBatteryReading(-1, 0, false, shared, beacon))
        assertEquals(beacon, airPodBatteryReading(-1, 0, false, null, beacon))
        assertEquals(-1, airPodBatteryReading(-1, 1000, false, shared, beacon)?.level)
    }

    @Test fun handoffFailureBelongsToItsEarbudPair() {
        assertNull(HandoffFailure("airpods", "AirPods error").forProfile(buds = true))
        assertEquals("Buds error", HandoffFailure("buds", "Buds error").forProfile(buds = true))
        assertNull(HandoffFailure("buds", "Buds error").forProfile(buds = false))
    }

    @Test fun sharedBudsBatterySurvivesMissedHeartbeatButClearsOnRelease() {
        val now = 100_000L
        val mac = PeerState("mac", false, "both", true, false, "ble", now - 11_000L, prof = "buds")
        assertEquals(11_000L, budsBatteryPeerAge("mac", mapOf("mac" to mac), now))
        assertNull(budsBatteryPeerAge("mac", mapOf("mac" to mac.copy(owner = false)), now))
        assertNull(budsBatteryPeerAge("mac", mapOf("mac" to mac.copy(seenAt = now - 40_000)), now))
        assertNull(budsBatteryPeerAge("mac", mapOf("mac" to mac.copy(prof = "airpods")), now))
        val laptop = mac.copy(name = "laptop", seenAt = now)
        assertNull(budsBatteryPeerAge("mac", mapOf("mac" to mac, "laptop" to laptop), now))
    }

    @Test fun fileRecordFromTheMacOpens() {
        // Sealed by CryptoKit on the Mac: "hello file", file id "f1", record 0, nonce 00..0b.
        val rec = hex("000102030405060708090a0b1e589965a78e7f55c48da2ac5359585d3fe780ec850d3fcbd019")
        assertEquals("hello file", String(FileStream.open(rec, "test-secret", "f1", 0)!!))
        assertNull(FileStream.open(rec, "test-secret", "f1", 1))   // another position
        assertNull(FileStream.open(rec, "test-secret", "f2", 0))   // another file
        assertNull(FileStream.open(rec, "other", "f1", 0))
    }

    @Test fun fileStreamRoundTrip() {
        val data = ByteArray(FileStream.CHUNK * 2 + 123) { (it % 251).toByte() }
        val out = java.io.ByteArrayOutputStream()
        FileStream.write(out, byteArrayOf(1, 2, 3), data.inputStream(), "k", "id1")
        val inp = java.io.DataInputStream(out.toByteArray().inputStream())
        assertEquals(FileStream.MAGIC_INT, inp.readInt())
        val hl = inp.readInt(); inp.readFully(ByteArray(hl))
        val got = java.io.ByteArrayOutputStream()
        assertTrue(FileStream.read(inp, got, "k", "id1"))
        assertArrayEquals(data, got.toByteArray())
    }

    @Test fun safeFileNames() {
        assertEquals("passwd", FileStream.safeName("../../etc/passwd"))
        assertEquals("file", FileStream.safeName("..."))
        assertEquals("a-b.txt", FileStream.safeName("a:b.txt"))
    }

    @Test fun batteryAlertsAt20Then10() {
        val a = BatteryAlerts()
        assertNull(a.update("left", 30, false)); assertEquals(20, a.update("left", 20, false))
        assertNull(a.update("left", 19, false)); assertEquals(10, a.update("left", 10, false)); assertNull(a.update("left", 5, false))
        assertNull(a.update("left", 12, true)); assertEquals(20, a.update("left", 18, false))
        val b = BatteryAlerts()
        assertEquals(10, b.update("case", 8, false)); assertNull(b.update("case", -1, false))
    }

    @Test fun sharedEarbudChoiceConverges() {
        val buds = EarbudSelection("buds", 1000)
        val auto = EarbudSelection("auto", 2000)
        assertEquals(buds, EarbudSelection.decode(buds.encode(), 2000))
        assertNull(EarbudSelection.decode("other,2000", 2000))
        assertNull(EarbudSelection.decode("buds,90000", 2000))
        assertTrue(auto.newerThan(buds))
        assertFalse(buds.newerThan(auto))
        assertFalse(auto.newerThan(auto))
        assertTrue(buds.newerThan(EarbudSelection("airpods", 1000)))
        val peers = setOf("mac")
        assertEquals(emptySet<String>() to peers, ClipRoute.plan(EarbudSelection.KIND, 180, "both", peers, peers, peers, 65536))
    }

    @Test fun supersededClaimCanStartAgainWithoutAFailure() {
        val core = HandoffCore(HandoffSettings(deviceName = "phone"))
        assertTrue(core.manualClaim(1000).isNotEmpty())
        core.claimCancelled()
        assertNull(core.pending)
        assertEquals(0, core.failures)
        assertTrue(core.manualClaim(1100).isNotEmpty())
    }

    @Test fun releaseStatusUsesBothLinksAndOldOwnerCannotOverwriteIt() {
        val peers = setOf("mac")
        assertEquals(peers to peers, ClipRoute.plan("airpods-release", 320, "both", peers, peers, peers, 65536))
        val reachable = peers + "tab"
        assertEquals(peers to peers, ClipRoute.plan("buds-release", 320, "both", peers, reachable, reachable, 65536))
        assertFalse(PeerOrder.accept(41, 40, true, 2000, 2400).first)
        assertTrue(PeerOrder.accept(41, 42, true, 2000, 2400).first)
    }

    @Test fun portalChoiceRejectsOldAndInvalidUpdates() {
        fun merge(style: String, stamp: Long) = SettingsSync.merge(mapOf("portalAnimation" to 3L),
            mapOf("portalAnimation" to Pair(style, stamp)), 0L)
        assertTrue(merge("invalid", 7).isEmpty())
        assertTrue(merge("orbit", 2).isEmpty())
        assertEquals("aurora", merge("aurora", 7)["portalAnimation"]?.first)
        assertEquals("ripple", merge("ripple", 7)["portalAnimation"]?.first)
    }

    @Test fun sharedSettingsNewestWins() {
        val m = SettingsSync.merge(mapOf("clipSync" to 2000L, "autoSwitch" to 3000L),
            mapOf("clipSync" to Pair(false as Any, 5000L), "autoSwitch" to Pair(true as Any, 1000L), "secret" to Pair("x" as Any, 9000L)), 1000L)
        assertEquals(setOf("clipSync"), m.keys)          // older changes and local-only settings are ignored
        assertEquals(4000L, m["clipSync"]!!.second)     // stamp moved to this device's clock
    }

    @Test fun sharedSettingsEqualValueIsNotTakenAgain() {
        val m = SettingsSync.merge(mapOf("clipSync" to 2000L, "sleepMinutes" to 2000L),
            mapOf("clipSync" to Pair(true as Any, 9000L), "sleepMinutes" to Pair(45 as Any, 9000L)), 0L,
            mapOf("clipSync" to true, "sleepMinutes" to 30))
        assertEquals(setOf("sleepMinutes"), m.keys)     // the echo of an equal value is ignored, so it cannot bounce
    }

    @Test fun sharedSettingsFutureStampIsRefused() {
        val m = SettingsSync.merge(mapOf("clipSync" to 2000L), mapOf("clipSync" to Pair(false as Any, 500_000L)), 0L,
            mapOf("clipSync" to true), 100_000L)
        assertTrue(m.isEmpty())
    }
}
