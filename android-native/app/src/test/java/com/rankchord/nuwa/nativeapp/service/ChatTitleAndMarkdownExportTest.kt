package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.time.Instant
import java.time.ZoneId

/**
 * 自动生成对话标题（[ChatTitleGenerator]）、整篇/批量 Markdown 导出（[DeepSeekArchiveCodec.writeSessionsToMarkdown]）
 * 及 Markdown 导出选项（[MarkdownExportOptions]）四端统一契约的单元测试。
 */
class ChatTitleAndMarkdownExportTest {

    @Test
    fun effectiveAutoGenerateTitleDefaultsToTrueAcrossAllChannelsAndRespectsExplicitOff() {
        assertTrue(ChatTitleGenerator.effectiveAutoGenerateTitle(null, isUsingDeepSeekAccount = true))
        assertTrue(ChatTitleGenerator.effectiveAutoGenerateTitle(null, isUsingDeepSeekAccount = false))
        assertTrue(ChatTitleGenerator.effectiveAutoGenerateTitle(true, isUsingDeepSeekAccount = false))
        assertFalse(ChatTitleGenerator.effectiveAutoGenerateTitle(false, isUsingDeepSeekAccount = true))
        assertFalse(ChatTitleGenerator.effectiveAutoGenerateTitle(false, isUsingDeepSeekAccount = false))
    }

    @Test
    fun sanitizeTitleStripsClosedAndUnclosedThinkingQuotesMarkdownAndPlaceholders() {
        assertEquals(
            "古风长文润色指南",
            ChatTitleGenerator.sanitize("<think>先分析一下主题</think>\n标题：《古风长文润色指南》！\n第二行说明"),
        )
        assertEquals(
            "Kotlin Coroutines Guide",
            ChatTitleGenerator.sanitize("### \"Kotlin Coroutines Guide\"."),
        )
        assertEquals(
            "周报总结",
            ChatTitleGenerator.sanitize("**「周报总结」**："),
        )
        assertEquals(
            "月球上的园丁",
            ChatTitleGenerator.sanitize("小说标题：《月球上的园丁》"),
        )
        assertNull(ChatTitleGenerator.sanitize("<think>只有思考没有正文</think>   "))
        assertNull(ChatTitleGenerator.sanitize("<think>思考被截断未闭合"))
        assertNull(ChatTitleGenerator.sanitize("新对话"))
        assertNull(ChatTitleGenerator.sanitize("Untitled Chat"))
        val clamped = ChatTitleGenerator.sanitize("这是一个非常非常长超过三十二个字符上限的自动生成测试对话标题示例文本")!!
        assertEquals(32, clamped.length)

        val userMsg = ChatMessage(role = "user", content = "请写一篇短篇小说：一位机器人在月球上发现了一朵花。")
        val prov = ChatTitleGenerator.provisionalTitle(ChatTitleGenerator.questionSummary(userMsg))
        assertTrue(ChatTitleGenerator.isProvisionalTitle(prov, userMsg))
        assertTrue(ChatTitleGenerator.isProvisionalTitle("", userMsg))
        assertFalse(ChatTitleGenerator.isProvisionalTitle("月球上的园丁", userMsg))
    }

