package com.earhop.logger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AirPodsBatteryCareTest {
    private val care = AirPodsBatteryCare()
    private fun sample(level: Int, at: Long, charging: Boolean = true) = AirPodsBatteryCare.Sample(level, at, charging)

    @Test fun chargeTargetRequiresAllChargingPartsAndFiresOnce() {
        assertFalse(care.reachedTarget(listOf(sample(77, 1), sample(75, 1), null), 1, 80))
        val waiting = listOf(sample(80, 2, false), null, null)
        assertFalse(care.reachedTarget(waiting, 2, 80))
        val completed = listOf(sample(80, 2, false), sample(81, 3), null)
        assertTrue(care.reachedTarget(completed, 3, 80))
        assertFalse(care.reachedTarget(completed, 4, 80))
    }

    @Test fun learnsFromContinuousListeningAndNotFromBeingIdle() {
        val start = sample(90, 1, false)
        assertNull(care.observe(0, start, true, null))
        assertNull(care.observe(0, sample(89, 60_001, false), false, null))
        val restart = sample(80, 120_001, false)
        assertNull(care.observe(0, restart, true, null))
        val next = sample(76, 360_001, false)
        val learned = care.observe(0, next, true, null)
        assertEquals(AirPodsBatteryCare.Estimate(80, false), care.estimate(next, learned, 100))
        assertNull(care.estimate(next, null, 100))
    }

    @Test fun caseReminderRequiresDockingAndFreshLowReading() {
        val low = CaseBattery(18, 50, exact = true)
        assertFalse(care.remindCase(0, low, 100))
        assertTrue(care.remindCase(1, low, 110))
        assertFalse(care.remindCase(2, low, 120))
        care.clearSession()
        assertFalse(care.remindCase(1, low, 310_000))
    }
}
