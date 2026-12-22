package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.StreamChatParams
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okio.Buffer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/**
 * 覆盖四项新能力与压缩校验修复的 Android 单元测试：
 * 1. 关闭环境/时间上下文（`latestReminder = null`）时各协议（含含历史 reminder 的 DeepSeek 会话）绝不注入日期提醒；
 * 2. `maxOutputTokens` 在 OpenAI / Gemini / 标准 Anthropic（含思考预算下限）及 DeepSeek Anthropic 的序列化与默认行为；
 * 3. `ChatSession.deleteBranch` 与 `ChatSession.pruneOtherBranches` 的子树递归裁剪、根节点切换、失效压缩区清理及孤立附件回收；
 * 4. 压缩校验修复（前导 `<think>` 剥离、宽松规则账本标题匹配、提示词显式篇幅预算与规则账本提示对齐）。
 */
class BranchAndSettingsFeatureTest {

    private fun captureRequestBody(params: StreamChatParams): JSONObject {
        var captured: JSONObject? = null
        val client = AiStreamClient(null) {
            OkHttpClient.Builder()
                .addInterceptor { chain ->
                    val req = chain.request()
                    val buf = Buffer()
                    req.body!!.writeTo(buf)
                    captured = JSONObject(buf.readUtf8())
                    throw IllegalStateException("captured-offline")
                }
                .build()
        }
        runBlocking {
            runCatching { client.streamChat(params).collect() }
        }
        return requireNotNull(captured) { "Expected request body to be captured" }
    }

    @Test
    fun disablingTimeContextSuppressesHistoricalAndCurrentRemindersAcrossProtocols() {
        val history = listOf(
            ChatMessage(id = "u1", role = "user", content = "第一轮", createdAt = 1),
            ChatMessage(
                id = "a1",
                role = "assistant",
                content = "旧回复",
                latestReminder = "2026-12-20,星期日,上海市,App,中文",
                createdAt = 2,
            ),
        )
        val question = ChatMessage(id = "u2", role = "user", content = "现在是架空历第 5 年", createdAt = 3)

        val deepseekOff = captureRequestBody(
            StreamChatParams(
                protocol = ApiProtocol.ANTHROPIC,
                baseUrl = "https://api.deepseek.com/anthropic",
                secret = "dsh-test",
                useAccount = true,
                model = "deepseek-chat",
                systemPrompt = "",
                history = history,
                compactions = null,
                question = question,
                thinkingEnabled = false,
                searchEnabled = false,
                latestReminder = null,
            ),
        )
        val dsMessages = deepseekOff.getJSONArray("messages")
        for (i in 0 until dsMessages.length()) {
            assertNotEquals("latest_reminder", dsMessages.getJSONObject(i).getString("role"))
        }
        assertFalse(deepseekOff.toString().contains("2026-12-20"))

        val openaiOff = captureRequestBody(
            StreamChatParams(
                protocol = ApiProtocol.OPENAI,
                baseUrl = "https://api.openai.com/v1",
                secret = "sk-test",
                useAccount = false,
                model = "gpt-4o",
                systemPrompt = "",
                history = history,
                compactions = null,
                question = question,
                thinkingEnabled = false,
                searchEnabled = false,
                latestReminder = null,
            ),
        )
        assertFalse(openaiOff.toString().contains("[Current context:"))

        val geminiOff = captureRequestBody(
            StreamChatParams(
                protocol = ApiProtocol.GEMINI,
                baseUrl = "https://generativelanguage.googleapis.com",
                secret = "gm-test",
                useAccount = false,
                model = "gemini-2.5-pro",
                systemPrompt = "",
                history = history,
                compactions = null,
                question = question,
                thinkingEnabled = false,
                searchEnabled = false,
                latestReminder = null,
            ),
        )
        assertFalse(geminiOff.toString().contains("[Current context:"))
    }

