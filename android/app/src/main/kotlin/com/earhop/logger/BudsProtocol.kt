package com.earhop.logger

/**
 * Galaxy Buds Bluetooth serial messages, only the parts EarHop needs: framing and the wear status.
 * Frame: 0xFD, two length bytes (little endian, low 10 bits = id + payload + crc), id, payload, 2 crc bytes, 0xDD.
 * Status messages 0x60 and 0x61 carry the placement of each bud as two nibbles: 1 wearing, 2 out, 3 in case, 4 closed case.
 */
object BudsProtocol {
    const val SOM = 0xFD
    const val EOM = 0xDD
    const val ID_STATUS = 0x60
    const val ID_EXTENDED_STATUS = 0x61
    val requestStatus get() = encode(136, byteArrayOf(1, 1, 34))
    const val SERVICE_UUID = "2e73a4ad-332d-41fc-90e2-16bef06523f2"

    class Msg(val id: Int, val payload: ByteArray, val verified: Boolean = false) {
        private val buds2ProStatus: Boolean get() = verified && id == ID_EXTENDED_STATUS && payload.size > 17 &&
            (u(payload, 14) + (u(payload, 15) shl 8) in 325..328 || u(payload, 16) + (u(payload, 17) shl 8) in 325..328)

        val reportsVoiceDetect get() = buds2ProStatus && payload.size > 27
        val extraHighAmbient: Boolean? get() = when {
            !buds2ProStatus -> null
            u(payload, 0) < 13 -> false
            payload.size > 45 && u(payload, 45) in 0..1 -> u(payload, 45) == 1
            else -> null
        }
        val ambientLevel get() = if (buds2ProStatus && payload.size > 23) u(payload, 23).takeIf { it <= 2 || it == 3 && extraHighAmbient == true } else null
        val oneEarNoise get() = if (buds2ProStatus && payload.size > 28) u(payload, 28).takeIf { it in 0..1 } else null

        val holdActions get() = if (buds2ProStatus) u(payload, 11) else null
        val edgeVolume get() = if (buds2ProStatus && payload.size > 32) u(payload, 32).takeIf { it in 0..1 } else null
        fun fitResult(): String? {
            if (!verified || id != ID_FIT_RESULT || payload.size < 2) return null
            val results = listOf("Adjust fit", "Good fit", "Couldn’t measure")
            val left = results.getOrNull(u(payload, 0)) ?: return null
            val right = results.getOrNull(u(payload, 1)) ?: return null
            return "Left: $left · Right: $right"
        }

        fun confirms(id: Int, value: Int): Boolean {
            if (!verified) return false
            val p = payload
            val reported = when {
                this.id == ID_ACK && id == ID_HOLD_ACTIONS && p.size >= 3 && u(p, 0) == id &&
                    u(p, 1) <= 15 && u(p, 2) <= 15 -> (u(p, 1) shl 4) or u(p, 2)
                this.id == ID_ACK && id != ID_HOLD_ACTIONS && (id != ID_LOCK_TOUCHPAD || value < 2) && p.size >= 2 && u(p, 0) == id -> u(p, 1)
                this.id == ID_NOISE_UPDATE && id == ID_NOISE && p.isNotEmpty() -> u(p, 0)
                this.id == ID_EXTENDED_STATUS && p.size > 12 -> when (id) {
                    ID_NOISE -> u(p, 12)
                    ID_EQUALIZER -> u(p, 9)
                    ID_LOCK_TOUCHPAD -> if (value >= 2) 2 + (u(p, 10) and 1) else u(p, 10) shr 7
                    ID_SEAMLESS -> if (p.size > 19) u(p, 19) else -1
                    ID_HOLD_ACTIONS -> holdActions ?: -1
                    ID_EDGE_VOLUME -> edgeVolume ?: -1
                    ID_AMBIENT_LEVEL -> ambientLevel ?: -1
                    ID_ONE_EAR_NOISE -> oneEarNoise ?: -1
                    ID_VOICE_DETECT -> if (reportsVoiceDetect) u(p, 26) else -1
                    ID_VOICE_DURATION -> if (reportsVoiceDetect) u(p, 27) else -1
                    else -> -1
                }
                else -> -1
            }
            return reported == value
        }
        val reportsPlacement get() = (id == ID_STATUS && payload.size > 6) ||
            (id == ID_EXTENDED_STATUS && payload.size > 12)
    }
    class Status(val left: Int, val right: Int, val batteryLeft: Int, val batteryRight: Int, val batteryCase: Int) {
        val wearing get() = (if (left == 1) 1 else 0) + (if (right == 1) 1 else 0)
        val ear get() = when (wearing) { 2 -> "both"; 1 -> "one"; else -> "none" }
    }

