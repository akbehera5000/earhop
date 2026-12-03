package com.earhop.logger

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AacpProtocolTest {
    private fun b(vararg v: Int) = ByteArray(v.size) { v[it].toByte() }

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

    @Test fun lateEchoDoesNotPullTheChoiceBack() {
        // Picked Off (1) at 1000 ms; the late echo of an earlier Noise Cancellation (2) is not shown until 3500 ms.
        assertEquals("off", AacpProtocol.shownNoise(2, 1, 1000, 1200))
        assertEquals("off", AacpProtocol.shownNoise(2, 1, 1000, 3400))
        assertEquals("anc", AacpProtocol.shownNoise(2, 1, 1000, 3500))
        assertEquals("transparency", AacpProtocol.shownNoise(3, null, 0, 5000))
        assertNull(AacpProtocol.shownNoise(null, null, 0, 5000))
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
}
