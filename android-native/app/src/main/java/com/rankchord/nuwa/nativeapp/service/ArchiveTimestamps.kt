package com.rankchord.nuwa.nativeapp.service

import org.json.JSONObject
import java.text.ParsePosition
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone

/**
 * Owned by one synchronous archive traversal. No formatter crosses a job or a thread.
 * Duplicate message/record times are common, but an export with unique dates must stay bounded.
 */
internal class ArchiveTimestamps {
    private val parsed = LinkedHashMap<String, Long>(128)
    private val formats = arrayOf(
        "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
        "yyyy-MM-dd'T'HH:mm:ss'Z'",
        "yyyy-MM-dd'T'HH:mm:ss.SSSXXX",
        "yyyy-MM-dd'T'HH:mm:ssXXX",
        "yyyy-MM-dd HH:mm:ss",
    )
    private val readers = arrayOfNulls<SimpleDateFormat>(formats.size)
    private val utc = TimeZone.getTimeZone("UTC")

    fun parse(raw: Any?): Long? {
        if (raw == null || raw == JSONObject.NULL) return null
        if (raw is Number) return epoch(raw.toDouble())
        val value = raw.toString().trim()
        if (value.isEmpty() || value.length > 128) return null
        parsed[value]?.let { return it }
        value.toDoubleOrNull()?.let { return epoch(it) }
        for (index in formats.indices) {
            val reader = readers[index] ?: SimpleDateFormat(formats[index], Locale.US).also { readers[index] = it }
            // Reset between inputs even on platforms whose parser adopts the supplied time zone.
            reader.timeZone = utc
            val position = ParsePosition(0)
            val time = runCatching { reader.parse(value, position)?.time }.getOrNull() ?: continue
            if (position.index != value.length) continue
            if (parsed.size >= 128) parsed.clear()
            parsed[value] = time
            return time
        }
        return null
    }

    private fun epoch(value: Double) = if (value > 1e12) value.toLong() else (value * 1000.0).toLong()
}
