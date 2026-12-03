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
    const val CYCLE = 0x1A           // modes press and hold cycles through: bit 0 off, 1 cancellation, 2 transparency, 3 adaptive
    const val ONE_BUD = 0x1B         // noise cancellation with one AirPod in: 1 on, 2 off
    const val PERSONAL_VOLUME = 0x26 // 1 on, 2 off
    const val CONVERSATION = 0x28    // Conversation Awareness: 1 on, 2 off
    const val ADAPTIVE_LEVEL = 0x2E  // Adaptive Audio level, 0 to 100
    const val ALLOW_OFF = 0x34       // "Allow Off" in noise control: 1 on, 2 off. Without it the AirPods refuse Off.

    val modes = listOf("off", "anc", "transparency", "adaptive")
    fun modeValue(mode: String): Int = modes.indexOf(mode).let { if (it < 0) 0 else it + 1 }
    fun modeName(v: Int): String? = modes.getOrNull(v - 1)

    fun control(id: Int, value: Int): ByteArray =
        byteArrayOf(4, 0, 4, 0, 9, 0, id.toByte(), value.toByte(), 0, 0, 0)

    /**
     * The noise mode to show. The AirPods confirm a change about a second late, so with quick taps an old confirmation
     * arrives after a newer choice; for 2.5 s after the user picked a mode that choice is shown, then the reported one.
     */
    fun shownNoise(reported: Int?, chosen: Int?, chosenAt: Long, now: Long): String? =
        (if (chosen != null && now - chosenAt < 2500) chosen else reported)?.let { modeName(it) }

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
                       val chargingLeft: Boolean = false, val chargingRight: Boolean = false, val chargingCase: Boolean = false)

    sealed class Msg {
        data class Ear(val primary: Int, val secondary: Int) : Msg() {
            val count get() = (if (primary == 0) 1 else 0) + (if (secondary == 0) 1 else 0)
            val ear get() = when (count) { 2 -> "both"; 1 -> "one"; else -> "none" }
            val canLocate: Boolean get() =
                primary in 1..2 && secondary in 1..2 && (primary == 1 || secondary == 1)
        }
        data class Power(val battery: Battery) : Msg()
        data class Setting(val id: Int, val value: Int) : Msg()
    }

    fun parse(b: ByteArray, n: Int): Msg? {
        if (n < 7 || b[0] != 4.toByte() || b[1] != 0.toByte() || b[2] != 4.toByte() || b[3] != 0.toByte()) return null
        fun u(i: Int) = b[i].toInt() and 0xFF
        val op = u(4) or (u(5) shl 8)
        return when (op) {
            0x06 -> if (n >= 8) Msg.Ear(u(6), u(7)) else null
            0x09 -> if (n >= 8) Msg.Setting(u(6), u(7)) else null
            0x04 -> {
                val count = u(6)
                if (count == 0 || n < 7 + count * 5) return null
                var bat = Battery()
                for (k in 0 until count) {
                    val o = 7 + k * 5
                    val part = u(o); val level = u(o + 2); val status = u(o + 3)
                    if (status == 4 || level > 100) continue // disconnected part
                    val ch = status == 1
                    bat = when (part) {
                        4 -> bat.copy(left = level, chargingLeft = ch)
                        2 -> bat.copy(right = level, chargingRight = ch)
                        8 -> bat.copy(case = level, chargingCase = ch)
                        else -> bat
                    }
                }
                Msg.Power(bat)
            }
            else -> null
        }
    }
}
