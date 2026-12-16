package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment

/** Shared by ordinary chat and the director. Re-evaluate an existing long-context
 * selection only from the very same attachment projection used to build the request.
 */
internal object ContextRouting {
    private val url = Regex("https?://", RegexOption.IGNORE_CASE)
    data class Selection(val stats: ContextStats, val keepLongContext: Boolean, val omitExtended: Boolean)

    fun select(
        history: List<ChatMessage>,
        session: ChatSession?,
        question: ChatMessage,
        previouslyLong: Boolean,
        search: Boolean,
        resolveSize: (FileAttachment) -> Long?,
    ): Selection {
        val sizes = mutableMapOf<String, Long?>()
        fun size(file: FileAttachment): Long? {
            val key = file.localFileName ?: return resolveSize(file)
            if (!sizes.containsKey(key)) sizes[key] = resolveSize(file)
            return sizes[key]
        }
        val stats = ContextCompaction.inspectContextStats(
            history, session?.compactions, session?.compactionsUpdatedAt, ::size,
        )
        val cost = ContextCompaction.estimateTextTokens(question.content)
        val keep = previouslyLong && !ContextCompaction.shouldRelease1MMode(
            stats.effectiveTokens, cost,
            ContextCompaction.projectContextItems(history, session?.compactions, ::size),
        )
        val enter = !search && !url.containsMatchIn(question.content) &&
            stats.effectiveTokens.toLong() + cost >= ContextCompaction.PROACTIVE_1M_TOKEN_THRESHOLD
        return Selection(stats, keep || enter, !search && (keep || enter))
    }
}
