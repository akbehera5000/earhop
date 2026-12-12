package com.earhop.logger

/**
 * AirPods control channel messages (L2CAP PSM 0x1001), pure so they are unit tested. Layout known from community
 * reverse engineering of Apple's accessory protocol (facts only, no code copied): every message starts 04 00 04 00,
 * then a two byte opcode (little endian).
 *
 *  * 0x0006 ear state: `<primary> <secondary>`, 0 in ear, 1 out, 2 in case.
 *  * 0x0004 battery: `<count>` then per part `<part> 01 <level> <status> 01`; part 2 right, 4 left, 8 case;
 *    status 1 charging, 2 not charging, 4 disconnected.
 *  * 0x0009 control setting, both ways: `<id> <value> 00 00 00`. The AirPods report every setting this way after the
 *    notifications request and whenever one changes, so the app only shows values they reported.
 */
object AacpProtocol {
    const val NOISE = 0x0D           // 1 off, 2 noise cancellation, 3 transparency, 4 adaptive
    const val PRESS_SPEED = 0x17
    const val HOLD_DURATION = 0x18
    const val CYCLE = 0x1A           // modes press and hold cycles through: bit 0 off, 1 cancellation, 2 transparency, 3 adaptive
    const val ONE_BUD = 0x1B         // noise cancellation with one AirPod in: 1 on, 2 off
    const val CHIME_VOLUME = 0x1F
    const val SWIPE_WAIT = 0x23
    const val VOLUME_SWIPE = 0x25
    const val PERSONAL_VOLUME = 0x26 // 1 on, 2 off
    const val CONVERSATION = 0x28    // Conversation Awareness: 1 on, 2 off
    const val ADAPTIVE_LEVEL = 0x2E  // Adaptive Audio level, 0 to 100
    const val ALLOW_OFF = 0x34       // "Allow Off" in noise control: 1 on, 2 off. Without it the AirPods refuse Off.
    internal val confirmedSettings = setOf(PERSONAL_VOLUME, ADAPTIVE_LEVEL, CYCLE, PRESS_SPEED, HOLD_DURATION,
        CHIME_VOLUME, SWIPE_WAIT, VOLUME_SWIPE, ALLOW_OFF)

    data class Equalizer(val custom: Boolean, val low: Int, val mid: Int, val high: Int) : Msg() {
        init { require(low in 0..100 && mid in 0..100 && high in 0..100) }
        fun packet(): ByteArray = byteArrayOf(4, 0, 4, 0, 0x63, 0, 5, 0, 1, if (custom) 2 else 1,
            low.toByte(), mid.toByte(), high.toByte())
    }

    val modes = listOf("off", "anc", "transparency", "adaptive")
    fun modeValue(mode: String): Int = modes.indexOf(mode).let { if (it < 0) 0 else it + 1 }
    fun modeName(v: Int): String? = modes.getOrNull(v - 1)
    val adaptiveLevels = listOf(0, 50, 100)
    fun adaptiveLevelIndex(value: Int): Int =
        adaptiveLevels.indices.minByOrNull { kotlin.math.abs(adaptiveLevels[it] - value) } ?: 0

    fun canSetAdaptiveLevel(mode: String?, value: Int) = mode == "adaptive" && value in adaptiveLevels
    fun modeLabel(mode: String): String? = when (mode) {
        "off" -> "Off"
        "anc" -> "Noise Cancellation"
        "transparency" -> "Transparency"
        "adaptive" -> "Adaptive"
        else -> null
    }
    fun switchValue(value: Int?): Boolean? = when (value) { 1 -> true; 2 -> false; else -> null }

    fun control(id: Int, value: Int): ByteArray =
        byteArrayOf(4, 0, 4, 0, 9, 0, id.toByte(), value.toByte(), 0, 0, 0)

    /** The settings to send for a noise mode: Off first allows Off when the AirPods did not report it allowed. */
    fun noiseSettings(mode: String, allowOff: Int?): List<Pair<Int, Int>> {
        val v = modeValue(mode)
        if (v == 0) return emptyList()
        return (if (mode == "off" && allowOff != 1) listOf(ALLOW_OFF to 1) else emptyList()) + (NOISE to v)
    }