    /** Takes complete frames out of the front of buf and returns them. Partial data stays in buf. Junk before a frame is dropped. */
    /** Largest frame EarHop accepts. Real status frames are well under 100 bytes; a bigger length is junk. */
    const val MAX_SIZE = 600

    /**
     * Status frames always need a valid checksum. Other frame types keep the compatibility fallback until the
     * first valid frame.
     */
    class CrcStats {
        var good = 0
        var bad = 0
        val enforcing get() = good > 0
    }

    /** True when the two checksum bytes match id + payload, in either byte order. */
    fun crcOk(id: Int, payload: ByteArray, lo: Int, hi: Int): Boolean {
        val c = crc16(byteArrayOf(id.toByte()) + payload)
        return c == (lo or (hi shl 8)) || c == (hi or (lo shl 8))
    }

    /** Takes complete frames off the front of buf. With crc set, frames are checked as described on CrcStats. */
    fun extract(buf: MutableList<Byte>, crc: CrcStats? = null): List<Msg> {
        val out = ArrayList<Msg>()
        while (true) {
            val start = buf.indexOfFirst { (it.toInt() and 0xFF) == SOM }
            if (start < 0) { buf.clear(); break }
            repeat(start) { buf.removeAt(0) }
            if (buf.size < 4) break
            val size = ((buf[1].toInt() and 0xFF) or ((buf[2].toInt() and 0xFF) shl 8)) and 0x3FF
            if (size < 3 || size > MAX_SIZE) { buf.removeAt(0); continue }
            val total = 4 + size
            if (buf.size < total) break
            if ((buf[total - 1].toInt() and 0xFF) != EOM) { buf.removeAt(0); continue }
            val id = buf[3].toInt() and 0xFF
            val payload = ByteArray(size - 3) { buf[4 + it] }
            val verified = crcOk(id, payload, buf[total - 3].toInt() and 0xFF, buf[total - 2].toInt() and 0xFF)
            if (crc != null) {
                if (verified) crc.good++
                else {
                    crc.bad++
                    if (crc.enforcing || id == ID_STATUS || id == ID_EXTENDED_STATUS) { buf.removeAt(0); continue }
                }
            }
            repeat(total) { buf.removeAt(0) }
            out.add(Msg(id, payload, verified))
        }
        return out
    }

    private fun u(b: ByteArray, i: Int) = b[i].toInt() and 0xFF

    fun status(m: Msg): Status? = when {
        m.id == ID_EXTENDED_STATUS && m.payload.size > 6 ->
            Status(u(m.payload, 6) shr 4, u(m.payload, 6) and 15, u(m.payload, 2), u(m.payload, 3), -1)
        m.id == ID_STATUS && m.payload.size > 6 ->
            Status(u(m.payload, 5) shr 4, u(m.payload, 5) and 15, u(m.payload, 1), u(m.payload, 2), u(m.payload, 6))
        else -> null
    }

    // ---- commands and full state (Buds2 Pro layout; byte positions follow the open source
    // omarchy-galaxy-buds-pro project, MIT licensed, which documents them per model) ----

    const val ID_ACK = 66
    const val ID_NOISE_UPDATE = 119
    const val ID_NOISE = 120
    const val ID_AMBIENT_LEVEL = 0x84
    const val ID_ONE_EAR_NOISE = 0x6F
    val AMBIENT_LEVELS = listOf("Low", "Medium", "High", "Extra high")
    const val ID_VOICE_DETECT = 0x7A
    const val ID_VOICE_DURATION = 0x7B
    const val ID_SPATIAL = 124
    const val ID_EQUALIZER = 134
    const val ID_LOCK_TOUCHPAD = 144
    const val ID_HOLD_ACTIONS = 0x92
    const val ID_EDGE_VOLUME = 0x95
    const val ID_FIT = 0x9D
    const val ID_FIT_RESULT = 0x9E
    val HOLD_ACTIONS = mapOf(1 to "Voice assistant", 2 to "Noise controls", 3 to "Volume", 4 to "Spotify")
    const val ID_FIND_START = 160
    const val ID_FIND_STOP = 161
    const val ID_MUTE = 162
    const val ID_MUTE_UPDATED = 163
    const val ID_SEAMLESS = 175

