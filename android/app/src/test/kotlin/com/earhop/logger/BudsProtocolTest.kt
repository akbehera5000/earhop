package com.earhop.logger

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
import org.junit.Test

class BudsProtocolTest {
    @Test fun touchActionsAndFitResultsAreConfirmed() {
        assertEquals(0x24, BudsProtocol.holdActionsFor(0x21, false, 4))
        assertEquals(0x33, BudsProtocol.holdActionsFor(0x24, true, 3))
        assertEquals(0x12, BudsProtocol.holdActionsFor(0x33, true, 1))
        val state = BudsProtocol.State()
        val bytes = ByteArray(46)
        bytes[14] = 0x46; bytes[15] = 1; bytes[11] = 0x24; bytes[32] = 1
        val report = BudsProtocol.Msg(0x61, bytes, verified = true)
        BudsProtocol.apply(report, state)
        assertEquals(0x24, state.holdActions)
        assertEquals(true, state.edgeVolume)
        assertTrue(report.confirms(0x92, 0x24))
        assertFalse(BudsProtocol.Msg(0x42, byteArrayOf(0x92.toByte(), 2), true).confirms(0x92, 0x24))
        assertTrue(BudsProtocol.Msg(0x42, byteArrayOf(0x92.toByte(), 2, 4), true).confirms(0x92, 0x24))
        state.tap = true; state.doubleCall = true
        assertEquals(listOf<Byte>(1, 1, 0, 0, 1, 1, 0), BudsProtocol.touchCommand(true, state, hold = true).drop(4).take(7))
        assertEquals("Left: Good fit · Right: Adjust fit", BudsProtocol.Msg(0x9E, byteArrayOf(1, 0), true).fitResult())
        assertNull(BudsProtocol.Msg(0x9E, byteArrayOf(1), true).fitResult())
        assertNull(BudsProtocol.Msg(0x9E, byteArrayOf(1, 0)).fitResult())
    }

    @Test fun ambientLevelAndOneEarNoiseRequireValidBuds2ProReports() {
        val bytes = ByteArray(46)
        bytes[0] = 14; bytes[14] = 0x46; bytes[15] = 1
        bytes[23] = 2; bytes[28] = 1
        val state = BudsProtocol.State()
        BudsProtocol.apply(BudsProtocol.Msg(0x61, bytes), state)
        assertNull(state.ambientLevel)
        assertNull(state.oneEarNoise)
        val report = BudsProtocol.Msg(0x61, bytes, verified = true)
        BudsProtocol.apply(report, state)
        assertEquals(2, state.ambientLevel)
        assertEquals(true, state.oneEarNoise)
        assertTrue(report.confirms(0x84, 2))
        assertFalse(report.confirms(0x6F, 0))
        val ack = BudsProtocol.Msg(0x42, byteArrayOf(0x6F, 0), verified = true)
        BudsProtocol.apply(ack, state)
        assertEquals(false, state.oneEarNoise)
        bytes[23] = 3
        assertNull(report.ambientLevel)
        bytes[45] = 1
        BudsProtocol.apply(report, state)
        assertEquals(3, state.ambientLevel)
        bytes[45] = 0
        BudsProtocol.apply(report, state)
        assertNull(state.ambientLevel)
    }

    @Test fun voiceDetectRequiresAConfirmedBuds2ProReport() {
        val state = BudsProtocol.State()
        val ack = BudsProtocol.Msg(0x42, byteArrayOf(0x7B, 2), verified = true)
        BudsProtocol.apply(ack, state)
        assertNull(state.voiceSeconds)
        val bytes = ByteArray(46)
        bytes[0] = 14; bytes[14] = 0x46; bytes[15] = 1
        bytes[26] = 1; bytes[27] = 1
        BudsProtocol.apply(BudsProtocol.Msg(0x61, bytes), state)
        assertNull(state.voiceDetect)
        BudsProtocol.apply(BudsProtocol.Msg(0x61, bytes, verified = true), state)
        assertEquals(true, state.voiceDetect)
        assertEquals(10, state.voiceSeconds)
        BudsProtocol.apply(ack, state)
        assertEquals(15, state.voiceSeconds)
        assertTrue(ack.confirms(0x7B, 2))
        assertFalse(ack.confirms(0x7A, 2))
        BudsProtocol.apply(BudsProtocol.Msg(0x61, bytes.copyOf(27), verified = true), state)
        assertEquals(15, state.voiceSeconds)
        assertEquals(listOf(0, 1, 2), listOf(5, 10, 15).map { BudsProtocol.voiceDurationCommand(it)!![4].toInt() })
        assertNull(BudsProtocol.voiceDurationCommand(20))
    }

