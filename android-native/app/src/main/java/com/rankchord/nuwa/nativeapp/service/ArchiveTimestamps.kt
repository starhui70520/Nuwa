package com.rankchord.nuwa.nativeapp.service

import java.time.DateTimeException
import java.time.LocalDateTime
import java.time.OffsetDateTime
import java.time.ZoneOffset
import org.json.JSONObject

/** A bounded, per-traversal cache. Fractional digits represent fractions of a second. */
internal class ArchiveTimestamps {
    private val parsed = LinkedHashMap<String, Long>(128)

    fun parse(raw: Any?): Long? {
        if (raw == null || raw == JSONObject.NULL) return null
        if (raw is Number) return epoch(raw.toDouble())
        val value = raw.toString().trim()
        if (value.isEmpty() || value.length > 128) return null
        parsed[value]?.let { return it }
        value.toDoubleOrNull()?.let { return epoch(it) }
        val time = try {
            val iso = value.replace(' ', 'T')
            if (value.getOrNull(10) == ' ' && iso.length == 19) {
                LocalDateTime.parse(iso).toInstant(ZoneOffset.UTC)
            } else {
                OffsetDateTime.parse(iso).toInstant()
            }.toEpochMilli()
        } catch (_: DateTimeException) {
            return null
        } catch (_: ArithmeticException) {
            return null
        }
        if (parsed.size >= 128) parsed.clear()
        parsed[value] = time
        return time
    }

    private fun epoch(value: Double): Long? = when {
        !value.isFinite() -> null
        kotlin.math.abs(value) >= 1e12 -> value.toLong()
        else -> (value * 1000.0).toLong()
    }
}
