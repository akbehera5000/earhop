package com.earhop.logger

import com.earhop.logger.EarPolicy.Action
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class EarPolicyTest {
    private var t = 1_000_000L
    private fun step(p: EarPolicy, ear: String, playing: Boolean, owner: Boolean = true, advance: Long = 250): Action {
        t += advance
        return p.update(t, ear, playing, owner)
    }
    private fun settle(p: EarPolicy, ear: String, playing: Boolean) { repeat(4) { step(p, ear, playing) } }

    @Test fun oneBudOutPausesAndBothBackResumes() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.PAUSE, step(p, "one", true))
        assertEquals(Action.NONE, step(p, "one", false))
        assertEquals(Action.RESUME, step(p, "both", false, advance = 20_000))
    }

    @Test fun bothOutThenOneThenOtherLaterStillResumes() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.PAUSE, step(p, "none", true))
        assertEquals(Action.NONE, step(p, "none", false, advance = 5_000))
        assertEquals(Action.RESUME, step(p, "one", false, advance = 10_000))  // one bud back after both were out: resume
        assertEquals(Action.NONE, step(p, "both", false, advance = 40_000))  // second bud later: nothing more to do
    }

    @Test fun bothOutQuickBothBackResumes() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.PAUSE, step(p, "none", true))
        assertEquals(Action.RESUME, step(p, "both", false, advance = 2_000))
    }

    @Test fun oneThenNoneOnlyPausesOnce() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.PAUSE, step(p, "one", true))
        assertEquals(Action.NONE, step(p, "none", false))
        assertEquals(Action.RESUME, step(p, "one", false, advance = 8_000)) // both were out meanwhile, one back is enough
    }

    @Test fun pausedByOneBudWaitsForBoth() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.PAUSE, step(p, "one", true))
        assertEquals(Action.NONE, step(p, "one", false, advance = 5_000))
        assertEquals(Action.RESUME, step(p, "both", false, advance = 5_000))
    }

    @Test fun oneBudOutIgnoredWhenSettingOff() {
        val p = EarPolicy({ false })
        settle(p, "both", true)
        assertEquals(Action.NONE, step(p, "one", true))
        assertEquals(Action.PAUSE, step(p, "none", true))
    }

    @Test fun beaconGapDoesNotHideRemoval() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.NONE, step(p, "unknown", true, advance = 3_000))
        assertEquals(Action.PAUSE, step(p, "one", true))
    }

    @Test fun manualPauseBeforeRemovalDoesNotArmResume() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.NONE, step(p, "both", false))
        assertEquals(Action.REMOVED_NOT_PLAYING, step(p, "one", false))
        assertEquals(Action.REMOVED_NOT_PLAYING, step(p, "none", false))
        assertFalse(p.waitingToResume)
        assertEquals(Action.NONE, step(p, "both", false, advance = 8000))
    }

    @Test fun nothingPlayingMeansNoResume() {
        val p = EarPolicy({ true })
        settle(p, "both", false)
        step(p, "both", false, advance = 30_000)
        assertEquals(Action.REMOVED_NOT_PLAYING, step(p, "one", false))
        assertEquals(Action.NONE, step(p, "both", false, advance = 5_000))
    }

    @Test fun windowExpires() {
        val p = EarPolicy({ true }, resumeWindowMs = 120_000)
        settle(p, "both", true)
        assertEquals(Action.PAUSE, step(p, "none", true))
        assertEquals(Action.EXPIRED, step(p, "both", false, advance = 130_000))
    }

    @Test fun otherDeviceOwnsTheBuds() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.NONE, step(p, "none", true, owner = false))
    }

    @Test fun userStartedPlayingAgainSoNoResume() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.PAUSE, step(p, "none", true))
        assertEquals(Action.ALREADY_PLAYING, step(p, "both", true, advance = 3_000))
    }

    @Test fun staleOneThenNonePausesWhilePlaying() {
        val p = EarPolicy({ true })
        settle(p, "both", true)
        assertEquals(Action.PAUSE, step(p, "none", true)) // pause on both out
        assertEquals(Action.RESUME, step(p, "one", false, advance = 5_000)) // first bud back: resume
        settle(p, "one", true) // the beacon still says "one" although both buds are in
        assertEquals(Action.PAUSE, step(p, "none", true)) // both removed: must pause
    }

    @Test fun beaconWearTracksPhysicalSideEvenWhenBroadcastingBudChanges() {
        for (status in listOf(0x23, 0x09)) {
            assertEquals(BeaconPick.Side.LEFT, BeaconPick.wornSide(status, BeaconPick.inEar(status, 0x99)))
        }
        for (status in listOf(0x03, 0x29)) {
            assertEquals(BeaconPick.Side.RIGHT, BeaconPick.wornSide(status, BeaconPick.inEar(status, 0x99)))
        }
        assertEquals(null, BeaconPick.wornSide(0x22, BeaconPick.inEar(0x22, 0xF9)))
        val right = BeaconPick.Side.RIGHT to -45.0
        assertEquals(BeaconPick.Side.RIGHT, BeaconPick.pickWornSide(listOf(right, BeaconPick.Side.LEFT to -70.0)))
        assertEquals(null, BeaconPick.pickWornSide(listOf(right, BeaconPick.Side.LEFT to -50.0)))
    }

    @Test fun firstDirectRemovalCanUseThePreviousBroadcastingSide() {
        val right = BeaconPick.broadcastingSide(0x0B)
        assertEquals(BeaconPick.Side.RIGHT, BeaconPick.sideAtRemoval(right, AacpProtocol.Msg.Ear(0, 1)))
        assertEquals(BeaconPick.Side.LEFT, BeaconPick.sideAtRemoval(right, AacpProtocol.Msg.Ear(1, 0)))
        assertEquals(null, BeaconPick.sideAtRemoval(right, AacpProtocol.Msg.Ear(0, 2)))
    }

    @Test fun beaconBatteryAndCasePlacementUsePhysicalSides() {
        assertEquals(90 to 100, BeaconPick.batteryLevels(0x0B, 0x9A))
        assertEquals(100 to 90, BeaconPick.batteryLevels(0x2B, 0x9A))
        assertEquals(-1 to 90, BeaconPick.batteryLevels(0x03, 0xF9))
        assertEquals(setOf(BeaconPick.Side.RIGHT), BeaconPick.inCase(0x33))
        assertEquals(setOf(BeaconPick.Side.LEFT), BeaconPick.inCase(0x73))
        assertEquals(BeaconPick.Side.RIGHT, BeaconPick.wornSide(0x73, 1))
        assertEquals(setOf(BeaconPick.Side.LEFT, BeaconPick.Side.RIGHT), BeaconPick.inCase(0x35))
        assertEquals(emptySet<BeaconPick.Side>(), BeaconPick.inCase(0x0B))
    }

    @Test fun stereoMustStayReadyThroughoutTheConfirmationWindow() {
        val hold = MediaRouteHold()
        assertFalse(hold.update(true, 0, 600))
        assertFalse(hold.update(false, 500, 600))
        assertFalse(hold.update(true, 600, 600))
        assertFalse(hold.update(true, 1199, 600))
        assertTrue(hold.update(true, 1200, 600))
    }

    @Test fun handoffPlaybackWaitsFiftyMillisecondsPastStereoConfirmation() {
        assertEquals(50L, HANDOFF_PLAYBACK_DELAY_MS)
        val hold = MediaRouteHold()
        val confirmAndDelay = 600 + HANDOFF_PLAYBACK_DELAY_MS
        assertFalse(hold.update(true, 0, confirmAndDelay))
        assertFalse(hold.update(true, 649, confirmAndDelay))
        assertFalse(hold.update(false, 650, confirmAndDelay))
        assertFalse(hold.update(true, 700, confirmAndDelay))
        assertTrue(hold.update(true, 1350, confirmAndDelay))
    }

    @Test fun weakerPairNearbyIsIgnored() {
        assertEquals(2, BeaconPick.pick(listOf(Pair(2, -45.0), Pair(0, -70.0))))
        assertEquals(1, BeaconPick.pick(listOf(Pair(2, -45.0), Pair(1, -50.0))))
        assertEquals(null, BeaconPick.pick(emptyList()))
    }

    @Test fun newPairIsNotARemoval() {
        // A change of pair: the new pair's first reading ("none", in its case) must not pause (2026-12-01).
        val p = EarPolicy({ false })
        p.update(1_000, "both", playing = true, owner = true)
        p.newPair()
        org.junit.Assert.assertNotEquals(EarPolicy.Action.PAUSE, p.update(2_000, "none", playing = true, owner = true))
        // Without newPair the same readings pause.
        val q = EarPolicy({ false })
        q.update(1_000, "both", playing = true, owner = true)
        org.junit.Assert.assertEquals(EarPolicy.Action.PAUSE, q.update(2_000, "none", playing = true, owner = true))
    }

    @Test fun beaconSilentBudIsUnknown() {
        // Seen 2026-12-01 with both AirPods in: status 0x22 with one bud's battery 0xF.
        org.junit.Assert.assertNull(BeaconPick.inEar(0x22, 0xF9))
        org.junit.Assert.assertEquals(2, BeaconPick.inEar(0x2B, 0xF9))
        org.junit.Assert.assertEquals(1, BeaconPick.inEar(0x22, 0x99))
        org.junit.Assert.assertEquals(0, BeaconPick.inEar(0x20, 0x99))
    }

    @Test fun ownerFilter() {
        val f = OwnerFilter()
        f.update(true, 0, 0, false)
        org.junit.Assert.assertTrue("a short drop is not a loss", f.update(false, 100_000, 0, false))
        org.junit.Assert.assertTrue(f.update(true, 101_500, 0, false))
        f.update(false, 102_000, 0, false)
        org.junit.Assert.assertFalse("a loss that lasts 2 s counts", f.update(false, 104_100, 0, false))
        f.update(true, 105_000, 0, false)
        org.junit.Assert.assertFalse("another device has them", f.update(false, 105_200, 0, true))
        f.update(true, 106_000, 0, false)
        org.junit.Assert.assertFalse("EarHop let go", f.update(false, 106_500, 106_200, false))
    }
}