    /** Bits for the press and hold cycle. At least two modes must stay in it. */
    fun cycleBits(modes: Set<String>): Int = modes.fold(0) { b, m -> val i = this.modes.indexOf(m); if (i < 0) b else b or (1 shl i) }
    fun cycleModes(bits: Int): Set<String> = modes.filterIndexed { i, _ -> bits and (1 shl i) != 0 }.toSet()

    data class Battery(val left: Int = -1, val right: Int = -1, val case: Int = -1,
                       val chargingLeft: Boolean = false, val chargingRight: Boolean = false, val chargingCase: Boolean = false,
                       val leftAt: Long = 0, val rightAt: Long = 0, val caseAt: Long = 0) {
        fun withFreshCharging(now: Long): Battery {
            val left = chargingLeft && now - leftAt in 0L until 120_000L
            val right = chargingRight && now - rightAt in 0L until 120_000L
            val case = chargingCase && now - caseAt in 0L until 120_000L
            return if (left == chargingLeft && right == chargingRight && case == chargingCase) this
                else copy(chargingLeft = left, chargingRight = right, chargingCase = case)
        }
    }

    sealed class Msg {
        data class Ear(val primary: Int, val secondary: Int) : Msg() {
            val count get() = (if (primary == 0) 1 else 0) + (if (secondary == 0) 1 else 0)
            val valid get() = primary in 0..2 && secondary in 0..2
            val ear get() = if (!valid) "unknown" else when (count) { 2 -> "both"; 1 -> "one"; else -> "none" }
            val canLocate: Boolean get() =
                primary in 1..2 && secondary in 1..2 && (primary == 1 || secondary == 1)
        }
        data class Power(val battery: Battery, val parts: Int) : Msg() {
            fun merge(previous: Battery, now: Long): Battery = battery.copy(
                left = if (parts and 4 != 0) battery.left else previous.left,
                right = if (parts and 2 != 0) battery.right else previous.right,
                case = if (parts and 8 != 0) battery.case else previous.case,
                chargingLeft = if (parts and 4 != 0) battery.chargingLeft else previous.chargingLeft,
                chargingRight = if (parts and 2 != 0) battery.chargingRight else previous.chargingRight,
                chargingCase = if (parts and 8 != 0) battery.chargingCase else previous.chargingCase,
                leftAt = if (parts and 4 != 0) now else previous.leftAt,
                rightAt = if (parts and 2 != 0) now else previous.rightAt,
                caseAt = if (parts and 8 != 0) now else previous.caseAt,
            )
        }
        data class Setting(val id: Int, val value: Int) : Msg()
    }

    fun parse(b: ByteArray, n: Int): Msg? {
        if (n < 7 || b[0] != 4.toByte() || b[1] != 0.toByte() || b[2] != 4.toByte() || b[3] != 0.toByte()) return null
        fun u(i: Int) = b[i].toInt() and 0xFF
        val op = u(4) or (u(5) shl 8)
        return when (op) {
            0x63 -> if (n >= 13 && u(6) == 5 && u(7) == 0 && u(8) == 1 &&
                u(9) in 1..2 && (10..12).all { u(it) <= 100 }) Equalizer(u(9) == 2, u(10), u(11), u(12)) else null
            0x06 -> if (n >= 8) Msg.Ear(u(6), u(7)) else null
            0x09 -> if (n >= 8) Msg.Setting(u(6), u(7)) else null
            0x04 -> {
                val count = u(6)
                if (count == 0 || n < 7 + count * 5) return null
                var bat = Battery()
                var parts = 0
                for (k in 0 until count) {
                    val o = 7 + k * 5
                    val part = u(o); val level = u(o + 2); val status = u(o + 3)
                    if (part != 2 && part != 4 && part != 8) continue
                    if (status != 4 && level > 100) continue
                    parts = parts or part
                    val validLevel = if (status == 4) -1 else level
                    val ch = status == 1
                    bat = when (part) {
                        4 -> bat.copy(left = validLevel, chargingLeft = ch)
                        2 -> bat.copy(right = validLevel, chargingRight = ch)
                        else -> bat.copy(case = validLevel, chargingCase = ch)
                    }
                }
                if (parts == 0) null else Msg.Power(bat, parts)
            }
            else -> null
        }
    }
}