    val VOICE_SECONDS = listOf(5, 10, 15)
    val NOISE_MODES = listOf("off", "anc", "ambient")
    val EQ_PRESETS = listOf("off", "bass", "soft", "dynamic", "clear", "treble")

    private val CRC_TABLE = IntArray(256) { i ->
        var c = i shl 8
        repeat(8) { c = if (c and 0x8000 != 0) ((c shl 1) xor 0x1021) and 0xFFFF else (c shl 1) and 0xFFFF }
        c
    }

    /** CRC16 CCITT (XModem) over message id and payload. */
    fun crc16(data: ByteArray): Int {
        var crc = 0
        for (b in data) crc = ((crc shl 8) xor CRC_TABLE[((crc shr 8) xor (b.toInt() and 0xFF)) and 0xFF]) and 0xFFFF
        return crc
    }

    fun encode(id: Int, payload: ByteArray = ByteArray(0)): ByteArray {
        val size = 1 + payload.size + 2
        val body = ByteArray(1 + payload.size).also { it[0] = id.toByte(); payload.copyInto(it, 1) }
        val crc = crc16(body)
        val out = java.io.ByteArrayOutputStream()
        out.write(SOM); out.write(size and 0xFF); out.write((size shr 8) and 0xFF)
        out.write(body)
        out.write(crc and 0xFF); out.write((crc shr 8) and 0xFF)
        out.write(EOM)
        return out.toByteArray()
    }

    fun noiseCommand(mode: String) = encode(ID_NOISE, byteArrayOf(NOISE_MODES.indexOf(mode).coerceAtLeast(0).toByte()))
    fun voiceDetectCommand(on: Boolean) = encode(ID_VOICE_DETECT, byteArrayOf(if (on) 1 else 0))
    fun voiceDurationCommand(seconds: Int) = VOICE_SECONDS.indexOf(seconds).takeIf { it >= 0 }
        ?.let { encode(ID_VOICE_DURATION, byteArrayOf(it.toByte())) }
    fun eqCommand(preset: String) = encode(ID_EQUALIZER, byteArrayOf(EQ_PRESETS.indexOf(preset).coerceAtLeast(0).toByte()))
    /** Quick connect is inverted on the wire: 0 means on. */
    fun seamlessCommand(on: Boolean) = encode(ID_SEAMLESS, byteArrayOf(if (on) 0 else 1))

    /** Touch on or off. Re-sends the gesture bits last read so turning it back on restores them. */
    fun holdActionsFor(current: Int, left: Boolean, action: Int): Int? {
        if (action !in HOLD_ACTIONS) return null
        val other = if (left) current and 15 else current shr 4
        val paired = if (other == 3 && action != 3) 2 else other
        return when {
            action == 3 -> 0x33
            left -> (action shl 4) or paired
            else -> (paired shl 4) or action
        }
    }

    fun touchCommand(on: Boolean, s: State, hold: Boolean? = null): ByteArray {
        var g = listOf(s.tap, s.double, s.triple, hold ?: s.hold)
        if (hold == null && on && g.none { it }) g = listOf(true, true, true, true)
        val p = ByteArray(7)
        p[0] = if (on) 1 else 0
        g.forEachIndexed { i, v -> p[1 + i] = if (v) 1 else 0 }
        p[5] = if (s.doubleCall) 1 else 0
        p[6] = if (s.holdCall) 1 else 0
        return encode(ID_LOCK_TOUCHPAD, p)
    }

