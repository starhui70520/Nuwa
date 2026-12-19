package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 模块职责：第二轮 Android 静态规则锚定的预算上限与统计计入回归测试。
 * 调用链与依赖：由 JUnit4 在主机 JVM 直接调用 [ContextCompaction.projectContextItems] 与 [ContextCompaction.inspectContextStats]。
 * 核心约束：锚定原文同时受份数与总字符预算约束，超限文档不得声称原文已注入；已注入原文必须计入上下文估算，避免路由与界面误判。
 */
class Round2AnchorRegressionTest {
    private fun chain(rounds: Int, files: List<FileAttachment>): List<ChatMessage> {
        val messages = mutableListOf<ChatMessage>()
        for (index in 0 until rounds) {
            val user = ChatMessage(
                id = "u$index", parentId = if (index == 0) null else "a${index - 1}", role = "user",
                content = "第${index + 1}轮问题", files = files.filterIndexed { fileIndex, _ -> fileIndex == index % files.size },
                createdAt = index + 1L,
            )
            val reply = ChatMessage(
                id = "a$index", parentId = user.id, role = "assistant", content = "第${index + 1}轮回答", createdAt = index + 100L,
            )
            messages += user
            messages += reply
        }
        return messages.mapIndexed { index, message ->
            if (index % 2 == 0 && index + 1 < messages.size) message.copy(selectedChildId = messages[index + 1].id) else message
        }
    }

    /** 三份各 7000 字规则文档在 16000 字总预算内只保留最新两份，且统计必须真实反映注入的原文体积。 */
    @Test fun anchoredRuleTextIsBoundedAndIncludedInContextStats() {
        val files = (1..3).map { index ->
            FileAttachment(
                id = "rule-$index", name = "规则$index.md", size = 21_000L, isImage = false, mimeType = "text/markdown",
            )
        }
        val texts = files.associate { file -> file.id to "${file.name}铁律：".repeat(900).take(7000) }
        val messages = chain(3, files)
        val span = CompactionSpan(
            id = "span-rules", startMessageId = "u0", endMessageId = "a2", title = "剧情记忆", summary = "已压缩摘要。",
            coveredRounds = 3, originalTokensEstimate = 60_000, summaryTokensEstimate = 8, createdAt = 1L, updatedAt = 1L,
            docTypes = files.associate { it.id to "rule_or_persona" },
        )
        val reader: (FileAttachment) -> String? = { file -> texts[file.id] }
        val projected = ContextCompaction.projectContextItems(messages, listOf(span), readRuleText = reader)
        val anchor = projected.filterIsInstance<ProjectedContextItem.Compaction>()
            .single { it.span.title == "全局规则与设定原文锚定" }
        assertFalse("优先淘汰最旧规则，旧规则不得继续占用原文锚定预算", anchor.span.summary.contains("规则1.md铁律"))
        assertTrue(anchor.span.summary.contains("规则2.md铁律"))
        assertTrue(anchor.span.summary.contains("规则3.md铁律"))
        val withoutReader = ContextCompaction.inspectContextStats(messages, listOf(span), 0L)
        val withReader = ContextCompaction.inspectContextStats(messages, listOf(span), 0L, readRuleText = reader)
        assertTrue(
            "静态锚定原文必须计入上下文估算: before=${withoutReader.estimatedProjectedTokens} after=${withReader.estimatedProjectedTokens}",
            withReader.estimatedProjectedTokens >= withoutReader.estimatedProjectedTokens + 5_000,
        )
        assertEquals(withoutReader.effectiveTokens < withReader.effectiveTokens, true)
    }

