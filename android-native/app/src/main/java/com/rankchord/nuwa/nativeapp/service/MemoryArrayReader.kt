package com.rankchord.nuwa.nativeapp.service

import org.json.JSONArray

/** Find a single array of records in a model reply, ignoring prose brackets and nested keywords. */
internal object MemoryArrayReader {
    fun find(text: String): JSONArray? {
        if (text.length > 512 * 1024) return null
        var candidate: JSONArray? = null
        var depth = 0
        var start = 0
        var quoted = false
        var escaped = false
        for ((index, c) in text.withIndex()) {
            if (depth == 0) {
                if (c == '[') {
                    start = index
                    depth = 1
                }
                continue
            }
            if (quoted) {
                if (escaped) escaped = false
                else if (c == '\\') escaped = true
                else if (c == '"') quoted = false
                continue
            }
            when (c) {
                '"' -> quoted = true
                '[' -> if (++depth > 32) return null
                ']' -> if (--depth == 0) {
                    val raw = text.substring(start, index + 1)
                    if (raw.drop(1).trimStart().firstOrNull() != '{') continue
                    val array = try { JSONArray(raw) } catch (_: org.json.JSONException) { continue }
                    if ((0 until array.length()).none { array.optJSONObject(it)?.opt("content") is String }) continue
                    if (candidate != null) return null
                    candidate = array
                }
            }
        }
        return candidate.takeIf { depth == 0 }
    }
}
