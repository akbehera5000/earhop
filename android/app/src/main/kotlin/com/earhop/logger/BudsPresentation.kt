package com.earhop.logger

/** The owner's illustration state. Routing continues to use the ordinary status packet. */
internal data class BudsPresentation(val left: String, val right: String, val playing: Boolean) {
    fun forPeer(ear: String, playing: Boolean): BudsPresentation {
        val count = listOf(left, right).count { it == "wearing" }
        val expected = when (ear) { "both" -> 2; "one" -> 1; "none" -> 0; else -> -1 }
        val live = playing && this.playing
        if (count != expected || ear == "none" && (left == "unknown" || right == "unknown")) return fallback(ear, live)
        return copy(playing = live)
    }

    fun encode(profile: String): String = "$profile,$left,$right,${if (playing) 1 else 0}"

    companion object {
        const val KIND = "earbuds-picture"
        const val MAX_AGE_MS = 16_000L
        private val places = setOf("wearing", "idle", "case", "unknown")

        // Android manufacturer data omits the two company ID bytes in the Mac capture.
        fun openLid(model: Int, md: ByteArray): Boolean =
            model == 0x2024 && md.size > 8 && md[7].toInt() and 15 <= 10 &&
                md[8].toInt() and 8 == 0 && BeaconPick.inCase(md[5].toInt() and 255).isNotEmpty()

        fun fallback(ear: String, playing: Boolean): BudsPresentation {
            val place = when (ear) { "both" -> "wearing"; "none" -> "idle"; else -> "unknown" }
            return BudsPresentation(place, place, playing)
        }

        fun local(ear: String, playing: Boolean, left: String?, right: String?,
                  worn: BeaconPick.Side?, inCase: Set<BeaconPick.Side>): BudsPresentation {
            val fallback = fallback(ear, playing)
            fun place(reported: String?, side: BeaconPick.Side, otherwise: String): String = when {
                reported != null && reported != "unknown" && reported in places -> reported
                side in inCase -> "case"
                ear == "one" && worn != null -> if (worn == side) "wearing" else "idle"
                else -> otherwise
            }
            return BudsPresentation(place(left, BeaconPick.Side.LEFT, fallback.left),
                place(right, BeaconPick.Side.RIGHT, fallback.right), playing)
        }

        fun decode(text: String): Pair<String, BudsPresentation>? {
            val f = text.split(",")
            if (f.size != 4 || f[0] !in setOf("airpods", "buds") || f[1] !in places || f[2] !in places ||
                f[3] !in setOf("0", "1")) return null
            return f[0] to BudsPresentation(f[1], f[2], f[3] == "1")
        }
    }
}

internal data class PeerBudsPresentation(val device: String, val profile: String, val stamp: Long, val picture: BudsPresentation)