    /** 首段已锚定大规则文档后，后续普通段只承担本段新增锚定增量，不得因重复计入已有锚定而被误拒并暂停自动压缩。 */
    @Test fun laterOrdinarySegmentPassesGuardAfterEarlierRuleWasAnchored() {
        val rule = FileAttachment(
            id = "rule-old", name = "长期规则.md", size = 21_000L, isImage = false, mimeType = "text/markdown",
        )
        val ruleText = "长期规则铁律：只输出正文。\n".repeat(650).take(7000)
        val messages = chain(6, emptyList()).map { message ->
            when (message.id) {
                "u0" -> message.copy(files = listOf(rule))
                "u2", "a2", "u3", "a3" -> message.copy(content = message.content + "这一段是普通日常剧情细节与对话。".repeat(40))
                else -> message
            }
        }
        val first = CompactionSpan(
            id = "span-anchor", startMessageId = "u0", endMessageId = "a1", title = "开场规则记忆",
            summary = "开场摘要。", coveredRounds = 2, originalTokensEstimate = 9000, summaryTokensEstimate = 8,
            createdAt = 1L, updatedAt = 1L, docTypes = mapOf(rule.id to "rule_or_persona"),
        )
        val rounds = ContextCompaction.contextRounds(messages)
        val target = CompactionTarget(
            startRoundIndex = 2, endRoundIndex = 3, rounds = rounds.subList(2, 4), scene = CompactionScene.GENERAL,
            title = "第 3–4 轮对话记忆", originalTokensEstimate = 4000, previousSummaries = listOf(first),
        )
        val second = CompactionSpan(
            id = "span-next", startMessageId = "u2", endMessageId = "a3", title = target.title, summary = "第二段普通摘要。",
            coveredRounds = 2, originalTokensEstimate = 4000, summaryTokensEstimate = 20, createdAt = 2L, updatedAt = 2L,
        )
        val session = ChatSession(id = "guard-probe", messages = messages, compactions = listOf(first))
        val guard = CompactionGuard(session, purgeDisabled = false)
        guard.anchoredRuleTokenEstimator = { allRounds, active ->
            ContextCompaction.estimatedAnchoredRuleTokens(allRounds, active) { file -> if (file.id == rule.id) ruleText else null }
        }
        val merged = guard.merge(session, target, second)
        assertEquals(listOf("span-anchor", "span-next"), merged.compactions?.map { it.id })
        assertTrue("既有规则锚定开销不得被重复扣到后续段", merged.compactions?.size == 2)
    }

    /** 验证首次压缩就引入大规则文档时，右侧原始成本计入原件原本的 Token，净节省为正必须接纳而不是永久拒绝首段。 */
    @Test fun firstSegmentWithLargeRuleDocumentPassesGuard() {
        val rule = FileAttachment(
            id = "first-large-rule", name = "长篇设定规则.md", size = 21_000L, isImage = false, mimeType = "text/markdown",
        )
        val ruleText = "角色必须遵守的长期设定与格式铁律。".repeat(400)
        val messages = chain(4, emptyList()).map { message ->
            when (message.id) {
                "u0" -> message.copy(files = listOf(rule))
                "u0", "a0", "u1", "a1" -> message.copy(content = message.content + "首段普通对话剧情内容。".repeat(20))
                else -> message
            }
        }
        val rounds = ContextCompaction.contextRounds(messages)
        val target = CompactionTarget(
            startRoundIndex = 0, endRoundIndex = 1, rounds = rounds.subList(0, 2), scene = CompactionScene.CREATIVE,
            title = "第 1–2 轮剧情记忆", originalTokensEstimate = 4000, previousSummaries = emptyList(),
        )
        val first = CompactionSpan(
            id = "first-span", startMessageId = "u0", endMessageId = "a1", title = target.title, summary = "首段简短摘要。",
            coveredRounds = 2, originalTokensEstimate = 4000, summaryTokensEstimate = 20, createdAt = 1L, updatedAt = 1L,
            docTypes = mapOf(rule.id to "rule_or_persona"),
        )
        val session = ChatSession(id = "guard-first-probe", messages = messages)
        val guard = CompactionGuard(session, purgeDisabled = false)
        guard.anchoredRuleTokenEstimator = { allRounds, active ->
            ContextCompaction.estimatedAnchoredRuleTokens(allRounds, active) { file -> if (file.id == rule.id) ruleText else null }
        }
        guard.anchoredRuleTokenBreakdown = { allRounds, active ->
            ContextCompaction.estimatedAnchoredRuleTokensByFile(allRounds, active) { file -> if (file.id == rule.id) ruleText else null }
        }
        val merged = guard.merge(session, target, first)
        assertEquals(listOf("first-span"), merged.compactions?.map { it.id })
    }

