package com.earhop.logger

import kotlin.math.abs

internal data class CaseBattery(val level: Int, val measuredAt: Long, val exact: Boolean) {
    fun newerThan(old: CaseBattery?): Boolean {
        if (old == null) return true
        if (exact != old.exact && abs(measuredAt - old.measuredAt) <= 120_000) return exact
        return measuredAt > old.measuredAt
    }

    fun encode() = "$level,$measuredAt,${if (exact) 1 else 0}"

    companion object {
        fun decode(value: String, now: Long): CaseBattery? {
            val fields = value.split(',')
            if (fields.size != 3) return null
            val level = fields[0].toIntOrNull()?.takeIf { it in 0..100 } ?: return null
            val at = fields[1].toLongOrNull()?.takeIf { it in 1..(now + 60_000) } ?: return null
            if (fields[2] != "0" && fields[2] != "1") return null
            return CaseBattery(level, at, fields[2] == "1")
        }
    }
}