    @Test
    fun maxOutputTokensSerializesPerProtocolAndRespectsThinkingBudgetFloor() {
        val q = ChatMessage(role = "user", content = "hello")

        val openaiDefault = captureRequestBody(
            StreamChatParams(
                protocol = ApiProtocol.OPENAI,
                baseUrl = "https://api.openai.com/v1",
                secret = "sk-test",
                useAccount = false,
                model = "gpt-4o",
                systemPrompt = "",
                history = emptyList(),
                compactions = null,
                question = q,
                thinkingEnabled = false,
                searchEnabled = false,
                maxOutputTokens = null,
            ),
        )
        assertFalse(openaiDefault.has("max_tokens"))

        val openaiCustom = captureRequestBody(
            StreamChatParams(
                protocol = ApiProtocol.OPENAI,
                baseUrl = "https://api.openai.com/v1",
                secret = "sk-test",
                useAccount = false,
                model = "gpt-4o",
                systemPrompt = "",
                history = emptyList(),
                compactions = null,
                question = q,
                thinkingEnabled = false,
                searchEnabled = false,
                maxOutputTokens = 16384,
            ),
        )
        assertEquals(16384, openaiCustom.getInt("max_tokens"))

        val geminiCustom = captureRequestBody(
            StreamChatParams(
                protocol = ApiProtocol.GEMINI,
                baseUrl = "https://generativelanguage.googleapis.com",
                secret = "gm-test",
                useAccount = false,
                model = "gemini-2.5-pro",
                systemPrompt = "",
                history = emptyList(),
                compactions = null,
                question = q,
                thinkingEnabled = true,
                searchEnabled = false,
                maxOutputTokens = 32768,
            ),
        )
        assertEquals(32768, geminiCustom.getJSONObject("generationConfig").getInt("maxOutputTokens"))

        // Standard Anthropic with thinking enabled (budget_tokens=4096) enforces max_tokens >= budget + 1024
        val anthropicThinkingLow = captureRequestBody(
            StreamChatParams(
                protocol = ApiProtocol.ANTHROPIC,
                baseUrl = "https://api.anthropic.com",
                secret = "sk-ant-test",
                useAccount = false,
                model = "claude-sonnet-4-20250514",
                systemPrompt = "",
                history = emptyList(),
                compactions = null,
                question = q,
                thinkingEnabled = true,
                searchEnabled = false,
                maxOutputTokens = 2048,
            ),
        )
        assertEquals(5120, anthropicThinkingLow.getInt("max_tokens"))

        val anthropicHigh = captureRequestBody(
            StreamChatParams(
                protocol = ApiProtocol.ANTHROPIC,
                baseUrl = "https://api.anthropic.com",
                secret = "sk-ant-test",
                useAccount = false,
                model = "claude-sonnet-4-20250514",
                systemPrompt = "",
                history = emptyList(),
                compactions = null,
                question = q,
                thinkingEnabled = false,
                searchEnabled = false,
                maxOutputTokens = 32768,
            ),
        )
        assertEquals(32768, anthropicHigh.getInt("max_tokens"))
    }