    /** 验证更短新规则替换大旧规则时，锚定集合缩小带来的真实收益必须保留，不得因负增量被截成0而误拒压缩。 */
    @Test fun shorterRuleReplacementRetainsAnchorShrinkSavingsInGuard() {
        val messages = chain(4, emptyList())
        val rounds = ContextCompaction.contextRounds(messages)
        val oldAnchor = CompactionSpan(
            id = "old-big-anchor", startMessageId = "u0", endMessageId = "a1", title = "旧段记忆", summary = "旧摘要。",
            coveredRounds = 2, originalTokensEstimate = 9000, summaryTokensEstimate = 10, createdAt = 1L, updatedAt = 1L,
        )
        val target = CompactionTarget(
            startRoundIndex = 2, endRoundIndex = 3, rounds = rounds.subList(2, 4), scene = CompactionScene.CREATIVE,
            title = "新段记忆", originalTokensEstimate = 4000, previousSummaries = listOf(oldAnchor),
        )
        val replacement = CompactionSpan(
            id = "new-small-anchor", startMessageId = "u2", endMessageId = "a3", title = target.title,
            summary = "新版摘要正文。".repeat(500), coveredRounds = 2, originalTokensEstimate = 4000,
            summaryTokensEstimate = 500, createdAt = 2L, updatedAt = 2L,
        )
        val session = ChatSession(id = "guard-shrink-probe", messages = messages, compactions = listOf(oldAnchor))
        val guard = CompactionGuard(session, purgeDisabled = false)
        guard.anchoredRuleTokenBreakdown = { _, active ->
            if (active.any { it.span.id == replacement.id }) mapOf("new-rule" to 500) else mapOf("old-rule" to 1_000_000)
        }
        val merged = guard.merge(session, target, replacement)
        assertEquals(listOf("old-big-anchor", "new-small-anchor"), merged.compactions?.map { it.id })
    }

    /** 验证去重后变空的旧口头规则块不注入空白压缩项，同时其覆盖轮次仍被跳过不会复活为原文。 */
    @Test fun emptiedOlderOralRuleBlockIsSkippedWithoutResurrectingRounds() {
        val messages = chain(2, emptyList())
        val rule = "### 0. 硬性格式\n- 每次回复只输出正文"
        val spans = listOf(
            CompactionSpan(
                id = "oral-old", startMessageId = "u0", endMessageId = "a0", title = "旧记忆", summary = rule,
                coveredRounds = 1, originalTokensEstimate = 100, summaryTokensEstimate = 10, createdAt = 1L, updatedAt = 1L,
            ),
            CompactionSpan(
                id = "oral-new", startMessageId = "u1", endMessageId = "a1", title = "新记忆", summary = rule,
                coveredRounds = 1, originalTokensEstimate = 100, summaryTokensEstimate = 10, createdAt = 2L, updatedAt = 2L,
            ),
        )
        val projected = ContextCompaction.projectContextItems(messages, spans)
        val compactionItems = projected.filterIsInstance<ProjectedContextItem.Compaction>()
        assertEquals(listOf("oral-new"), compactionItems.map { it.span.id })
        assertTrue(compactionItems.single().span.summary.contains("只输出正文"))
        assertTrue("空规则块覆盖的旧轮次不得重新作为原文注入", projected.none { it is ProjectedContextItem.Round })
    }

    /** 验证锚定超过总预算时逆序保留最新文档并维持时间顺序，不能只保留最旧几份。 */
    @Test fun ruleAnchorBudgetKeepsNewestDocumentsInChronologicalOrder() {
        val files = (1..4).map { index ->
            FileAttachment(
                id = "budget-rule-$index", name = "预算规则$index.md", size = 15_000L,
                isImage = false, mimeType = "text/markdown",
            )
        }
        val texts = files.associate { file ->
            file.id to (if (file.id.endsWith("-1")) "最旧规则铁律。" else "较新规则${file.id.last()}铁律。").repeat(650)
        }
        val messages = chain(4, files)
        val span = CompactionSpan(
            id = "budget-span", startMessageId = "u0", endMessageId = "a3", title = "预算记忆", summary = "摘要。",
            coveredRounds = 4, originalTokensEstimate = 20_000, summaryTokensEstimate = 8, createdAt = 1L, updatedAt = 1L,
            docTypes = files.associate { it.id to "rule_or_persona" },
        )
        val projected = ContextCompaction.projectContextItems(messages, listOf(span), readRuleText = { file -> texts[file.id] })
        val anchor = projected.filterIsInstance<ProjectedContextItem.Compaction>()
            .single { it.span.title == "全局规则与设定原文锚定" }.span.summary
        assertFalse("总预算超限时必须先淘汰最旧规则", anchor.contains("最旧规则铁律"))
        assertTrue(anchor.contains("较新规则2铁律"))
        assertTrue(anchor.contains("较新规则3铁律"))
        assertTrue(anchor.contains("较新规则4铁律"))
        assertTrue(anchor.indexOf("较新规则2铁律") < anchor.indexOf("较新规则3铁律"))
        assertTrue(anchor.indexOf("较新规则3铁律") < anchor.indexOf("较新规则4铁律"))
    }
}
