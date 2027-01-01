package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FixedMemory
import org.json.JSONObject

/**
 * Optional extraction format only. Store editable, self-contained sentences, never an
 * executable template, an opaque matrix or a partial table with shifted row indices.
 */
internal object FixedRuleGrid {
    private const val SLOT = "{值}"

    private fun part(raw: Any?, max: Int): String {
        val s = (raw as String).trim()
        require(s.length in 1..max && s.none { it.isISOControl() || it == '\u2028' || it == '\u2029' })
        return s
    }

    fun expand(answer: JSONObject, common: String, attachmentCount: Int): String {
        if (!answer.has("keys") && !answer.has("columns")) return common
        val keys = answer.getJSONArray("keys")
        val columns = answer.getJSONArray("columns")
        require(keys.length() in 2..32 && columns.length() in 1..FixedMemory.MAX_SOURCES)
        val labels = List(keys.length()) { i ->
            part(keys.get(i), 64).also { require('[' !in it && ']' !in it && SLOT !in it) }
        }
        require(labels.distinctBy { FixedRuleFocus.normalize(it).lowercase() }.size == labels.size)
        require(labels != listOf("编号甲", "编号乙"))
        val covered = hashSetOf<Int>()
        val fields = List(columns.length()) { index ->
            val column = columns.getJSONObject(index)
            val source = column.get("source")
            require(source is Int && source in 1..attachmentCount)
            covered.add(source)
            val pattern = part(column.get("pattern"), 160)
            require(pattern.indexOf(SLOT) >= 0 && pattern.indexOf(SLOT) == pattern.lastIndexOf(SLOT))
            require(pattern.removeSuffix("。") != SLOT)
            val values = column.getJSONArray("values")
            require(values.length() == labels.size)
            pattern to values
        }
        // Equal row counts alone cannot tell whether the model silently dropped
        // an entire document. Never replace originals with a partial extraction.
        require(covered.size == attachmentCount)
        return buildString {
            append(common)
            for ((row, label) in labels.withIndex()) {
                if (isNotEmpty()) append('\n')
                append('[').append(label).append("] ")
                for ((i, field) in fields.withIndex()) {
                    if (i != 0) append('；')
                    val value = part(field.second.get(row), 256)
                    require(SLOT !in value)
                    append(field.first.trimEnd('。', '；', ';').replace(SLOT, value))
                    require(length < FixedMemory.MAX_TEXT)
                }
                append('。')
            }
        }
    }
}