    @Test fun batteryAgeOnlyChangesOnAReportAndCaseIsMarkedCached() {
        val state = BudsProtocol.State()
        val payload = byteArrayOf(0, 82, 80, 0, 0, 0x11, 45, 1)
        val report = BudsProtocol.Msg(BudsProtocol.ID_STATUS, payload, verified = true)
        BudsProtocol.apply(report, state, 1000L)
        assertEquals(1000L, state.batteryAt)
        assertTrue(state.caseLive)
        val ack = BudsProtocol.Msg(BudsProtocol.ID_ACK, byteArrayOf(BudsProtocol.ID_NOISE.toByte(), 1), verified = true)
        BudsProtocol.apply(ack, state, 2000L)
        assertEquals(1000L, state.batteryAt)
        assertTrue(ack.confirms(BudsProtocol.ID_NOISE, 1))
        assertFalse(ack.confirms(BudsProtocol.ID_EQUALIZER, 1))
        assertFalse(ack.confirms(BudsProtocol.ID_NOISE, 2))
        payload[6] = 0
        BudsProtocol.apply(report, state, 3000L)
        assertEquals(3000L, state.batteryAt)
        assertEquals(45, state.battCase)
        assertFalse(state.caseLive)
        assertFalse(state.chargeCase)
    }

    @Test fun equalizerRestoreNeedsMatchingVerifiedReadback() {
        val setting = BudsProtocol.ID_EQUALIZER
        val payload = ext(0x11).copyOf(13).also { it[9] = 4 }
        assertFalse(BudsProtocol.Msg(BudsProtocol.ID_EXTENDED_STATUS, payload).confirms(setting, 4))
        val report = BudsProtocol.Msg(BudsProtocol.ID_EXTENDED_STATUS, payload, verified = true)
        assertFalse(report.confirms(setting, 1))
        assertTrue(report.confirms(setting, 4))
    }

    private fun frame(id: Int, payload: ByteArray): List<Byte> {
        val size = 1 + payload.size + 2
        val l = ArrayList<Byte>()
        l.add(0xFD.toByte()); l.add((size and 0xFF).toByte()); l.add((size shr 8).toByte()); l.add(id.toByte())
        payload.forEach { l.add(it) }
        l.add(0); l.add(0); l.add(0xDD.toByte())
        return l
    }

    private fun ext(placement: Int) = ByteArray(10).also { it[0] = 13; it[2] = 80; it[3] = 70; it[6] = placement.toByte() }

    @Test fun parsesBothWearing() {
        val buf = frame(0x61, ext(0x11)).toMutableList()
        val m = BudsProtocol.extract(buf)
        assertEquals(1, m.size)
        assertEquals(0, buf.size)
        val s = BudsProtocol.status(m[0])!!
        assertEquals("both", s.ear)
        assertEquals(80, s.batteryLeft)
        assertEquals(70, s.batteryRight)
    }

    @Test fun oneAndNone() {
        assertEquals("one", BudsProtocol.status(BudsProtocol.extract(frame(0x61, ext(0x12)).toMutableList())[0])!!.ear)
        assertEquals("one", BudsProtocol.status(BudsProtocol.extract(frame(0x61, ext(0x21)).toMutableList())[0])!!.ear)
        assertEquals("none", BudsProtocol.status(BudsProtocol.extract(frame(0x61, ext(0x22)).toMutableList())[0])!!.ear)
        assertEquals("none", BudsProtocol.status(BudsProtocol.extract(frame(0x61, ext(0x34)).toMutableList())[0])!!.ear)
    }

    @Test fun shortStatusMessage() {
        val p = ByteArray(8).also { it[0] = 5; it[1] = 90; it[2] = 91; it[5] = 0x11; it[6] = 60 }
        val s = BudsProtocol.status(BudsProtocol.extract(frame(0x60, p).toMutableList())[0])!!
        assertEquals("both", s.ear)
        assertEquals(60, s.batteryCase)
    }

    @Test fun partialAndJunk() {
        val all = frame(0x61, ext(0x11))
        val buf = ArrayList<Byte>()
        buf.add(0x00); buf.add(0x55)
        buf.addAll(all.take(7))
        assertEquals(0, BudsProtocol.extract(buf).size)
        buf.addAll(all.drop(7))
        assertEquals(1, BudsProtocol.extract(buf).size)
    }

