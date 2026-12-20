package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import org.junit.Assert.*
import org.junit.Test
import com.rankchord.nuwa.nativeapp.service.ContextCompaction as CC

/**
 * 上下文压缩安全性、Token 缓存防碰撞、摘要校验门禁与多阶段计费测试套件（`CompactionSafetyTest`）。
 *
 * - 模块职责：验证 `ContextCompaction.estimateTextTokens` 哈希碰撞防护、`CompactionResponse` 暂停与体积错误区分、
 *   `CompactionGuard` 摘要合法性及缩减率门禁、`RequestUsage` 多阶段累计计费与单次上下文窗口测量分离、大规模中间缺口投影，以及 SSE 截断终态拦截。
 * - 调用链与依赖：覆盖 `ContextCompaction`、`CompactionGuard`、`CompactionResponse`、`RequestUsage`、`AiStreamClient` 与 `ChatDatabase`。
 * - 核心约束：
 *   1. Token 估算缓存即使遇到 `String.hashCode()` 与 `length` 同时相等的不同文本，也绝不能复用错误估算值。
 *   2. 仅经过完整正常结束（`end_turn`）、非空正文、体积确实小于原文且目标轮次期间未被用户编辑修改的摘要才允许合入会话。
 *   3. 多阶段请求（如规划+合成）将各次 `inputTokens` 累加用于账单统计，而 `measuredInput` 仅记录最后一次单次调用窗口并在 `compactionsUpdatedAt` 变动后自动判定过期回退至本地投影估算。
 */
class CompactionSafetyTest {
    /** 分类协议混入非法值时不得静默剥掉整行，避免摘要正文与附件映射同时损坏。 */
    @Test fun malformedDocTypesHeaderIsKeptVerbatim() {
        val raw = """{"doc_types":{"good":"rule_or_persona","bad":"invalid"}}
            ### 0. 硬性规则账本
            - 每次回复保留格式
        """.trimIndent()
        val parsed = CC.parseCompactionModelText(raw)
        assertNull(parsed.docTypes)
        assertEquals(raw, parsed.summary)
    }

    /** fenced JSON 与正文之间存在空白行时仍应按协议剥离，不把协议头当作创作记忆。 */
    @Test fun fencedDocTypesHeaderAllowsBlankLineBeforeFence() {
        val raw = buildString {
            append("```json\n")
            append("""{"doc_types":{"rule-id":"rule_or_persona"}}""")
            append("\n\n```\n### 0. 硬性规则账本\n- 规则正文")
        }
        val parsed = CC.parseCompactionModelText(raw)
        assertEquals(mapOf("rule-id" to "rule_or_persona"), parsed.docTypes)
        assertTrue(parsed.summary.startsWith("### 0."))
    }

    /**
     * 验证人为构造的等长且 `hashCode()` 完全相同的两条中英混排字符串在连续查询缓存时仍各自返回精确的 Token 估算值。
     */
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

    /** 构造指定轮数、末轮可选服务端实测输入 Token 数及助手回复长度的合成测试会话。 */
    private fun session(count: Int, usage: Int? = null, length: Int = 1512): ChatSession {
        val text = "甲".repeat(length)
        return ChatSession(messages = (1..count).flatMap { i ->
            listOf(ChatMessage(id = "u$i", role = "user", content = "问", createdAt = i * 2L),
                ChatMessage(id = "a$i", role = "assistant", content = text, createdAt = i * 2L + 1,
                    usage = if (i == count && usage != null) MessageTokenUsage(inputTokens = usage) else null))
        }).normalizedTree()
    }

    /** 提取测试会话当前的手动批量压缩目标列表。 */
    private fun targets(s: ChatSession) = CC.selectBatchCompactionTargets(s.visibleMessages(), s.compactions, false)
    /** 计算测试会话当前的上下文统计快照。 */
    private fun stats(s: ChatSession) = CC.inspectContextStats(s.visibleMessages(), s.compactions, s.compactionsUpdatedAt)
    /** 构造包含指定摘要正文与终止原因的 `CompactionResponse`。 */
    private fun response(text: String, reason: String? = "end_turn") = CompactionResponse().apply {
        accept(StreamEvent.TextDelta(0, text))
        if (reason != null) accept(StreamEvent.Meta(stopReason = reason))
    }
    /** 为指定压缩目标生成指定字符长度的合法 `CompactionSpan`。 */
    private fun summary(t: CompactionTarget, len: Int = 1538) =
        response("摘".repeat(len)).asSpan(t, CompactionSource.MANUAL, "synthetic")

    /** 带明确规则的目标若缺少账本必须拒绝，完整账本才可生成摘要区间。 */
    @Test fun ruleBearingSummaryRequiresHardRuleLedger() {
        val target = CompactionTarget(
            startRoundIndex = 0,
            endRoundIndex = 0,
            rounds = listOf(
                ContextRound(
                    ChatMessage(id = "rule-u", role = "user", content = "请严格遵守格式规则"),
                    ChatMessage(id = "rule-a", role = "assistant", content = "已记录"),
                ),
            ),
            scene = CompactionScene.CREATIVE,
            title = "规则段",
            originalTokensEstimate = 100,
            previousSummaries = emptyList(),
        )
        assertTrue(runCatching { response("普通摘要").asSpan(target, CompactionSource.MANUAL, "test") }.isFailure)
        val ledger = "### 0. 硬性规则账本\n- 规则：严格遵守格式，适用于后续回复"
        assertEquals(ledger, response(ledger).asSpan(target, CompactionSource.MANUAL, "test").summary)
    }

    /**
     * 验证 408/429/500/504 等瞬态错误即使消息体包含 `context_length_exceeded` 也只触发暂停而非二分拆分，仅 400/413/422 的明确体积拒绝才识别为 `isSizeError`。
     */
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

    /**
     * 验证 725 轮超大历史会话在部分压缩与全量压缩过程中，`measuredBeforeChange` 准确标识旧服务端测量值已早于最新压缩时间，并正确追踪未覆盖轮次区间与压力下降。
     */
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

    /**
     * 验证空响应、仅含关键词注释、无终止标记、`max_tokens`/`refusal`/`tool_use` 异常停止、摘要未实现净减容、重复覆盖同一目标或压缩期间原消息被篡改时均被 `CompactionGuard` 严格拒绝。
     */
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

    /**
     * 验证两阶段请求（规划 + 合成）在 `RequestUsage` 中累加总计费 Token，而上下文有效窗口仅采用末阶段单次测量值，并在压缩时间戳更新后自动切换为投影估算值。
     */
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

    /**
     * 压测 100 至 2,000 轮会话在逆序合入摘要且故意留出中间失败缺口时，尾部 8 轮受保护原文与中间缺口原文均无损保留在投影结果中，且底层原始消息列表零改动。
     */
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

    /**
     * 验证 Gemini SSE 缺失 `finishReason` 以及 OpenAI SSE 返回 `length` / `content_filter` / `tool_calls` / `unknown` 等非正常完成原因时绝不放行成为有效压缩摘要。
     */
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