    @Test
    fun generateTitleCallsOpenAiWithNonThinkingNonSearchPayloadAndCleansOutput() = runBlocking {
        var capturedBody = ""
        val client = AiStreamClient(null) {
            OkHttpClient.Builder()
                .addInterceptor { chain ->
                    val req = chain.request()
                    val buf = Buffer()
                    req.body?.writeTo(buf)
                    capturedBody = buf.readUtf8()
                    val sse = "data: {\"choices\":[{\"delta\":{\"content\":\"《OpenAI 标题测试》。\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
                    Response.Builder()
                        .request(req)
                        .protocol(Protocol.HTTP_1_1)
                        .code(200)
                        .message("OK")
                        .header("Content-Type", "text/event-stream")
                        .body(sse.toResponseBody("text/event-stream".toMediaType()))
                        .build()
                }
                .build()
        }
        val settings = AppSettings(
            authMode = AuthMode.API_KEY,
            apiProtocol = ApiProtocol.OPENAI,
            apiBaseUrl = "https://api.example.com/v1",
            apiModel = "gpt-4o-mini",
            apiKey = "sk-test-title",
            thinkingEnabled = true,
            searchEnabled = true,
            autoGenerateTitle = true,
            locale = AppLocale.ZH_CN,
        )
        val generated = ChatTitleGenerator.generate(
            aiClient = client,
            settings = settings,
            question = "帮我总结一下如何在 Android 上优雅导出 Markdown 对话记录",
        )
        assertEquals("OpenAI 标题测试", generated)
        assertFalse("Title request must not enable web search tools", capturedBody.contains("web_search"))
        assertTrue("Title request must force thinking disabled", capturedBody.contains("\"disabled\"") || !capturedBody.contains("\"enabled\""))
        assertTrue("Title prompt should summarize user request only", capturedBody.contains("用户需求："))
        assertFalse("Title prompt must not include assistant answer", capturedBody.contains("助手："))
        assertTrue("Non-RankAI BYOK must keep active model", capturedBody.contains("\"gpt-4o-mini\""))
    }

    @Test
    fun rankAiTitleUsesMiniCpmAndFallsBackToPrimaryModelOn404ModelNotAvailable() = runBlocking {
        val requestedModels = mutableListOf<String>()
        val client = AiStreamClient(null) {
            OkHttpClient.Builder()
                .addInterceptor { chain ->
                    val req = chain.request()
                    val buf = Buffer()
                    req.body?.writeTo(buf)
                    val body = buf.readUtf8()
                    val model = org.json.JSONObject(body).optString("model")
                    requestedModels.add(model)
                    if (model == "MiniCPM-V-4.7-35B-A3B") {
                        Response.Builder()
                            .request(req)
                            .protocol(Protocol.HTTP_1_1)
                            .code(404)
                            .message("Not Found")
                            .header("Content-Type", "application/json")
                            .body("""{"error":{"code":"model_not_available","message":"The model is not included in an active package."}}""".toResponseBody("application/json".toMediaType()))
                            .build()
                    } else {
                        val sse = "data: {\"choices\":[{\"delta\":{\"content\":\"月球上的花\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
                        Response.Builder()
                            .request(req)
                            .protocol(Protocol.HTTP_1_1)
                            .code(200)
                            .message("OK")
                            .header("Content-Type", "text/event-stream")
                            .body(sse.toResponseBody("text/event-stream".toMediaType()))
                            .build()
                    }
                }
                .build()
        }
        val rankAiSettings = AppSettings(
            authMode = AuthMode.API_KEY,
            apiProtocol = ApiProtocol.OPENAI,
            apiBaseUrl = "https://api.rankai.rankchord.com/v1",
            apiModel = "deepseek-v4.1-flash",
            apiKey = "sk-rankai-test",
            autoGenerateTitle = true,
            locale = AppLocale.ZH_CN,
        )
        assertEquals("MiniCPM-V-4.7-35B-A3B" to "deepseek-v4.1-flash", ChatTitleGenerator.resolveTitleModels(rankAiSettings))

        val generated = ChatTitleGenerator.generate(
            aiClient = client,
            settings = rankAiSettings,
            question = "写一篇关于月球上机器人的短篇小说",
        )
        assertEquals("月球上的花", generated)
        assertEquals(listOf("MiniCPM-V-4.7-35B-A3B", "deepseek-v4.1-flash"), requestedModels)

        val deepSeekSettings = AppSettings(
            authMode = AuthMode.DEEPSEEK_ACCOUNT,
            dshToken = "tok-ds",
            autoGenerateTitle = true,
        )
        assertEquals("deepseek-flash" to null, ChatTitleGenerator.resolveTitleModels(deepSeekSettings))
    }