    @Test fun twoFramesAndOtherIds() {
        val buf = (frame(0x70, ByteArray(2)) + frame(0x61, ext(0x11))).toMutableList()
        val m = BudsProtocol.extract(buf)
        assertEquals(2, m.size)
        assertNull(BudsProtocol.status(m[0]))
        assertEquals("both", BudsProtocol.status(m[1])!!.ear)
    }

    @Test fun badEndByteIsSkipped() {
        val bad = frame(0x61, ext(0x11)).toMutableList()
        bad[bad.size - 1] = 0
        assertEquals(0, BudsProtocol.extract(bad).size)
    }

    @Test fun crcAndEncodeRoundTrip() {
        // CRC16 XModem check value for "123456789" is 0x31C3.
        assertEquals(0x31C3, BudsProtocol.crc16("123456789".toByteArray()))
        val bytes = BudsProtocol.noiseCommand("anc")
        assertEquals(0xFD, bytes[0].toInt() and 0xFF)
        assertEquals(0xDD, bytes.last().toInt() and 0xFF)
        val m = BudsProtocol.extract(bytes.toMutableList())
        assertEquals(1, m.size)
        assertEquals(BudsProtocol.ID_NOISE, m[0].id)
        assertEquals(1, m[0].payload[0].toInt())
    }

    private fun extFull(noise: Int, eq: Int, touch: Int, place: Int): ByteArray {
        val p = ByteArray(40)
        p[0] = 5; p[2] = 80; p[3] = 70; p[6] = place.toByte(); p[7] = 55; p[9] = eq.toByte(); p[10] = touch.toByte()
        p[12] = noise.toByte(); p[19] = 0; p[35] = 1
        return p
    }

    @Test fun parsesFullExtendedStatus() {
        val s = BudsProtocol.State()
        val m = BudsProtocol.Msg(0x61, extFull(noise = 2, eq = 3, touch = 0x8F, place = 0x12))
        assertEquals(true, BudsProtocol.apply(m, s))
        assertEquals("ambient", s.noise)
        assertEquals("dynamic", s.eq)
        assertEquals("wearing", s.placeL)
        assertEquals("idle", s.placeR)
        assertEquals("one", s.ear)
        assertEquals(80, s.battL); assertEquals(70, s.battR); assertEquals(55, s.battCase)
        assertEquals(true, s.touchOn); assertEquals(true, s.hold)
        assertEquals(true, s.seamless)
        assertEquals(true, s.spatial)
        assertEquals(false, BudsProtocol.apply(m, s)) // same message again changes nothing
        val closed = extFull(noise = 2, eq = 3, touch = 0x8F, place = 0x12).also { it[7] = 0 }
        BudsProtocol.apply(BudsProtocol.Msg(0x61, closed), s)
        assertEquals(55, s.battCase) // a closed case reports 0: keep the last level
    }

    @Test fun ackAndNoiseUpdate() {
        val s = BudsProtocol.State()
        BudsProtocol.apply(BudsProtocol.Msg(BudsProtocol.ID_ACK, byteArrayOf(BudsProtocol.ID_EQUALIZER.toByte(), 4)), s)
        assertEquals("clear", s.eq)
        BudsProtocol.apply(BudsProtocol.Msg(BudsProtocol.ID_NOISE_UPDATE, byteArrayOf(1)), s)
        assertEquals("anc", s.noise)
        BudsProtocol.apply(BudsProtocol.Msg(BudsProtocol.ID_ACK, byteArrayOf(BudsProtocol.ID_SPATIAL.toByte(), 1)), s)
        assertEquals(true, s.spatial)
    }

    @Test fun chargingBudCountsAsInCase() {
        val s = BudsProtocol.State()
        val p = ByteArray(8).also { it[1] = 90; it[2] = 90; it[5] = 0x22; it[6] = 40; it[7] = 0x10 }
        BudsProtocol.apply(BudsProtocol.Msg(0x60, p), s)
        assertEquals("case", s.placeL)
        assertEquals("idle", s.placeR)
    }

    @Test fun commandPayloads() {
        val s = BudsProtocol.State()
        assertEquals(1, BudsProtocol.extract(BudsProtocol.eqCommand("bass").toMutableList())[0].payload[0].toInt())
        assertEquals(0, BudsProtocol.extract(BudsProtocol.seamlessCommand(true).toMutableList())[0].payload[0].toInt())
        val on = BudsProtocol.extract(BudsProtocol.touchCommand(true, s).toMutableList())[0].payload
        assertEquals(7, on.size)
        assertEquals(1, on[0].toInt())
        assertEquals(1, on[1].toInt()) // no gestures known, so all are enabled
    }

