package com.earhop.logger

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AacpProtocolTest {
    private fun b(vararg v: Int) = ByteArray(v.size) { v[it].toByte() }

    @Test fun unknownWearCodesDoNotBecomeRemovalReports() {
        assertEquals(AacpProtocol.Msg.Ear(0, 2), AacpProtocol.parse(b(4, 0, 4, 0, 6, 0, 0, 2), 8))
        for ((primary, secondary) in listOf(0 to 255, 3 to 1)) {
            val report = AacpProtocol.parse(b(4, 0, 4, 0, 6, 0, primary, secondary), 8) as AacpProtocol.Msg.Ear
            assertEquals("unknown", report.ear)
            assertFalse(report.canLocate)
        }
    }

    @Test fun equalizerRoundTripAndValidation() {
        val eq = AacpProtocol.Equalizer(true, 61, 50, 42)
        val packet = b(4, 0, 4, 0, 0x63, 0, 5, 0, 1, 2, 61, 50, 42)
        assertArrayEquals(packet, eq.packet())
        assertEquals(eq, AacpProtocol.parse(packet, packet.size))
        assertNull(AacpProtocol.parse(packet, 12))
        packet[12] = 101
        assertNull(AacpProtocol.parse(packet, packet.size))
    }

    @Test fun noiseCommands() {
        val (ancId, ancValue) = AacpProtocol.noiseSettings("anc", 1).single()
        val (adaptiveId, adaptiveValue) = AacpProtocol.noiseSettings("adaptive", 1).single()
        assertArrayEquals(b(4, 0, 4, 0, 9, 0, 0x0D, 2, 0, 0, 0), AacpProtocol.control(ancId, ancValue))
        assertArrayEquals(b(4, 0, 4, 0, 9, 0, 0x0D, 4, 0, 0, 0), AacpProtocol.control(adaptiveId, adaptiveValue))
        assertArrayEquals(b(4, 0, 4, 0, 9, 0, 0x28, 2, 0, 0, 0), AacpProtocol.control(AacpProtocol.CONVERSATION, 2))
    }

    @Test fun offAllowsOffFirst() {
        assertEquals(listOf(0x34 to 1, 0x0D to 1), AacpProtocol.noiseSettings("off", null))
        assertEquals(listOf(0x34 to 1, 0x0D to 1), AacpProtocol.noiseSettings("off", 2))
        assertEquals(listOf(0x0D to 1), AacpProtocol.noiseSettings("off", 1))
        assertEquals(listOf(0x0D to 2), AacpProtocol.noiseSettings("anc", 2))
        assertEquals(emptyList<Pair<Int, Int>>(), AacpProtocol.noiseSettings("ambient", 1))
    }

    @Test fun onlyRecognizedReportsMapToListeningModes() {
        assertNull(AacpProtocol.modeName(0))
        assertEquals("anc", AacpProtocol.modeName(2))
        assertEquals("transparency", AacpProtocol.modeName(3))
    }

    @Test fun conversationAwarenessReadbackMapsOnlyKnownValues() {
        val id = AacpProtocol.CONVERSATION
        for ((value, expected) in listOf(1 to true, 2 to false, 0 to null)) {
            val packet = AacpProtocol.control(id, value)
            val report = AacpProtocol.parse(packet, packet.size) as AacpProtocol.Msg.Setting
            assertEquals(id, report.id)
            assertEquals(expected, AacpProtocol.switchValue(report.value))
        }
    }

    @Test fun oneAirPodAncReadbackIsSeparateFromListeningMode() {
        for ((value, enabled) in listOf(1 to true, 2 to false)) {
            val packet = b(4, 0, 4, 0, 9, 0, 0x1B, value, 0, 0, 0)
            assertArrayEquals(packet, AacpProtocol.control(AacpProtocol.ONE_BUD, value))
            val report = AacpProtocol.parse(packet, packet.size) as AacpProtocol.Msg.Setting
            assertEquals(AacpProtocol.ONE_BUD, report.id)
            assertEquals(enabled, AacpProtocol.switchValue(report.value))
        }
    }

    @Test fun adaptiveStrengthRequiresConfirmedAdaptiveMode() {
        for (mode in listOf(null, "off", "anc", "transparency")) {
            assertFalse(AacpProtocol.canSetAdaptiveLevel(mode, 50))
        }
        assertTrue(AacpProtocol.canSetAdaptiveLevel("adaptive", 0))
        assertTrue(AacpProtocol.canSetAdaptiveLevel("adaptive", 100))
        assertFalse(AacpProtocol.canSetAdaptiveLevel("adaptive", 101))
        assertFalse(AacpProtocol.canSetAdaptiveLevel("adaptive", 76))
        assertEquals(listOf(0, 1, 2), listOf(18, 50, 76).map(AacpProtocol::adaptiveLevelIndex))
    }

    @Test fun adaptiveStrengthReadbackIsSeparateFromListeningMode() {
        for (value in listOf(0, 18, 50, 100)) {
            val packet = b(4, 0, 4, 0, 9, 0, 0x2E, value, 0, 0, 0)
            assertArrayEquals(packet, AacpProtocol.control(AacpProtocol.ADAPTIVE_LEVEL, value))
            assertEquals(AacpProtocol.Msg.Setting(AacpProtocol.ADAPTIVE_LEVEL, value),
                AacpProtocol.parse(packet, packet.size))
        }
    }

    @Test fun cycleBitsRoundTrip() {
        val m = setOf("anc", "transparency", "adaptive")
        assertEquals(0x0E, AacpProtocol.cycleBits(m))
        assertEquals(m, AacpProtocol.cycleModes(0x0E))
    }

    @Test fun parsesSettingAndEar() {
        val s = b(4, 0, 4, 0, 9, 0, 0x0D, 3, 0, 0, 0)
        assertEquals(AacpProtocol.Msg.Setting(0x0D, 3), AacpProtocol.parse(s, s.size))
        val e = b(4, 0, 4, 0, 6, 0, 0, 1)
        assertEquals(AacpProtocol.Msg.Ear(0, 1), AacpProtocol.parse(e, e.size))
        assertNull(AacpProtocol.parse(b(1, 2, 3), 3))
    }

    @Test fun locatorRequiresBothOutAndAtLeastOneOutsideCase() {
        val allowed = setOf(1 to 1, 1 to 2, 2 to 1)
        for (primary in listOf(0, 1, 2, 3, 255)) {
            for (secondary in listOf(0, 1, 2, 3, 255)) {
                val packet = b(4, 0, 4, 0, 6, 0, primary, secondary)
                val placement = AacpProtocol.parse(packet, packet.size) as AacpProtocol.Msg.Ear
                assertEquals((primary to secondary) in allowed, placement.canLocate)
            }
        }
    }

    @Test fun parsesBattery() {
        // right 80 % not charging, left 75 % charging, case disconnected
        val p = b(4, 0, 4, 0, 4, 0, 3, 2, 1, 80, 2, 1, 4, 1, 75, 1, 1, 8, 1, 0, 4, 1)
        val m = AacpProtocol.parse(p, p.size) as AacpProtocol.Msg.Power
        assertEquals(AacpProtocol.Battery(left = 75, right = 80, chargingLeft = true), m.battery)
        assertNull(AacpProtocol.parse(p, 12)) // cut short
    }

    @Test fun partialBatteryReportsPreserveOmittedPartsAndClearDisconnectedParts() {
        fun power(part: Int, level: Int, status: Int): AacpProtocol.Msg.Power {
            val packet = b(4, 0, 4, 0, 4, 0, 1, part, 1, level, status, 1)
            return AacpProtocol.parse(packet, packet.size) as AacpProtocol.Msg.Power
        }
        val first = power(4, 75, 1).merge(AacpProtocol.Battery(), 1000)
        val second = power(2, 0, 2).merge(first, 2000)
        val complete = power(8, 61, 1).merge(second, 3000)
        assertEquals(AacpProtocol.Battery(75, 0, 61, chargingLeft = true, chargingCase = true,
            leftAt = 1000, rightAt = 2000, caseAt = 3000), complete)
        assertFalse(complete.withFreshCharging(121_000).chargingLeft)
        assertTrue(complete.withFreshCharging(121_000).chargingCase)
        assertEquals(complete.copy(case = -1, chargingCase = false, caseAt = 4000), power(8, 0, 4).merge(complete, 4000))
    }
}