    @Test
    fun writeSessionsToMarkdownFormatsSingleAndMultiSessionsCleanly() {
        val u1 = ChatMessage(
            id = "u1",
            role = "user",
            content = "请帮我写一段开场白",
            files = listOf(FileAttachment(id = "f1", name = "设定集.txt", size = 120, isImage = false, mimeType = "text/plain")),
            selectedChildId = "a1",
        )
        val a1 = ChatMessage(
            id = "a1",
            parentId = "u1",
            role = "assistant",
            content = "雨落青瓦，长街灯火初明。",
            blocks = listOf(
                ReplyBlock.Thinking(text = "构思氛围与意象"),
                ReplyBlock.Text(text = "雨落青瓦，长街灯火初明。"),
            ),
            status = ReplyStatus.DONE,
        )
        val s1 = ChatSession(
            id = "s1",
            title = "江南夜雨",
            rootMessageId = "u1",
            messages = listOf(u1, a1),
            hasLoadedMessages = true,
        )
        val u2 = ChatMessage(id = "u2", role = "user", content = "第二段会话问题", selectedChildId = "a2")
        val a2 = ChatMessage(id = "a2", parentId = "u2", role = "assistant", content = "第二段会话回答", status = ReplyStatus.DONE)
        val s2 = ChatSession(
            id = "s2",
            title = "二号会话",
            rootMessageId = "u2",
            messages = listOf(u2, a2),
            hasLoadedMessages = true,
        )

        val out = ByteArrayOutputStream()
        val count = DeepSeekArchiveCodec.writeSessionsToMarkdown(out, listOf(s1, s2))
        val md = out.toString(Charsets.UTF_8.name())

        assertEquals(2, count)
        assertTrue(md.contains("# 江南夜雨"))
        // 默认选项 = 既有输出 + 文档头一行：导出时间与该会话可见轮数摘要。
        val headers = MARKDOWN_HEADER.findAll(md).toList()
        assertEquals(2, headers.size)
        assertEquals("1", headers[0].groupValues[1])
        assertEquals("1", headers[1].groupValues[1])
        assertTrue(md.startsWith("# 江南夜雨\n\n${headers[0].value}\n\n## 第 1 轮\n\n**用户：**\n\n"))
        assertTrue(md.contains("> 附件：设定集.txt"))
        assertTrue(md.contains("<details><summary>深度思考</summary>"))
        assertTrue(md.contains("雨落青瓦，长街灯火初明。"))
        assertTrue(md.contains("# 二号会话"))
        assertFalse("默认不输出消息时间行", MARKDOWN_TIME_LINE.containsMatchIn(md))
        assertTrue(DeepSeekArchiveCodec.markdownExportFileName("江南/夜雨:草稿").endsWith(".md"))
        assertTrue(DeepSeekArchiveCodec.markdownExportFileName(null).startsWith("nuwa-conversations-"))
    }

    // MARK: - Markdown 导出选项（四端统一契约：仅影响 .md）

    /** 文档头摘要行：`> 导出时间：YYYY-MM-DD HH:mm · 共 N 轮对话`，捕获组 1 为轮数 N。 */
    private val MARKDOWN_HEADER = Regex("""^> 导出时间：\d{4}-\d{2}-\d{2} \d{2}:\d{2} · 共 (\d+) 轮对话$""", RegexOption.MULTILINE)

    /** 用户消息发送时间行（整行）：`*YYYY-MM-DD HH:mm*`。 */
    private val MARKDOWN_TIME_LINE = Regex("""^\*\d{4}-\d{2}-\d{2} \d{2}:\d{2}\*$""", RegexOption.MULTILINE)

