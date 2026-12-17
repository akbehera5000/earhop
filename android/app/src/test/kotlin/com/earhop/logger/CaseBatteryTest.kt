package com.earhop.logger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CaseBatteryTest {
    @Test fun airPodPercentagesRequireLocalOrRecentRemoteOwnership() {
        val now = 10000L
        val peer = PeerState("battery-test", false, "none", true, false, "ble", now, prof = "airpods")
        val previousRunning = EhState.running
        val previousOwner = EhState.airPodsOwner
        val previousProfile = EhState.batProfile
        val previousSender = EhState.batDev
        val previousTime = EhState.batAt
        try {
            EhState.batProfile = "airpods"
            EhState.batDev = null
            EhState.batAt = now
            EhState.running = true
            EhState.airPodsOwner = true
            assertTrue(EhState.showEarbudBattery(false, now))
            EhState.airPodsOwner = false
            EhState.peers[peer.name] = peer
            EhState.batDev = peer.name
            assertTrue(EhState.showEarbudBattery(false, now))
            assertTrue(EhState.showEarbudBattery(false, now + 6000))
            assertFalse(EhState.showEarbudBattery(false, now + 10_000))
            EhState.peers[peer.name] = peer.copy(owner = false)
            assertFalse(EhState.showEarbudBattery(false, now))
            assertFalse(EhState.showEarbudBattery(true, now))
            EhState.airPodsOwner = true
            assertTrue(EhState.showEarbudBattery(false, now + 119_999))
            assertFalse(EhState.showEarbudBattery(false, now + 120_000))
            assertFalse(EhState.showEarbudBattery(true, now))
            EhState.airPodsOwner = false
            EhState.batProfile = "buds"
            EhState.peers[peer.name] = peer.copy(prof = "buds")
            assertTrue(EhState.showEarbudBattery(true, now))
            assertFalse(EhState.showEarbudBattery(false, now))
            EhState.peers[peer.name] = peer.copy(prof = "buds", owner = false)
            assertFalse(EhState.showEarbudBattery(true, now))
        } finally {
            EhState.peers.remove(peer.name)
            EhState.running = previousRunning
            EhState.airPodsOwner = previousOwner
            EhState.batProfile = previousProfile
            EhState.batDev = previousSender
            EhState.batAt = previousTime
        }
    }

    @Test fun handoffKeepsTheLastValidReading() {
        val peer = setOf("mac")
        assertEquals(emptySet<String>() to peer, ClipRoute.plan("airpods-case", 180, "both", peer, peer, peer, 65536))
        val exact = CaseBattery(84, 1000, true)
        assertEquals("84,1000,1", exact.encode())
        assertEquals(exact, CaseBattery.decode(exact.encode(), 2000))
        assertNull(CaseBattery.decode("-1,2000,1", 2000))
        assertNull(CaseBattery.decode("90,62001,1", 2000))
        assertFalse(CaseBattery(90, 900, true).newerThan(exact))
        assertFalse(CaseBattery(80, 2000, false).newerThan(exact))
        assertFalse(CaseBattery(70, 2000, false).newerThan(exact))
        assertTrue(exact.newerThan(CaseBattery(70, 2000, false)))
        assertTrue(CaseBattery(70, 122_000, false).newerThan(exact))
        assertTrue(CaseBattery(0, 2000, true).newerThan(exact))
    }
}
