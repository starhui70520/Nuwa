package com.rankchord.nuwa.nativeapp.model

import androidx.compose.runtime.Immutable
import org.json.JSONObject

/** Optional original is deliberately absent in shared archives. Never put it on the wire. */
@Immutable
data class ReplyEdit(val editedAt: Long, val original: String?) {
    fun archive(privateBackup: Boolean): JSONObject = JSONObject().apply {
        put("edited_at", editedAt)
        if (privateBackup && original != null) put("original", original)
    }

    companion object {
        const val LIMIT = 32_768
        const val ARCHIVE_KEY = "nuwa_reply_edit"

        fun parse(raw: JSONObject?): ReplyEdit? {
            if (raw == null) return null
            val whenEdited = when (val value = raw.opt("edited_at")) {
                is Long -> value
                is Int -> value.toLong()
                else -> return null
            }
            if (whenEdited !in 1L..253402300799999L) return null
            val original = (raw.opt("original") as? String)?.takeIf(::validText)
            return ReplyEdit(whenEdited, original)
        }

        fun validText(s: String): Boolean = s.length <= LIMIT && s.isNotBlank() && '\u0000' !in s
    }
}
