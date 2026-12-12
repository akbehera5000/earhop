package com.earhop.logger

internal object AudioMove {
    fun parse(value: String): List<String>? {
        val fields = value.split('|')
        return fields.takeIf { it.size == 3 && it[0] == "offer" &&
            it[1] in setOf("airpods", "buds") &&
            runCatching { java.util.UUID.fromString(it[2]).toString().equals(it[2], true) }.getOrDefault(false) }
    }
}