    /** Everything the earbuds report. -1 or null means not reported yet. */
    class State {
        var revision = -1
        var battL = -1; var battR = -1; var battCase = -1
        var batteryAt = 0L
        var caseLive = false
        var lidOpen = false
        fun placement(value: Int) {
            val l = value shr 4
            val r = value and 15
            placeL = place(l); placeR = place(r)
            lidOpen = l != 4 && r != 4 && (l == 3 || r == 3)
        }
        fun batteryAge(now: Long) = (now - batteryAt).takeIf { batteryAt != 0L && it in 0 until 600_000 }
        var placeL = "unknown"; var placeR = "unknown"
        var chargeL = false; var chargeR = false; var chargeCase = false
        var noise = "unknown"
        var eq = "unknown"
        var spatial: Boolean? = null
        var touchOn: Boolean? = null
        var seamless: Boolean? = null
        var holdActions: Int? = null
        var edgeVolume: Boolean? = null
        var ambientLevel: Int? = null
        var extraHighAmbient = false
        var oneEarNoise: Boolean? = null
        var voiceDetect: Boolean? = null
        var voiceSeconds: Int? = null
        var tap = false; var double = false; var triple = false; var hold = false
        var doubleCall = false; var holdCall = false
        var muteL = false; var muteR = false
        var findEnded = false

        val wearing get() = (if (placeL == "wearing") 1 else 0) + (if (placeR == "wearing") 1 else 0)
        val ear get() = when (wearing) { 2 -> "both"; 1 -> "one"; else -> "none" }

        fun copy(): State = State().also {
            it.batteryAt = batteryAt; it.caseLive = caseLive; it.lidOpen = lidOpen
            it.revision = revision; it.battL = battL; it.battR = battR; it.battCase = battCase
            it.placeL = placeL; it.placeR = placeR; it.chargeL = chargeL; it.chargeR = chargeR; it.chargeCase = chargeCase
            it.noise = noise; it.eq = eq; it.spatial = spatial; it.touchOn = touchOn; it.seamless = seamless
            it.holdActions = holdActions; it.edgeVolume = edgeVolume
            it.ambientLevel = ambientLevel; it.extraHighAmbient = extraHighAmbient; it.oneEarNoise = oneEarNoise
            it.voiceDetect = voiceDetect; it.voiceSeconds = voiceSeconds
            it.tap = tap; it.double = double; it.triple = triple; it.hold = hold; it.doubleCall = doubleCall; it.holdCall = holdCall
            it.muteL = muteL; it.muteR = muteR
        }
    }

    private fun place(n: Int) = when (n) { 0 -> "disconnected"; 1 -> "wearing"; 2 -> "idle"; 3, 4 -> "case"; else -> "unknown" }
    private fun battery(v: Int) = if (v in 1..100) v else -1

