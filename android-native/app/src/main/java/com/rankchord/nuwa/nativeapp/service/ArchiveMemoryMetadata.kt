package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import java.util.ArrayDeque
import org.json.JSONArray
import org.json.JSONObject

/** Optional v3 fields. Never persist a local message ID, remote handle or permission grant on the wire. */
internal object ArchiveMemoryMetadata {
    fun write(into: JSONObject, session: ChatSession, number: Map<String, Int>) {
        val items = JSONArray()
        for (span in session.compactions.orEmpty()) {
            val start = number[span.startMessageId] ?: continue
            val end = number[span.endMessageId] ?: continue
            if (span.summary.isBlank()) continue
            items.put(JSONObject().apply {
                put("id", span.id)
                put("startMessageId", start.toString())
                put("endMessageId", end.toString())
                put("title", span.title)
                put("summary", span.summary)
                span.keywords?.let { put("keywords", JSONArray(it)) }
                put("coveredRounds", span.coveredRounds)
                put("originalTokensEstimate", span.originalTokensEstimate)
                put("summaryTokensEstimate", span.summaryTokensEstimate)
                put("createdAt", span.createdAt)
                put("updatedAt", span.updatedAt)
                put("source", span.source.key)
                span.disabled?.let { put("disabled", it) }
                span.editedByUser?.let { put("editedByUser", it) }
            })
        }
        if (items.length() > 0) {
            into.put("nuwa_compactions", items)
            session.compactionsUpdatedAt?.let { into.put("nuwa_compactions_updated_at", it) }
        }
        session.autoCompact?.let { into.put("nuwa_auto_compact", it) }
    }

    fun restore(obj: JSONObject, session: ChatSession, ids: Map<String, String>): ChatSession {
        val auto = obj.opt("nuwa_auto_compact") as? Boolean
        val result = if (auto == null) session else session.copy(autoCompact = auto)
        val items = obj.optJSONArray("nuwa_compactions") ?: return result
        if (items.length() == 0) return result
        val tree = Branches(session.messages)
        val used = HashSet<String>()
        val spans = mutableListOf<CompactionSpan>()
        for (index in 0 until items.length()) {
            val raw = items.optJSONObject(index) ?: continue
            val id = raw.textOr("id").takeIf { it.isNotBlank() && it.length <= 128 } ?: continue
            val start = ids[raw.textOr("startMessageId")] ?: continue
            val end = ids[raw.textOr("endMessageId")] ?: continue
            val rounds = tree.rounds(start, end) ?: continue
            val summary = (raw.opt("summary") as? String)?.takeIf { it.isNotBlank() } ?: continue
            if (!used.add(id)) continue
            val createdAt = raw.optLong("createdAt", session.updatedAt)
            spans += CompactionSpan(
                id = id,
                startMessageId = start,
                endMessageId = end,
                title = raw.textOr("title"),
                summary = summary,
                keywords = raw.optJSONArray("keywords")?.let { list ->
                    (0 until list.length()).mapNotNull { list.opt(it) as? String }
                },
                source = CompactionSource.fromKey(raw.textOr("source")),
                editedByUser = raw.opt("editedByUser") as? Boolean,
                disabled = raw.opt("disabled") as? Boolean,
                coveredRounds = rounds,
                originalTokensEstimate = raw.optInt("originalTokensEstimate", 0).coerceAtLeast(0),
                summaryTokensEstimate = raw.optInt("summaryTokensEstimate", 0).coerceAtLeast(0),
                createdAt = createdAt,
                updatedAt = raw.optLong("updatedAt", createdAt),
            )
        }
        if (spans.isEmpty()) return result
        return result.copy(
            compactions = spans,
            compactionsUpdatedAt = obj.optLong("nuwa_compactions_updated_at", spans.maxOf { it.updatedAt }),
        )
    }

    /** A preorder range answers ancestry without walking every span or losing inactive branches. */
    private class Branches(messages: List<ChatMessage>) {
        private data class Position(val first: Int, val isQuestion: Boolean, val replies: Int, var last: Int = -1)
        private val positions = HashMap<String, Position>()

        init {
            val children = messages.groupBy { it.parentId }
            val stack = ArrayDeque<ChatMessage>()
            children[null]?.forEach(stack::push)
            while (stack.isNotEmpty()) {
                val node = checkNotNull(stack.peek())
                val current = positions[node.id]
                if (current == null) {
                    val replies = positions[node.parentId]?.replies ?: 0
                    val question = node.role == "user"
                    positions[node.id] = Position(positions.size, question, if (question) replies else replies + 1)
                    children[node.id]?.forEach(stack::push)
                } else {
                    current.last = positions.size - 1
                    stack.pop()
                }
            }
        }

        fun rounds(start: String, end: String): Int? {
            val from = positions[start] ?: return null
            val to = positions[end] ?: return null
            if (!from.isQuestion || to.isQuestion || to.first !in from.first..from.last) return null
            return (to.replies - from.replies).takeIf { it > 0 }
        }
    }

    /** Keep existing summaries, preferences and edited intervals when filling gaps on re-import. */
    fun merge(local: ChatSession, other: ChatSession, remap: Map<String, String>): ChatSession {
        val current = local.compactions.orEmpty()
        val ids = current.mapTo(HashSet()) { it.id }
        val anchors = current.mapTo(HashSet()) { it.startMessageId to it.endMessageId }
        val extra = other.compactions.orEmpty().mapNotNull {
            val start = remap[it.startMessageId] ?: return@mapNotNull null
            val end = remap[it.endMessageId] ?: return@mapNotNull null
            if (!ids.add(it.id) || !anchors.add(start to end)) null
            else it.copy(startMessageId = start, endMessageId = end)
        }
        if (extra.isEmpty()) return local
        return local.copy(
            compactions = current + extra,
            compactionsUpdatedAt = maxOf(local.compactionsUpdatedAt ?: 0L, other.compactionsUpdatedAt ?: 0L),
        )
    }
}
