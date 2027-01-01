package com.rankchord.nuwa.nativeapp.model

import org.json.JSONArray
import org.json.JSONObject

/** Private session and local backup format. No remote file handles, paths or credentials. */
internal object FixedMemoryJson {
    private const val MAX_DATE = 253402300799999L
    private fun id(value: Any?): String? = (value as? String)?.takeIf {
        it.isNotBlank() && it.length <= FixedMemory.MAX_ID && it.none(Char::isISOControl)
    }

    fun timestamp(value: Any?): Long? = (value as? Number)?.toLong()?.takeIf { it in 1..MAX_DATE }

    private fun ids(obj: JSONObject, key: String): List<String>? {
        if (!obj.has(key)) return emptyList()
        val values = obj.optJSONArray(key) ?: return null
        if (values.length() > FixedMemory.MAX_SOURCES) return null
        val result = (0 until values.length()).map { id(values.opt(it)) ?: return null }
        return result.takeIf { it.distinct().size == it.size }
    }

    private fun read(row: JSONObject, remap: Map<String, String>?): FixedMemory? {
        val kind = row.opt("kind") as? String ?: return null
        val text = row.opt("text") as? String ?: return null
        val enabled = row.opt("enabled") as? Boolean ?: return null
        if (text.length > FixedMemory.MAX_TEXT || '\u0000' in text ||
            (text.isBlank() && (text.isNotEmpty() || kind != FixedMemory.RULE || enabled))) return null
        val owners = ids(row, "sourceMessageIds") ?: return null
        return FixedMemory(
            id = id(row.opt("id")) ?: return null,
            kind = kind, text = text,
            sourceMessageIds = if (remap == null) owners else owners.map { remap[it] ?: return null },
            sourceFileIds = ids(row, "sourceFileIds") ?: return null,
            sourceSpanId = if (row.isNull("sourceSpanId")) null else id(row.opt("sourceSpanId")) ?: return null,
            enabled = enabled,
            edited = row.opt("edited") as? Boolean ?: return null,
            updatedAt = timestamp(row.opt("updatedAt")) ?: return null,
        )
    }

    /** Treat the collection as a snapshot. A malformed replacement must not silently clear existing pins. */
    fun decode(
        rows: JSONArray, messages: List<ChatMessage>, remap: Map<String, String>? = null,
    ): List<FixedMemory>? {
        if (rows.length() == 0) return emptyList()
        if (rows.length() > FixedMemory.MAX_ITEMS + FixedMemory.MAX_REMOVED) return null
        val notes = (0 until rows.length()).map { i ->
            val row = rows.optJSONObject(i) ?: return null
            read(row, remap) ?: return null
        }
        if (!FixedMemory.accepts(notes) || notes.distinctBy { it.id }.size != notes.size) return null
        val index = messages.associateBy { it.id }
        return notes.takeIf { items -> items.all { it.validSource(index) } }
    }

    fun archive(items: List<FixedMemory>, numbers: Map<String, Int>): JSONArray = JSONArray().apply {
        for (item in items) {
            val owners = item.sourceMessageIds.map { requireNotNull(numbers[it]).toString() }
            put(JSONObject().apply {
                put("id", item.id)
                put("kind", item.kind)
                put("text", item.text)
                put("sourceMessageIds", JSONArray(owners))
                put("sourceFileIds", JSONArray(item.sourceFileIds))
                item.sourceSpanId?.let { put("sourceSpanId", it) }
                put("enabled", item.enabled)
                put("edited", item.edited)
                put("updatedAt", item.updatedAt)
            })
        }
    }
}
