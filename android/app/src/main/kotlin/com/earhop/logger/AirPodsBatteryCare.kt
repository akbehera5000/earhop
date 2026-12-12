package com.earhop.logger

internal class AirPodsBatteryCare {
    data class Sample(val level: Int, val at: Long, val charging: Boolean)
    data class Estimate(val minutes: Int, val charging: Boolean)
    private val anchors = arrayOfNulls<Sample>(3)
    private val recent = arrayOfNulls<Sample>(3)
    private val chargingParts = mutableSetOf<Int>()
    private var docked: Int? = null
    private var reminderAt = 0L

    fun clearSession() {
        anchors.fill(null)
        recent.fill(null)
        chargingParts.clear()
        docked = null
        reminderAt = 0
    }

    fun observe(part: Int, sample: Sample?, listening: Boolean, previousRate: Float?): Float? {
        if (sample == null) {
            anchors[part] = null
            return null
        }
        if (!sample.charging && (!listening || part == 2)) {
            anchors[part] = null
            return null
        }
        val before = anchors[part]
        if (before == null || before.charging != sample.charging ||
            sample.at - before.at !in 0L..3_600_000L ||
            (sample.level - before.level) * (if (sample.charging) 1 else -1) < 0) {
            anchors[part] = sample
            return null
        }
        val delta = kotlin.math.abs(sample.level - before.level)
        val elapsed = sample.at - before.at
        if (delta < 3 || elapsed < 60_000) return null
        anchors[part] = sample
        val rate = elapsed / (60_000f * delta)
        if (rate !in 0.05f..20f) return null
        return previousRate?.let { it * 0.75f + rate * 0.25f } ?: rate
    }

    fun estimate(sample: Sample?, rate: Float?, target: Int): Estimate? {
        if (sample == null || rate == null) return null
        val remaining = (if (sample.charging) target - sample.level else sample.level).coerceAtLeast(0)
        if (remaining == 0) return null
        // Round to minutes of five to avoid implying precision from a short sample.
        return Estimate((kotlin.math.ceil(remaining * rate / 5f).toInt() * 5).coerceIn(5, 1440), sample.charging)
    }

    fun reachedTarget(samples: List<Sample?>, now: Long, target: Int): Boolean {
        for ((part, sample) in samples.withIndex()) {
            if (sample == null) continue
            val previous = recent[part]
            if (sample == previous) continue
            if (sample.charging && sample.level < target) chargingParts.add(part)
            if (!sample.charging && sample.level < target) chargingParts.remove(part)
            recent[part] = sample
        }
        chargingParts.removeAll { part -> recent[part]?.let { now - it.at > 300_000 } != false }
        if (chargingParts.isEmpty() || chargingParts.any { (recent[it]?.level ?: -1) < target }) return false
        chargingParts.clear()
        return true
    }

    fun remindCase(newDocked: Int?, case: CaseBattery?, now: Long): Boolean {
        if (newDocked == null) return false
        val previous = docked
        docked = newDocked
        if (previous == null || newDocked <= previous || case == null || case.level > 20 || now - case.measuredAt !in 0L..300_000L ||
            reminderAt != 0L && now - reminderAt < 30 * 60_000L) return false
        reminderAt = now
        return true
    }
}