    /** Applies one incoming message to the state. Returns true when something changed. */
    fun apply(m: Msg, s: State, now: Long = 0): Boolean {
        val p = m.payload
        val before = snapshot(s)
        when (m.id) {
            ID_EXTENDED_STATUS -> if (p.size > 12) {
                s.revision = u(p, 0)
                s.battL = battery(u(p, 2)); s.battR = battery(u(p, 3))
                s.placement(u(p, 6))
                battery(u(p, 7)).let { s.caseLive = it >= 0; if (s.caseLive) s.battCase = it }
                if (s.placeL != "case") s.chargeL = false
                if (s.placeR != "case") s.chargeR = false
                if (!s.caseLive) s.chargeCase = false
                s.eq = EQ_PRESETS.getOrNull(u(p, 9)) ?: if (u(p, 9) == 6) "custom" else "unknown"
                val t = u(p, 10)
                s.touchOn = t and 0x80 != 0
                s.tap = t and 0x08 != 0; s.double = t and 0x04 != 0; s.triple = t and 0x02 != 0; s.hold = t and 0x01 != 0
                s.doubleCall = t and 0x10 != 0; s.holdCall = t and 0x20 != 0
                s.noise = NOISE_MODES.getOrNull(u(p, 12)) ?: "unknown"
                m.holdActions?.let { s.holdActions = it }
                m.edgeVolume?.let { s.edgeVolume = it == 1 }
                m.extraHighAmbient?.let {
                    s.extraHighAmbient = it
                    if (!it && s.ambientLevel == 3) s.ambientLevel = null
                }
                m.ambientLevel?.let { s.ambientLevel = it }
                m.oneEarNoise?.let { s.oneEarNoise = it == 1 }
                if (m.reportsVoiceDetect) {
                    if (u(p, 26) in 0..1) s.voiceDetect = u(p, 26) == 1
                    VOICE_SECONDS.getOrNull(u(p, 27))?.let { s.voiceSeconds = it }
                }
                if (p.size > 19) s.seamless = u(p, 19) == 0
                if (p.size > 35 && s.revision >= 1) s.spatial = u(p, 35) == 1
            }
            ID_STATUS -> if (p.size > 6) {
                s.battL = battery(u(p, 1)); s.battR = battery(u(p, 2))
                s.placement(u(p, 5))
                battery(u(p, 6)).let { s.caseLive = it >= 0; if (s.caseLive) s.battCase = it }
                if (p.size > 7) {
                    val c = u(p, 7)
                    s.chargeL = c and 0x10 != 0; s.chargeR = c and 0x04 != 0; s.chargeCase = s.caseLive && c and 0x01 != 0
                    // A bud only charges in the case, whatever its placement says.
                    if (s.chargeL) s.placeL = "case"
                    if (s.chargeR) s.placeR = "case"
                } else {
                    if (s.placeL != "case") s.chargeL = false
                    if (s.placeR != "case") s.chargeR = false
                    if (!s.caseLive) s.chargeCase = false
                }
            }
            ID_NOISE_UPDATE -> if (p.isNotEmpty()) s.noise = NOISE_MODES.getOrNull(u(p, 0)) ?: "unknown"
            ID_MUTE_UPDATED -> if (p.size >= 2) { s.muteL = u(p, 0) != 0; s.muteR = u(p, 1) != 0 }
            ID_FIND_STOP -> s.findEnded = true
            ID_ACK -> if (p.size >= 2) {
                val v = u(p, 1)
                when (u(p, 0)) {
                    ID_NOISE -> NOISE_MODES.getOrNull(v)?.let { s.noise = it }
                    ID_SPATIAL -> s.spatial = v == 1
                    ID_SEAMLESS -> if (v in 0..1) s.seamless = v == 0
                    ID_LOCK_TOUCHPAD -> if (v in 0..1) s.touchOn = v == 1
                    ID_EQUALIZER -> s.eq = EQ_PRESETS.getOrNull(v) ?: if (v == 6) "custom" else "unknown"
                    ID_HOLD_ACTIONS -> if (m.verified && s.holdActions != null && p.size >= 3 && v <= 15 && u(p, 2) <= 15)
                        s.holdActions = (v shl 4) or u(p, 2)
                    ID_EDGE_VOLUME -> if (m.verified && s.edgeVolume != null && v in 0..1) s.edgeVolume = v == 1
                    ID_AMBIENT_LEVEL -> if (m.verified && s.ambientLevel != null && v <= (if (s.extraHighAmbient) 3 else 2)) s.ambientLevel = v
                    ID_ONE_EAR_NOISE -> if (m.verified && s.oneEarNoise != null && v in 0..1) s.oneEarNoise = v == 1
                    ID_VOICE_DETECT -> if (m.verified && s.voiceDetect != null && v in 0..1) s.voiceDetect = v == 1
                    ID_VOICE_DURATION -> if (m.verified && s.voiceSeconds != null) VOICE_SECONDS.getOrNull(v)?.let { s.voiceSeconds = it }
                    ID_MUTE -> if (p.size >= 3) { s.muteL = v != 0; s.muteR = u(p, 2) != 0 }
                }
            }
        }
        if (m.reportsPlacement && m.verified) {
            s.batteryAt = if (s.battL >= 0 || s.battR >= 0 || s.caseLive) now else 0L
        }
        return snapshot(s) != before
    }

    private fun snapshot(s: State) = listOf(s.battL, s.battR, s.battCase, s.caseLive, s.placeL, s.placeR, s.chargeL, s.chargeR, s.chargeCase,
        s.noise, s.eq, s.spatial, s.touchOn, s.seamless, s.holdActions, s.edgeVolume, s.ambientLevel, s.extraHighAmbient, s.oneEarNoise, s.voiceDetect, s.voiceSeconds, s.muteL, s.muteR, s.findEnded)

    private val OUT_OF_EAR = setOf("idle", "case")

    fun findRefusal(s: State): String? = when {
        s.wearing != 0 -> "Take both Buds out of your ears"
        s.placeL !in OUT_OF_EAR || s.placeR !in OUT_OF_EAR -> "Couldn’t confirm both Buds are out of your ears"
        s.placeL != "idle" && s.placeR != "idle" -> "Take at least one bud out of the case"
        else -> null
    }
}