    /**
     * 构造一轮「用户提问 + 带思考块的助手回复」消息对（已互相链接 parentId / selectedChildId），供 Markdown 导出用例复用。
     */
    private fun sampleRound(
        tag: String,
        userCreatedAt: Long = 1_700_000_000_000L,
        assistantCreatedAt: Long = 1_700_000_001_000L,
    ): Pair<ChatMessage, ChatMessage> {
        val question = ChatMessage(
            id = "${tag}u",
            role = "user",
            content = "$tag 的提问",
            createdAt = userCreatedAt,
            selectedChildId = "${tag}a",
        )
        val reply = ChatMessage(
            id = "${tag}a",
            parentId = "${tag}u",
            role = "assistant",
            content = "$tag 的回答",
            blocks = listOf(
                ReplyBlock.Thinking(text = "$tag 的思考"),
                ReplyBlock.Text(text = "$tag 的回答"),
            ),
            status = ReplyStatus.DONE,
            createdAt = assistantCreatedAt,
        )
        return question to reply
    }

    /** 将单条会话（按给定轮次顺序串联为线性主分支）以指定选项导出为 Markdown 字符串，返回 `(正文, 导出会话数)`。 */
    private fun exportSession(
        title: String,
        rounds: List<Pair<ChatMessage, ChatMessage>>,
        options: MarkdownExportOptions = MarkdownExportOptions(),
    ): Pair<String, Int> {
        // 上一轮回复 -> 本轮提问 -> 下一轮提问 互相链接，保证 visibleMessages() 沿单一主分支按顺序遍历全部消息。
        val flat = rounds.flatMapIndexed { index, (question, reply) ->
            val prevReplyId = rounds.getOrNull(index - 1)?.second?.id
            val nextQuestionId = rounds.getOrNull(index + 1)?.first?.id
            listOf(
                if (prevReplyId != null) question.copy(parentId = prevReplyId) else question,
                reply.copy(selectedChildId = nextQuestionId),
            )
        }
        val session = ChatSession(
            id = "s-${title}",
            title = title,
            rootMessageId = flat.first().id,
            messages = flat,
            hasLoadedMessages = true,
        )
        val out = ByteArrayOutputStream()
        val count = DeepSeekArchiveCodec.writeSessionsToMarkdown(out, listOf(session), options)
        return out.toString(Charsets.UTF_8.name()) to count
    }

    @Test
    fun markdownExportOptionsDefaultToThinkingWithoutTimestampsAndMapFromSettings() {
        val defaults = MarkdownExportOptions()
        assertTrue(defaults.includeThinking)
        assertFalse(defaults.includeTimestamps)

        assertEquals(MarkdownExportOptions(includeThinking = true, includeTimestamps = false), MarkdownExportOptions.fromSettings(AppSettings()))
        assertEquals(
            MarkdownExportOptions(includeThinking = false, includeTimestamps = true),
            MarkdownExportOptions.fromSettings(
                AppSettings(markdownExportIncludeThinking = false, markdownExportIncludeTimestamps = true),
            ),
        )
    }

    @Test
    fun writeSessionsToMarkdownDefaultOptionsEmitHeaderAndKeepLegacyStructure() {
        val (q1, a1) = sampleRound("甲")
        val (q2, a2) = sampleRound("乙", userCreatedAt = 1_700_000_002_000L, assistantCreatedAt = 1_700_000_003_000L)
        val (md, count) = exportSession("默认导出", listOf(q1 to a1, q2 to a2))

        assertEquals(1, count)
        assertTrue(md, md.startsWith("# 默认导出\n\n"))
        val header = MARKDOWN_HEADER.find(md)!!
        assertEquals("2", header.groupValues[1])
        assertTrue(md, md.contains("${header.value}\n\n## 第 1 轮\n\n**用户：**\n\n甲 的提问\n\n"))
        assertTrue(md, md.contains("**助手：**\n\n<details><summary>深度思考</summary>\n\n甲 的思考\n\n</details>\n\n甲 的回答\n\n---\n\n"))
        assertTrue(md, md.contains("## 第 2 轮\n\n**用户：**\n\n乙 的提问\n\n**助手：**\n\n<details>"))
        assertTrue(md, md.endsWith("**助手：**\n\n<details><summary>深度思考</summary>\n\n乙 的思考\n\n</details>\n\n乙 的回答\n\n---\n\n"))
        assertFalse("默认不输出消息时间行", MARKDOWN_TIME_LINE.containsMatchIn(md))
    }

