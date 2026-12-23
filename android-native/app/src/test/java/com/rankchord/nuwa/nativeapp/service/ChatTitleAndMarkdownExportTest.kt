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

/**
 * 自动生成对话标题（[ChatTitleGenerator]）与整篇/批量 Markdown 导出（[DeepSeekArchiveCodec.writeSessionsToMarkdown]）单元测试。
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
        assertTrue(md.contains("> 附件：设定集.txt"))
        assertTrue(md.contains("<details><summary>深度思考</summary>"))
        assertTrue(md.contains("雨落青瓦，长街灯火初明。"))
        assertTrue(md.contains("# 二号会话"))
        assertTrue(DeepSeekArchiveCodec.markdownExportFileName("江南/夜雨:草稿").endsWith(".md"))
        assertTrue(DeepSeekArchiveCodec.markdownExportFileName(null).startsWith("nuwa-conversations-"))
    }
}
