package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent

/** A failed or truncated model turn never replaces its source rounds. */
internal class CompactionResponse {
    private val text = StringBuilder()
    private var finished = false
    private var invalid = false
    var inputTokens: Int? = null
        private set
    var outputTokens: Int? = null
        private set

    private var received = false

    fun shouldRetry(error: AiStreamException, attempt: Int): Boolean =
        !received && attempt in 0..1 && error.httpStatus == 429

    companion object {
        private val sizePattern = Regex("context[_ ]length|input too long|too many tokens|maximum context|上下文超限", RegexOption.IGNORE_CASE)
        fun isSizeError(error: AiStreamException): Boolean = error.httpStatus == 413 ||
            (error.httpStatus == 400 && (error.kind == AiFailureKind.Input32kLimit || sizePattern.containsMatchIn(error.message.orEmpty())))
    }

    fun accept(event: StreamEvent) {
        received = true
        when (event) {
            is StreamEvent.BlockStart -> (event.block as? ReplyBlock.Text)?.let {
                if (it.isTemplate) invalid = true
                text.append(it.text)
            }
            is StreamEvent.TextDelta -> text.append(event.text)
            is StreamEvent.Meta -> event.stopReason?.let { reason ->
                if (reason == "end_turn" || reason == "stop") finished = true else invalid = true
            }
            is StreamEvent.Usage -> {
                inputTokens = event.inputTokens ?: inputTokens
                outputTokens = event.outputTokens ?: outputTokens
            }
            else -> Unit
        }
    }

    fun asSpan(target: CompactionTarget, source: CompactionSource, model: String): CompactionSpan {
        check(finished && !invalid) { "摘要未正常结束，已保留原文" }
        val (body, keywords) = ContextCompaction.extractSummaryAndKeywords(text.toString())
        check(body.isNotBlank() && !body.startsWith("<!-- KEYWORDS:", ignoreCase = true)) {
            "未收到摘要正文，已保留原文"
        }
        return CompactionSpan(
            startMessageId = target.rounds.first().question.id,
            endMessageId = target.rounds.last().reply.id,
            title = target.title,
            summary = body,
            keywords = keywords.ifEmpty { null },
            source = source,
            coveredRounds = target.rounds.size,
            originalTokensEstimate = target.rounds.sumOf(ContextCompaction::estimateRoundTokens),
            summaryTokensEstimate = ContextCompaction.estimateTextTokens(body),
            model = model,
        )
    }
}

internal class StaleCompaction(message: String) : IllegalStateException(message)

/** Optimistic comparison against the exact source and all previous commits in this batch.
 * Called on the UI dispatcher, so two concurrent model calls cannot publish over one another.
 */
internal class CompactionGuard(initial: ChatSession, private val purgeDisabled: Boolean) {
    private val sessionId = initial.id
    private var expected = initial.compactions.orEmpty()
    private val disabledAtStart = expected.filter { it.disabled == true }.mapTo(HashSet()) { it.id }

    fun requireCurrent(latest: ChatSession?, target: CompactionTarget): ChatSession {
        if (latest == null || latest.id != sessionId || !latest.hasLoadedMessages)
            throw StaleCompaction("会话已切换，已保留原文")
        if (latest.compactions.orEmpty() != expected)
            throw StaleCompaction("记忆已被修改，已保留原文")
        val rounds = ContextCompaction.contextRounds(latest.visibleMessages())
        val start = target.startRoundIndex
        val end = target.endRoundIndex
        if (start < 0 || end !in start until rounds.size || rounds.subList(start, end + 1) != target.rounds)
            throw StaleCompaction("原文已变更，已放弃过期摘要")
        return latest
    }

    fun merge(latest: ChatSession?, target: CompactionTarget, span: CompactionSpan): ChatSession {
        val session = requireCurrent(latest, target)
        val rounds = ContextCompaction.contextRounds(session.visibleMessages())
        val start = target.startRoundIndex
        val end = target.endRoundIndex
        check(span.startMessageId == rounds[start].question.id && span.endMessageId == rounds[end].reply.id) {
            "摘要与原文不匹配，已保留原文"
        }
        val before = ContextCompaction.resolveActiveCompactions(rounds, expected)
        if (before.any { it.startRoundIndex <= end && it.endRoundIndex >= start })
            throw StaleCompaction("该段已被整理")
        val next = expected + span
        val active = ContextCompaction.resolveActiveCompactions(rounds, next)
        val index = active.indexOfFirst { it.span.id == span.id }
        check(index >= 0) { "摘要未生效，已保留原文" }
        val files = ContextCompaction.selectCarriedAttachmentsBySpan(rounds, active)[index].orEmpty()
        val (user, assistant) = ContextCompaction.toCompactionMessagePair(span, files)
        val cost = ContextCompaction.estimateTextTokens(user) + ContextCompaction.estimateTextTokens(assistant) + 16
        check(cost < target.rounds.sumOf(ContextCompaction::estimateRoundTokens)) { "摘要未节省上下文，已保留原文" }
        // An interrupted re-compaction must not discard disabled memories for untouched ranges.
        expected = if (purgeDisabled && disabledAtStart.isNotEmpty()) {
            val covered = BooleanArray(rounds.size)
            active.forEach { a -> for (i in a.startRoundIndex..a.endRoundIndex) covered[i] = true }
            val starts = rounds.indices.associateBy { rounds[it].question.id }
            val ends = rounds.indices.associateBy { rounds[it].reply.id }
            next.filterNot { old ->
                if (old.id !in disabledAtStart) return@filterNot false
                val first = starts[old.startMessageId] ?: return@filterNot false
                val last = ends[old.endMessageId] ?: return@filterNot false
                first <= last && (first..last).all { covered[it] }
            }
        } else next
        return session.copy(
            compactions = expected,
            compactionsUpdatedAt = maxOf(System.currentTimeMillis(), (session.compactionsUpdatedAt ?: 0L) + 1L),
        )
    }
}