    @Test
    fun writeSessionsToMarkdownOmitsThinkingBlocksWhenDisabled() {
        val (q1, a1) = sampleRound("甲")
        val (md, _) = exportSession("无思考", listOf(q1 to a1), MarkdownExportOptions(includeThinking = false))

        assertFalse(md, md.contains("<details>"))
        assertFalse(md, md.contains("深度思考"))
        assertFalse(md, md.contains("甲 的思考"))
        assertTrue(md, md.contains("**用户：**\n\n甲 的提问\n\n**助手：**\n\n甲 的回答\n\n---\n\n"))
        assertTrue("文档头与选项无关，始终输出", MARKDOWN_HEADER.containsMatchIn(md))
    }

    @Test
    fun writeSessionsToMarkdownEmitsTimestampAfterUserLabelOnly() {
        val userAt = 1_700_000_000_123L
        val (q1, a1) = sampleRound("时间", userCreatedAt = userAt, assistantCreatedAt = userAt + 5_000L)
        val (md, _) = exportSession("带时间", listOf(q1 to a1), MarkdownExportOptions(includeTimestamps = true))

        val expected = "*${formatMarkdownExportTime(userAt)}*"
        assertTrue(md, md.contains("## 第 1 轮\n\n**用户：**\n\n$expected\n\n时间 的提问\n\n"))
        assertEquals("仅用户消息输出时间行，助手消息不重复", 1, MARKDOWN_TIME_LINE.findAll(md).count())
        assertTrue("助手标签后接深度思考块与正文，不带时间行", md.contains("**助手：**\n\n<details><summary>深度思考</summary>\n\n时间 的思考\n\n</details>\n\n时间 的回答\n\n---\n\n"))
        assertTrue(MARKDOWN_HEADER.containsMatchIn(md))
    }

    @Test
    fun writeSessionsToMarkdownSkipsTimestampWhenCreatedAtUnknown() {
        val (q1, a1) = sampleRound("零", userCreatedAt = 0L, assistantCreatedAt = 1L)
        val (q2, a2) = sampleRound("负", userCreatedAt = -5L, assistantCreatedAt = 1L)
        val (md, _) = exportSession("未知时间", listOf(q1 to a1, q2 to a2), MarkdownExportOptions(includeTimestamps = true))

        assertFalse(md, MARKDOWN_TIME_LINE.containsMatchIn(md))
        assertTrue(md, md.contains("**用户：**\n\n零 的提问\n\n"))
        assertTrue(md, md.contains("**用户：**\n\n负 的提问\n\n"))
        assertEquals("2", MARKDOWN_HEADER.find(md)!!.groupValues[1])
    }

    /** 验证整会话与自选轮次两个导出器都在「时间行之后、用户正文之前」列出附件名（与 Web / iOS / HarmonyOS 顺序一致）。 */
    @Test
    fun markdownExportListsAttachmentsBeforeUserTextInBothExporters() {
        val (q1, a1) = sampleRound("附件")
        val withFiles = q1.copy(
            files = listOf(FileAttachment(id = "f1", name = "设定集.txt", size = 10L, isImage = false, mimeType = "text/plain")),
        )
        val (md, _) = exportSession("带附件", listOf(withFiles to a1), MarkdownExportOptions(includeTimestamps = true))
        val stamp = formatMarkdownExportTime(withFiles.createdAt)
        assertTrue(md, md.contains("**用户：**\n\n*$stamp*\n\n> 附件：设定集.txt\n\n附件 的提问\n\n**助手：**\n\n"))

        val selected = DeepSeekArchiveCodec.exportSelectedRoundsToMarkdown(
            "节选",
            listOf(ContextRound(withFiles, a1)),
            MarkdownExportOptions(includeThinking = false),
        )
        assertTrue(selected, selected.contains("**用户：**\n\n> 附件：设定集.txt\n\n附件 的提问\n\n**助手：**\n\n"))
    }

