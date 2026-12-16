package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import org.junit.Assert.*
import org.junit.Test
import com.rankchord.nuwa.nativeapp.service.ContextCompaction as CC

/** Synthetic fixtures. The server measurements are test inputs, never a live service call. */
class CompactionSafetyTest {
    @Test
    fun equalHashAndLengthDoNotReuseAnotherTextEstimate() {
        val a = "x" + "\u4dff_".repeat(50) + "x"
        val b = "x" + "\u4e00@".repeat(50) + "x"
        assertEquals(a.hashCode(), b.hashCode())
        assertEquals(a.length, b.length)
        repeat(3) {
            assertEquals(31, CC.estimateTextTokens(a))
            assertEquals(49, CC.estimateTextTokens(b))
        }
    }

    private fun session(count: Int, usage: Int? = null, length: Int = 1512): ChatSession {
        val text = "甲".repeat(length)
        return ChatSession(messages = (1..count).flatMap { i ->
            listOf(ChatMessage(id = "u$i", role = "user", content = "问", createdAt = i * 2L),
                ChatMessage(id = "a$i", role = "assistant", content = text, createdAt = i * 2L + 1,
                    usage = if (i == count && usage != null) MessageTokenUsage(inputTokens = usage) else null))
        }).normalizedTree()
    }

    private fun targets(s: ChatSession) = CC.selectBatchCompactionTargets(s.visibleMessages(), s.compactions, false)
    private fun stats(s: ChatSession) = CC.inspectContextStats(s.visibleMessages(), s.compactions, s.compactionsUpdatedAt)
    private fun response(text: String, reason: String? = "end_turn") = CompactionResponse().apply {
        accept(StreamEvent.TextDelta(0, text))
        if (reason != null) accept(StreamEvent.Meta(stopReason = reason))
    }
    private fun summary(t: CompactionTarget, len: Int = 1538) =
        response("摘".repeat(len)).asSpan(t, CompactionSource.MANUAL, "synthetic")

    @Test fun pauseOnTransientFailuresAndSplitOnlyForExplicitSizeRejection() {
        for (code in listOf(408, 429, 500, 504)) {
            val error = AiStreamException("context_length_exceeded", code)
            assertTrue(CompactionResponse.shouldPause(error))
            assertFalse(CompactionResponse.isSizeError(error))
        }
        assertTrue(CompactionResponse.isSizeError(AiStreamException("context_length_exceeded", 422)))
        assertFalse(CompactionResponse.isSizeError(AiStreamException("bad model", 400)))
        assertTrue(CompactionResponse.isSizeError(AiStreamException("context_length_exceeded", 400)))
        assertTrue(CompactionResponse.isSizeError(AiStreamException("payload", 413)))
    }

    @Test fun mixedSourcesExplainTheNumbersWithoutProvingTheIncident() {
        val original = session(725, 500_000)
        val before = stats(original)
        assertEquals(725_000, before.estimatedProjectedTokens)
        assertEquals(500_000, before.lastMeasuredInputTokens)
        val targets = targets(original)
        val guard = CompactionGuard(original, false)
        var current = guard.merge(original, targets.first(), summary(targets.first(), 6153))
        val partial = stats(current)
        assertEquals(697_000, partial.estimatedProjectedTokens)
        assertEquals(500_000, partial.lastMeasuredInputTokens)
        assertTrue(partial.measuredBeforeChange)
        assertTrue(partial.pressure < before.pressure)
        assertEquals(8, partial.recentOriginalRounds)
        assertEquals(listOf(33..717), partial.uncoveredRoundRanges)
        for (t in targets.drop(1)) current = guard.merge(current, t, summary(t))
        assertEquals(34_000, stats(current).estimatedProjectedTokens)
        assertTrue(stats(current).uncoveredRoundRanges.isEmpty())
    }

