package com.earhop.logger

import android.content.Context

/** A user choice that stays the same when Automatic detects a different pair. */
data class EarbudSelection(val choice: String, val stamp: Long) {
    fun encode() = "$choice,$stamp"
    fun newerThan(other: EarbudSelection?) = other == null ||
        stamp > other.stamp || (stamp == other.stamp && choice > other.choice)

    companion object {
        const val KIND = "earbuds-selection"
        private const val PREF = "sharedEarbuds"
        private val choices = setOf("auto", "airpods", "buds")

        fun decode(text: String, now: Long): EarbudSelection? {
            val parts = text.split(',', limit = 3)
            if (parts.size != 2 || parts[0] !in choices) return null
            val stamp = parts[1].toLongOrNull()?.takeIf { it in 1..now + 60_000 } ?: return null
            return EarbudSelection(parts[0], stamp)
        }

        private fun prefs(ctx: Context) = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)

        fun read(ctx: Context): EarbudSelection? =
            prefs(ctx).getString(PREF, null)?.let { decode(it, Long.MAX_VALUE / 2) }

        @Synchronized fun choose(ctx: Context, choice: String) {
            val current = read(ctx)
            if (choice !in choices || current?.choice == choice) return
            val stamp = maxOf(System.currentTimeMillis(), (current?.stamp ?: 0L) + 1)
            prefs(ctx).edit().putString(PREF, EarbudSelection(choice, stamp).encode()).apply()
        }

        @Synchronized fun receive(ctx: Context, selection: EarbudSelection): Boolean {
            if (!selection.newerThan(read(ctx))) return false
            prefs(ctx).edit().putString(PREF, selection.encode()).apply()
            return true
        }
    }
}

/** Which earbud profile is active. One pair is active at a time, each with its own name filter. */
object Earbuds {
    private fun p(ctx: Context) = ctx.getSharedPreferences("earhop", Context.MODE_PRIVATE)

    fun isBuds(ctx: Context) = p(ctx).getString("earbuds", "airpods") == "buds"

    fun filter(ctx: Context): String =
        if (isBuds(ctx)) p(ctx).getString("filterBuds", "Buds2 Pro") ?: "Buds2 Pro"
        else p(ctx).getString("filter", "AirPods") ?: "AirPods"

    /** Short name used in buttons and rows. */
    fun short(ctx: Context) = if (isBuds(ctx)) "Buds" else "AirPods"

    fun label(ctx: Context) = if (isBuds(ctx)) "Galaxy Buds2 Pro" else "AirPods"

    /** The name filter of the pair that is not active, for trying it when the active one does not connect. */
    fun otherFilter(ctx: Context): String =
        if (isBuds(ctx)) p(ctx).getString("filter", "AirPods") ?: "AirPods"
        else p(ctx).getString("filterBuds", "Buds2 Pro") ?: "Buds2 Pro"

    fun automatic(ctx: Context) = p(ctx).getString("earbudsMode", "auto") == "auto"
    fun choice(ctx: Context) = EarbudSelection.read(ctx)?.choice ?: p(ctx).getString("earbudsMode", "auto") ?: "auto"
    fun fixedProfile(ctx: Context): String? = if (automatic(ctx)) null else if (isBuds(ctx)) "buds" else "airpods"

    /**
     * Which pair to use, starting from the current one (same rule as AutoPair on the Mac). Only positive readings count
     * ("in your ears"); a missing or unclear reading never counts as "out" (that flipped the Mac between both pairs
     * every 2 to 4 s, pausing and resuming, 2026-12-01).
     * 1. The other pair is in your ears and the current one is not: the other pair. 2. The current pair is worn or
     * connected here: keep it. 3. The pair the device holding earbuds uses. 4. The other pair is connected here and
     * not known to be out of your ears (picking it while out, as the Buds moved between devices, switched the pair and
     * back, 2026-12-01). 5. Nobody holds earbuds and the AirPods are in your ears: the AirPods.
     * AirPods seen in ears only by their own reading count when connected here or nobody holds earbuds.
     * true is the Buds, false the AirPods, null keeps the current pair.
     */
    fun autoPick(currentBuds: Boolean, budsHere: Boolean, airpodsHere: Boolean, holderProf: String?, budsWorn: Boolean = false,
                 airpodsWorn: Boolean = false, holderWorn: Boolean = false, nobodyHolds: Boolean = true,
                 budsOut: Boolean = false, airpodsOut: Boolean = false): Boolean? {
        fun here(b: Boolean) = if (b) budsHere else airpodsHere
        fun worn(b: Boolean) = (if (b) budsWorn else airpodsWorn && (airpodsHere || nobodyHolds)) ||
            (holderProf == (if (b) "buds" else "airpods") && holderWorn)
        fun out(b: Boolean) = if (b) budsOut else airpodsOut
        val cur = currentBuds; val other = !currentBuds
        return when {
            worn(other) && !worn(cur) -> other
            worn(cur) || (here(cur) && !out(cur)) -> cur
            holderProf == "buds" || holderProf == "airpods" -> holderProf == "buds"
            here(other) && !out(other) -> other
            else -> null
        }
    }
}
