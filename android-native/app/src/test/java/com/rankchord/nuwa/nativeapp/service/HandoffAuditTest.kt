package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 跨会话记忆接力提示词保真（`ContextCompaction.buildHandoffPrompt`，FL-28）纯 JVM 回归测试。
 *
 * - 模块职责：验证 Handoff 文本优先注入仍生效的规则原文锚定文档、调用口头规则去重（多跨度重复 `### 0.` 只留最新一份），
 *   并按 covered 集合交接压缩空洞里的真实未覆盖轮次，同时总长受 36,000 字符上限约束。
 * - 核心约束：长篇摘要绝不得挤掉规则原文锚定；失败中间压缩段留下的空洞轮次与近期原话均必须保留，绝不静默丢弃。
 */
class HandoffAuditTest {
    private fun turns(count: Int, qPrefix: String = "第", qSuffix: String = "轮提问", aSuffix: String = "轮回答") = buildList {
        for (i in 1..count) {
            add(ChatMessage(id = "q$i", role = "user", content = "$qPrefix${i}$qSuffix"))
            add(ChatMessage(id = "a$i", role = "assistant", content = "$qPrefix${i}$aSuffix"))
        }
    }

    private fun span(
        id: String,
        start: Int,
        end: Int,
        summary: String,
        docTypes: Map<String, String>? = null,
    ) = CompactionSpan(
        id = id, startMessageId = "q$start", endMessageId = "a$end",
        title = "第${start}-${end}轮摘要", summary = summary, coveredRounds = end - start + 1,
        originalTokensEstimate = (end - start + 1) * 100, summaryTokensEstimate = 20,
        docTypes = docTypes,
    )

    /** 生效规则原文锚定文档必须原样注入接力提示词，即使同会话另一摘要长达数万字符也不得挤掉规则锚定。 */
    @Test
    fun anchoredRuleOriginalIsInjectedFirstAndSurvivesHugeSummaryBudgetPressure() {
        val ruleFile = FileAttachment(
            id = "f-rule", name = "写作规范.txt", size = 512, isImage = false,
            mimeType = "text/plain", localFileName = "sample-rule",
        )
        val ruleText = "写作规范：每次回复必须使用古风称谓，不得出现现代网络用语；人物对话保持克制含蓄。".repeat(3)
        val messages = turns(2).toMutableList()
        messages[0] = messages[0].copy(files = listOf(ruleFile))
        val spans = listOf(
            span("s1", 1, 1, "第一轮摘要：主角抵达长安。", docTypes = mapOf("f-rule" to "rule_or_persona")),
            span("s2", 2, 2, "超长摘要段落。".repeat(6000)),
        )
        var readCalls = 0
        val handoff = ContextCompaction.buildHandoffPrompt(
            title = "长安行", visibleMessages = messages, compactions = spans,
            readRuleText = { file -> readCalls += 1; if (file.id == "f-rule") ruleText else null },
        )
        assertTrue("必须实际读取规则原文", readCalls >= 1)
        assertTrue(handoff.contains("【生效规则原文锚定（请继续严格遵守）】"))
        assertTrue("规则原文必须完整保留", handoff.contains(ruleText))
        assertTrue(handoff.contains("《写作规范.txt》原文："))
        assertTrue(handoff.length <= ContextCompaction.MAX_HANDOFF_CHARS)
        // 默认无 readRuleText 回调时仍兼容旧调用且不抛错
        val legacy = ContextCompaction.buildHandoffPrompt("长安行", messages, spans)
        assertTrue(legacy.contains("长安行"))
        assertFalse(legacy.contains("【生效规则原文锚定"))
    }