    @Test
    fun exportSelectedRoundsToMarkdownHonoursOptionsAndUsesRoundCount() {
        val (q1, a1) = sampleRound("甲")
        val (q2, a2) = sampleRound("乙", userCreatedAt = 1_700_000_002_000L, assistantCreatedAt = 1_700_000_003_000L)
        val rounds = listOf(ContextRound(q1, a1), ContextRound(q2, a2))

        val withTime = DeepSeekArchiveCodec.exportSelectedRoundsToMarkdown(
            "",
            rounds,
            MarkdownExportOptions(includeThinking = false, includeTimestamps = true),
        )
        assertTrue(withTime, withTime.startsWith("# Nuwa 对话记录\n\n"))
        val header = MARKDOWN_HEADER.find(withTime)!!
        assertEquals("N = 自选轮次数", "2", header.groupValues[1])
        assertFalse(withTime, withTime.contains("<details>"))
        assertFalse(withTime, withTime.contains("的思考"))
        val t1 = formatMarkdownExportTime(1_700_000_000_000L)
        val t2 = formatMarkdownExportTime(1_700_000_002_000L)
        assertEquals(
            "${header.value}\n\n## 第 1 轮\n\n**用户：**\n\n*$t1*\n\n甲 的提问\n\n**助手：**\n\n甲 的回答\n\n---\n\n" +
                "## 第 2 轮\n\n**用户：**\n\n*$t2*\n\n乙 的提问\n\n**助手：**\n\n乙 的回答\n\n---\n\n",
            withTime.removePrefix("# Nuwa 对话记录\n\n"),
        )
        assertEquals(2, MARKDOWN_TIME_LINE.findAll(withTime).count())

        val legacyCall = DeepSeekArchiveCodec.exportSelectedRoundsToMarkdown("标题", rounds)
        assertTrue(legacyCall, legacyCall.startsWith("# 标题\n\n"))
        assertTrue("旧式无选项调用保持默认包含深度思考", legacyCall.contains("**助手：**\n\n<details><summary>深度思考</summary>\n\n甲 的思考\n\n</details>\n\n"))
        assertFalse(legacyCall, MARKDOWN_TIME_LINE.containsMatchIn(legacyCall))
    }

    @Test
    fun formatMarkdownExportTimePadsFieldsAndHonoursZone() {
        assertEquals("1970-01-01 00:00", formatMarkdownExportTime(0L, ZoneId.of("UTC")))
        assertEquals("1970-01-01 08:00", formatMarkdownExportTime(0L, ZoneId.of("Asia/Shanghai")))
        // 2026-03-09 纽约已进入夏令时（UTC-4）：05:06 UTC 应显示为 01:06，验证时区换算与 24 小时制补零。
        assertEquals("2026-03-09 01:06", formatMarkdownExportTime(Instant.parse("2026-03-09T05:06:07Z").toEpochMilli(), ZoneId.of("America/New_York")))
        assertEquals("2026-12-31 23:59", formatMarkdownExportTime(Instant.parse("2026-12-31T23:59:59Z").toEpochMilli(), ZoneId.of("UTC")))
        assertEquals(
            formatMarkdownExportTime(1_700_000_000_000L, ZoneId.systemDefault()),
            formatMarkdownExportTime(1_700_000_000_000L),
        )
    }
}