    @Test fun onlyValidatedSmallerSummariesReplaceTheirOwnRounds() {
        val original = session(100)
        val target = targets(original).first()
        val invalid = listOf(response(""), response("<!-- KEYWORDS: 地点、人物 -->"),
            response("半句", null), response("半句", "max_tokens"), response("正文", "refusal"),
            response("正文", "tool_use"), response("正文", "max_tokens").apply { accept(StreamEvent.Meta("end_turn")) })
        for (candidate in invalid) assertTrue(runCatching {
            candidate.asSpan(target, CompactionSource.MANUAL, "test")
        }.isFailure)
        val tiny = session(10, length = 5)
        val tinyTarget = targets(tiny).single()
        assertTrue(runCatching {
            CompactionGuard(tiny, false).merge(tiny, tinyTarget, summary(tinyTarget, 1))
        }.isFailure)
        val guard = CompactionGuard(original, false)
        val first = guard.merge(original, target, summary(target))
        val reestimated = first.copy(compactions = first.compactions!!.map { it.copy(summaryTokensEstimate = 999_999) })
        assertEquals(stats(first).estimatedProjectedTokens, stats(reestimated).estimatedProjectedTokens)
        assertTrue(runCatching { guard.merge(first, target, summary(target)) }.isFailure)
        val next = targets(original)[1]
        val changed = first.copy(messages = first.messages.map {
            if (it.id == next.rounds[1].question.id) it.copy(content = "用户已改动") else it
        })
        assertTrue(runCatching { guard.merge(changed, next, summary(next)) }.isFailure)
        assertTrue(runCatching { guard.merge(reestimated, next, summary(next)) }.isFailure)
        assertTrue(runCatching { guard.merge(null, next, summary(next)) }.isFailure)
        assertTrue(targets(first).all { it.startRoundIndex > target.endRoundIndex })
    }

    @Test fun stageUsageIsCumulativeForBillingAndSingleCallForContext() {
        val original = session(20)
        val current = original.copy(compactionsUpdatedAt = 50_000)
        val plan = RequestUsage(current).accept(StreamEvent.Usage(300_000, 120, 10_000))
        val synthesis = RequestUsage(current, plan)
        assertNull(synthesis.snapshot().measuredInput)
        synthesis.accept(StreamEvent.Usage(397_000, null))
        synthesis.accept(StreamEvent.Usage(397_000, 5))
        val usage = synthesis.accept(StreamEvent.Usage(null, 155, 12_000))
        assertEquals(697_000, usage.inputTokens)
        assertEquals(275, usage.outputTokens)
        assertEquals(22_000, usage.cachedInputTokens)
        assertEquals(397_000, usage.measuredInput)
        val saved = current.copy(messages = current.messages.dropLast(1) + current.messages.last().copy(usage = usage))
        val loaded = ChatDatabase.decodeSession(ChatDatabase.encodeSession(saved), strict = true)
        assertEquals(397_000, stats(loaded).lastMeasuredInputTokens)
        assertEquals(397_000, stats(loaded).effectiveTokens)
        assertFalse(stats(loaded).measuredBeforeChange)
        val stale = stats(loaded.copy(compactionsUpdatedAt = 50_001))
        assertTrue(stale.measuredBeforeChange)
        assertEquals(stale.estimatedProjectedTokens, stale.effectiveTokens)
    }

    @Test fun stressProjectionPreservesFailedGapsAndProtectedTail() {
        for (size in listOf(100, 500, 1000, 2000)) {
            val original = session(size)
            val all = targets(original)
            val guard = CompactionGuard(original, false)
            var current = original
            val gap = all[1]
            for (t in all.asReversed()) if (t !== gap) current = guard.merge(current, t, summary(t))
            val result = stats(current)
            assertEquals(8, result.recentOriginalRounds)
            assertEquals(listOf((gap.startRoundIndex + 1)..(gap.endRoundIndex + 1)), result.uncoveredRoundRanges)
            assertEquals(size, result.compactedRounds + result.uncompactedRounds)
            assertEquals(8 + gap.rounds.size, result.uncompactedRounds)
            val projected = CC.projectContextItems(current.visibleMessages(), current.compactions)
            assertEquals(result.uncompactedRounds, projected.count { it is ProjectedContextItem.Round })
            assertEquals(original.messages, current.messages)
        }
    }

    @Test fun protocolDoesNotReportTruncationAsSuccess() {
        val client = AiStreamClient()
        val fragment = """data: {"candidates":[{"content":{"parts":[{"text":"半句"}]}}]}""" + "\n\n"
        assertTrue(runCatching { client.parseGeminiSse(fragment.byteInputStream()) {} }.isFailure)
        val events = mutableListOf<StreamEvent>()
        client.parseGeminiSse((fragment + """data: {"candidates":[{"finishReason":"STOP"}]}""" + "\n\n").byteInputStream()) { events.add(it) }
        assertEquals("end_turn", events.filterIsInstance<StreamEvent.Meta>().single().stopReason)
        for (finish in listOf("length", "content_filter", "tool_calls", "unknown")) {
            val sse = """data: {"choices":[{"delta":{"content":"摘要"},"finish_reason":"$finish"}]}""" + "\n\ndata: [DONE]\n\n"
            val answer = CompactionResponse()
            client.parseOpenAISse(sse.byteInputStream(), answer::accept)
            assertTrue(runCatching { answer.asSpan(targets(session(30)).first(), CompactionSource.MANUAL, "test") }.isFailure)
        }
    }
}