    @Test fun locatorStopRequiresTheStopEvent() {
        val state = BudsProtocol.State()
        BudsProtocol.apply(BudsProtocol.Msg(BudsProtocol.ID_ACK, byteArrayOf(BudsProtocol.ID_FIND_STOP.toByte(), 0)), state)
        assertEquals(false, state.findEnded)
        BudsProtocol.apply(BudsProtocol.Msg(BudsProtocol.ID_FIND_STOP, byteArrayOf()), state)
        assertEquals(true, state.findEnded)
    }

    @Test fun findSafety() {
        for (left in listOf("wearing", "unknown", "disconnected", "case", "idle")) {
            for (right in listOf("wearing", "unknown", "disconnected", "case", "idle")) {
                val s = BudsProtocol.State().apply { placeL = left; placeR = right }
                val allowed = (left == "idle" && right in listOf("case", "idle")) ||
                    (right == "idle" && left == "case")
                assertEquals("left=$left right=$right", allowed, BudsProtocol.findRefusal(s) == null)
            }
        }
        val report = BudsProtocol.extract(goodFrame(BudsProtocol.ID_EXTENDED_STATUS, extFull(0, 0, 0, 0x22))).single()
        assertEquals(true, report.verified && report.reportsPlacement)
        val truncated = BudsProtocol.extract(goodFrame(BudsProtocol.ID_EXTENDED_STATUS, ext(0x22).take(7).toByteArray())).single()
        assertEquals(false, truncated.reportsPlacement)
    }

    // ---- checksum and malformed frame fixtures (synthetic frames built with the documented layout) ----

    private fun goodFrame(id: Int, payload: ByteArray) = BudsProtocol.encode(id, payload).toMutableList()

    @Test fun validChecksumIsCounted() {
        val crc = BudsProtocol.CrcStats()
        val m = BudsProtocol.extract(goodFrame(0x61, ext(0x11)), crc)
        assertEquals(1, m.size); assertEquals(1, crc.good); assertEquals(0, crc.bad)
        assertEquals(true, crc.enforcing)
    }

    @Test fun badPlacementChecksumIsDroppedEvenBeforeFirstGoodFrame() {
        val crc = BudsProtocol.CrcStats()
        assertTrue(BudsProtocol.extract(frame(0x61, ext(0x22).copyOf(13)).toMutableList(), crc).isEmpty())
        assertEquals(1, crc.bad)
        assertFalse(crc.enforcing)
        assertEquals(1, BudsProtocol.extract(goodFrame(0x61, ext(0x11)), crc).size)
        // Now verified: a bad frame is dropped and the good frame after it still parses.
        val buf = (frame(0x61, ext(0x22)) + goodFrame(0x61, ext(0x12))).toMutableList()
        val m = BudsProtocol.extract(buf, crc)
        assertEquals(1, m.size)
        assertEquals("one", BudsProtocol.status(m[0])!!.ear)
        assertEquals(2, crc.bad)
    }

    @Test fun bigEndianChecksumAccepted() {
        val f = goodFrame(0x61, ext(0x11))
        val lo = f[f.size - 3]; f[f.size - 3] = f[f.size - 2]; f[f.size - 2] = lo
        val crc = BudsProtocol.CrcStats()
        assertEquals(1, BudsProtocol.extract(f, crc).size); assertEquals(1, crc.good)
    }

    @Test fun oversizedLengthIsJunkAndDoesNotStall() {
        val junk = listOf(0xFD, 0xFF, 0x03, 0x61).map { it.toByte() }
        val buf = (junk + goodFrame(0x61, ext(0x11))).toMutableList()
        val m = BudsProtocol.extract(buf, BudsProtocol.CrcStats())
        assertEquals(1, m.size)
        assertEquals(0, buf.size)
    }

    @Test fun tooShortLengthIsSkipped() {
        val junk = listOf(0xFD, 0x02, 0x00, 0x61, 0xDD).map { it.toByte() }
        val buf = (junk + goodFrame(0x60, ByteArray(8).also { it[5] = 0x11 })).toMutableList()
        val m = BudsProtocol.extract(buf)
        assertEquals(1, m.size)
        assertEquals("both", BudsProtocol.status(m[0])!!.ear)
    }

    @Test fun truncatedFrameWaitsForTheRest() {
        val f = goodFrame(0x61, ext(0x11))
        val buf = f.take(f.size - 1).toMutableList()
        assertEquals(0, BudsProtocol.extract(buf).size)
        assertEquals(f.size - 1, buf.size)
        buf.add(f.last())
        assertEquals(1, BudsProtocol.extract(buf).size)
    }
}