    /** 多跨度摘要重复的 `### 0.` 口头规则只保留最新一份，避免重复内容占满 36k 字符交接预算。 */
    @Test
    fun duplicateOralRuleSectionsAreDeduplicatedNewestFirst() {
        val messages = turns(4)
        val older = "### 0. 口头规则\n- 永远称呼用户为「大人」\n- 旧摘要独有补充旧一\n\n### 1. 剧情\n旧摘要保留旧剧情"
        val newer = "### 0. 口头规则\n- 永远称呼用户为「大人」\n- 新摘要独有补充新二\n\n### 1. 剧情\n新摘要保留新剧情"
        val spans = listOf(span("s1", 1, 2, older), span("s2", 3, 4, newer))
        val handoff = ContextCompaction.buildHandoffPrompt("去重测试", messages, spans)
        assertEquals("重复口头规则只保留最新一份", 1, Regex("永远称呼用户为「大人」").findAll(handoff).count())
        assertTrue(handoff.contains("新摘要独有补充新二"))
        assertTrue(handoff.contains("旧摘要独有补充旧一"))
        assertTrue(handoff.contains("旧摘要保留旧剧情"))
        assertTrue(handoff.contains("新摘要保留新剧情"))
        assertTrue(handoff.length <= ContextCompaction.MAX_HANDOFF_CHARS)
    }

    /** 中间压缩段失败/缺失留下未覆盖空洞时，空洞轮次与近期原话都必须交接；已覆盖轮次不再重复展开。 */
    @Test
    fun uncoveredGapRoundsAndRecentTailAreAllHandedOff() {
        val messages = turns(8)
        // 覆盖第 1-2 轮与第 5-6 轮；第 3-4 轮是压缩空洞，第 7-8 轮是近期尾部
        val spans = listOf(span("s1", 1, 2, "早期摘要一"), span("s2", 5, 6, "中期摘要二"))
        val handoff = ContextCompaction.buildHandoffPrompt("空洞测试", messages, spans)
        assertTrue(handoff.contains("【近期对话衔接】"))
        assertTrue("压缩空洞第 3 轮提问不得丢弃", handoff.contains("第3轮提问"))
        assertTrue("压缩空洞第 3 轮回答不得丢弃", handoff.contains("第3轮回答"))
        assertTrue("压缩空洞第 4 轮提问不得丢弃", handoff.contains("第4轮提问"))
        assertTrue("压缩空洞第 4 轮回答不得丢弃", handoff.contains("第4轮回答"))
        assertTrue("近期尾部第 7 轮必须保留", handoff.contains("第7轮提问"))
        assertTrue("近期尾部第 8 轮必须保留", handoff.contains("第8轮回答"))
        assertTrue(handoff.contains("早期摘要一"))
        assertTrue(handoff.contains("中期摘要二"))
        // 已覆盖轮次由摘要承载，不应再次原文展开
        assertFalse(handoff.contains("第1轮提问"))
        assertFalse(handoff.contains("第6轮回答"))
    }

    /** 空洞轮次很多导致衔接段超过 14k 字符时，按轮均分预算保留每一轮标记，不能从头部截断丢掉整轮真实对话。 */
    @Test
    fun manyGapRoundsKeepEveryRoundWhenTailBudgetIsRebalanced() {
        assertTrue(ContextCompaction.HANDOFF_TAIL_ROUNDS_WITH_MEMORY < 24)
        val messages = mutableListOf<ChatMessage>()
        for (i in 1..30) {
            messages.add(ChatMessage(id = "q$i", role = "user", content = "【Q$i】" + "问".repeat(300)))
            messages.add(ChatMessage(id = "a$i", role = "assistant", content = "【A$i】" + "答".repeat(300)))
        }
        // 覆盖第 1-2 轮与第 27-28 轮：第 3-26 轮为 24 个空洞轮次，第 29-30 轮为近期尾部，共 26 轮需原话交接
        val spans = listOf(span("s1", 1, 2, "开头摘要"), span("s2", 27, 28, "后段摘要"))
        val handoff = ContextCompaction.buildHandoffPrompt("多空洞测试", messages, spans)
        for (i in 3..26) {
            assertTrue("空洞第 $i 轮提问必须在交接中保留", handoff.contains("【Q$i】"))
            assertTrue("空洞第 $i 轮回答必须在交接中保留", handoff.contains("【A$i】"))
        }
        for (i in 29..30) {
            assertTrue("尾部第 $i 轮提问必须保留", handoff.contains("【Q$i】"))
            assertTrue("尾部第 $i 轮回答必须保留", handoff.contains("【A$i】"))
        }
        assertFalse("已覆盖轮次不重复展开", handoff.contains("【Q1】"))
        assertFalse("已覆盖轮次不重复展开", handoff.contains("【Q27】"))
        assertTrue(handoff.length <= ContextCompaction.MAX_HANDOFF_CHARS)
    }
}
