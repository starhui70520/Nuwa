package com.rankchord.nuwa.nativeapp.viewmodel

import androidx.compose.runtime.Immutable
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ContextStats
import java.util.concurrent.atomic.AtomicLong

@Immutable
data class ActiveTimeline(
    val sessionId: String,
    val version: Long,
    val messages: List<ChatMessage>,
    val versions: Map<String, MessageVersionInfo>,
    val contextStats: ContextStats,
    val compactionAfterMessage: Map<String, CompactionSpan>,
    val prebuiltPresentations: Map<String, ReplyPresentation> = emptyMap(),
)

/** Builds a complete view of one visible branch. Imports and navigation can run on different
 * dispatchers. Unique revisions protect the UI cache even when both finish together.
 * Renderers may supply thread-safe caches. No Activity or view is retained.
 */
internal class TimelineProjection(
    private val warmMarkdown: (String) -> Unit = {},
    private val warmClassicIcons: () -> Unit = {},
) {
    private val revision = AtomicLong(1L)

    fun build(session: ChatSession, prewarmInitialWindow: Boolean = false): ActiveTimeline {
        val version = revision.incrementAndGet()
        val messages = session.visibleMessages()
        val versions = session.messageVersions()
        val stats = ContextCompaction.inspectContextStats(messages, session.compactions, session.compactionsUpdatedAt)
        val afterMap = LinkedHashMap<String, CompactionSpan>()
        for (a in stats.activeCompactions) {
            afterMap.putIfAbsent(a.span.endMessageId, a.span)
        }
        val prebuilt = if (prewarmInitialWindow && messages.isNotEmpty()) {
            val startIdx = (messages.size - PREWARM_HISTORY_WINDOW).coerceAtLeast(0)
            val map = HashMap<String, ReplyPresentation>((messages.size - startIdx) * 2)
            for (i in startIdx until messages.size) {
                val m = messages[i]
                if (m.role != "user") {
                    val pres = ReplyPresentation.build(m)
                    map[m.id] = pres
                    if (pres.answer.isNotEmpty()) {
                        warmMarkdown(pres.answer)
                    }
                }
            }
            map
        } else {
            emptyMap()
        }
        return ActiveTimeline(
            sessionId = session.id,
            version = version,
            messages = messages,
            versions = versions,
            contextStats = stats,
            compactionAfterMessage = afterMap,
            prebuiltPresentations = prebuilt,
        )
    }

    fun prepareStyle(target: UiStyle, snapshot: ActiveTimeline?) {
        if (target == UiStyle.CLASSIC) warmClassicIcons()
        if (snapshot == null) return
        val messages = snapshot.messages
        for (i in maxOf(0, messages.size - PREWARM_HISTORY_WINDOW) until messages.size) {
            val message = messages[i]
            if (message.role == "user") continue
            val reply = snapshot.prebuiltPresentations[message.id] ?: ReplyPresentation.build(message)
            if (reply.answer.isNotEmpty()) warmMarkdown(reply.answer)
            for (step in reply.steps) {
                val text = when (step) {
                    is ReplyStep.Thought -> step.text
                    is ReplyStep.Preamble -> step.text
                    else -> continue
                }
                if (text.isNotEmpty()) warmMarkdown(text)
            }
        }
    }

    private companion object {
        const val PREWARM_HISTORY_WINDOW = 60
    }
}