    @Test
    fun deleteBranchAndPruneOtherBranchesCleanSubtreesCompactionsAndOrphans() {
        val sharedFile = FileAttachment(id = "f-shared", name = "shared.png", size = 100, isImage = true, mimeType = "image/png", localFileName = "shared.png")
        val orphanFile = FileAttachment(id = "f-orphan", name = "orphan.png", size = 100, isImage = true, mimeType = "image/png", localFileName = "orphan.png")

        val u1 = ChatMessage(id = "u1", parentId = null, selectedChildId = "a2", role = "user", content = "q1", files = listOf(sharedFile), createdAt = 1)
        val a1 = ChatMessage(id = "a1", parentId = "u1", selectedChildId = null, role = "assistant", content = "ans1", createdAt = 2)
        val a2 = ChatMessage(id = "a2", parentId = "u1", selectedChildId = "u2", role = "assistant", content = "ans2", createdAt = 3)
        val u2 = ChatMessage(id = "u2", parentId = "a2", selectedChildId = "a2b", role = "user", content = "follow", files = listOf(sharedFile, orphanFile), createdAt = 4)
        val a2b = ChatMessage(id = "a2b", parentId = "u2", selectedChildId = null, role = "assistant", content = "follow-ans", createdAt = 5)
        val a3 = ChatMessage(id = "a3", parentId = "u1", selectedChildId = null, role = "assistant", content = "ans3", createdAt = 6)

        val spanSurviving = CompactionSpan(
            id = "sp-keep",
            startMessageId = "u1",
            endMessageId = "a1",
            title = "keep",
            summary = "summary",
            coveredRounds = 1,
            originalTokensEstimate = 100,
            summaryTokensEstimate = 20,
        )
        val spanDeleted = CompactionSpan(
            id = "sp-drop",
            startMessageId = "u2",
            endMessageId = "a2b",
            title = "drop",
            summary = "summary",
            coveredRounds = 1,
            originalTokensEstimate = 100,
            summaryTokensEstimate = 20,
        )

        val session = ChatSession(
            id = "s1",
            rootMessageId = "u1",
            messages = listOf(u1, a1, a2, u2, a2b, a3),
            compactions = listOf(spanSurviving, spanDeleted),
        ).normalizedTree()

        // 1. Delete current branch a2 (and its descendants u2, a2b)
        val (afterDelete, orphans) = session.deleteBranch("a2")
        assertEquals(listOf("u1", "a1", "a3"), afterDelete.messages.map { it.id })
        assertEquals("a1", afterDelete.messages.first { it.id == "u1" }.selectedChildId)
        assertEquals(listOf("sp-keep"), afterDelete.compactions?.map { it.id })
        assertEquals(listOf("orphan.png"), orphans)

        // 2. Single-sibling root u1 cannot be deleted
        val (afterNoOp, noOpOrphans) = afterDelete.deleteBranch("u1")
        assertEquals(afterDelete.messages.size, afterNoOp.messages.size)
        assertTrue(noOpOrphans.isEmpty())

        // 3. Prune other branches keeping a3 from original 3-way session
        val (afterPrune, pruneOrphans) = session.pruneOtherBranches("a3")
        assertEquals(listOf("u1", "a3"), afterPrune.messages.map { it.id })
        assertEquals("a3", afterPrune.messages.first { it.id == "u1" }.selectedChildId)
        assertNull(afterPrune.compactions)
        assertEquals(listOf("orphan.png"), pruneOrphans)
    }

    @Test
    fun deleteRootBranchUpdatesRootMessageId() {
        val r1 = ChatMessage(id = "r1", parentId = null, selectedChildId = "r1a", role = "user", content = "root1", createdAt = 1)
        val r1a = ChatMessage(id = "r1a", parentId = "r1", selectedChildId = null, role = "assistant", content = "reply1", createdAt = 2)
        val r2 = ChatMessage(id = "r2", parentId = null, selectedChildId = null, role = "user", content = "root2", createdAt = 3)
        val session = ChatSession(id = "s-root", rootMessageId = "r1", messages = listOf(r1, r1a, r2)).normalizedTree()

        val (updated, _) = session.deleteBranch("r1")
        assertEquals("r2", updated.rootMessageId)
        assertEquals(listOf("r2"), updated.messages.map { it.id })
    }

    @Test
    fun compactionStripsThinkBlocksAcceptsRelaxedLedgerHeadingAndSetsLengthBudget() {
        val target = CompactionTarget(
            startRoundIndex = 0,
            endRoundIndex = 0,
            rounds = listOf(
                ContextRound(
                    ChatMessage(id = "ru", role = "user", content = "请严格遵守格式规则，每轮使用古风旁白。".repeat(8)),
                    ChatMessage(id = "ra", role = "assistant", content = "好的，我将严格遵循你的格式与风格要求。".repeat(8)),
                ),
            ),
            scene = CompactionScene.CREATIVE,
            title = "规则段",
            originalTokensEstimate = 400,
            previousSummaries = emptyList(),
        )

        val prompt = CompactionPrompt.user(target.scene, target)
        assertTrue(prompt.contains("篇幅控制"))
        assertTrue(prompt.contains("### 0. 硬性规则账本"))
        assertTrue(prompt.contains("本段对话或附件涉及规则"))

        val rawWithThinkAndVariantHeading = """
            <think>先检查是否有硬性规则，再压缩正文</think>
            ## 0. 硬性规则账本（不可遗忘）
            - 每轮回复必须使用古风旁白。

            ### 1. 剧情摘要
            - 已约定格式。
        """.trimIndent()

        val response = CompactionResponse().apply {
            accept(StreamEvent.TextDelta(0, rawWithThinkAndVariantHeading))
            accept(StreamEvent.Meta(stopReason = "end_turn"))
        }
        val span = response.asSpan(target, CompactionSource.MANUAL, "test-model")
        assertFalse(span.summary.contains("<think>"))
        assertTrue(span.summary.contains("硬性规则账本"))
    }
}
