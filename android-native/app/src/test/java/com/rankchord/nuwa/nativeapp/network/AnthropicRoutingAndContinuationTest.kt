package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okhttp3.internal.http2.ConnectionShutdownException
import okhttp3.internal.http2.ErrorCode
import okhttp3.internal.http2.StreamResetException
import okio.Buffer
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.util.concurrent.atomic.AtomicInteger

/**
 * 三态 Anthropic 路由、官方联网搜索 `input_json_delta`、AOSP `org.json` 空值防御、R8 HTTP/2 断连分类与跨协议续写回归单元测试套件。
 *
 * - **模块职责**：全面覆盖以下网络与协议层契约：
 *   1. `ProviderEndpoints` URL 首尾空白修剪与 `AnthropicWireMode`（`OFFICIAL` / `DEEPSEEK_EXT` / `STANDARD_PROXY`）三态端点及请求头隔离；
 *   2. `STANDARD_PROXY` 在 `verifyApiKey` 时对 `/models` HTTP 404/405 的兼容豁免（而 HTTP 401 与官方 404 严格报错）；
 *   3. 官方 Anthropic `web_search_20250305` 工具挂载、`AnthropicStreamDecoder` 对分片 `input_json_delta` 搜索词的拼装回填及 `pause_turn`/`stop_sequence` 终止原因保留；
 *   4. Android ART 真实 `org.json` 下 JSON `null` 绝不退化为字面量 `"null"`（覆盖 `ProviderErrors` 与三大协议 SSE 解码器）及 Gemini 新增安全/未知终止原因映射；
 *   5. R8 混淆安全的 `ConnectionShutdownException` / `StreamResetException` 类型判定；
 *   6. Anthropic（剥离未签名思考块并转合成用户续写提示词）、OpenAI（DeepSeek/RankAI `"prefix": true` vs 通用端点合成用户续写）与 Gemini（禁止 `contents` 以 `"model"` 结尾）跨协议 `continueReply`；
 *   7. `RankChordAccountService` 瞬态离线异常映射为 `RankChordApiException` 且绝不提前锁定 60 秒托管密钥兑换冷却窗口。
 * - **调用链与依赖**：由 JUnit4 在主机 JVM（配合 AOSP `android-json`）运行；覆盖 [ProviderEndpoints]、[AiStreamClient]、[AnthropicStreamDecoder]、[OpenAIStreamDecoder]、[GeminiStreamDecoder]、[classifyHttpError] 与 [RankChordAccountService]。
 * - **核心约束**：所有测试通过内存拦截器与字节流驱动，零真实外部网络请求，零硬编码真实密钥。
 */
class AnthropicRoutingAndContinuationTest {

    /** 构造基于内存 OkHttp 拦截器捕获首个流式请求 JSON 与 HTTP 请求对象的辅助工具。 */
    private fun captureRequest(params: StreamChatParams): Pair<Request, JSONObject> {
        var capturedReq: Request? = null
        var capturedBody: JSONObject? = null
        val client = AiStreamClient(null) {
            OkHttpClient.Builder().addInterceptor { chain ->
                val req = chain.request()
                val buf = Buffer()
                req.body!!.writeTo(buf)
                capturedReq = req
                capturedBody = JSONObject(buf.readUtf8())
                throw IllegalStateException("captured-offline")
            }.build()
        }
        runCatching { runBlocking { client.streamChat(params).collect() } }
        return checkNotNull(capturedReq) to checkNotNull(capturedBody)
    }

    /** 验证带首尾空格的 URL 主机名识别及三态 Anthropic 模式（官方、DeepSeek 扩展、标准第三方中转）的 URL 路由隔离。 */
    @Test
    fun threeStateAnthropicRoutingAndWhitespaceHostTrimming() {
        assertTrue(ProviderEndpoints.isDeepSeekHost("  https://api.deepseek.com/v1  "))
        assertTrue(ProviderEndpoints.isRankAIHost("  https://api.rankai.rankchord.com/v1 "))
        assertTrue(ProviderEndpoints.isAnthropicOfficialHost("  https://api.anthropic.com/v1/messages  "))
        assertTrue(ProviderEndpoints.isOpenAIOfficialHost("  https://api.openai.com/v1  "))

        // 1. OFFICIAL
        assertEquals(
            AnthropicWireMode.OFFICIAL,
            ProviderEndpoints.resolveAnthropicMode("  https://api.anthropic.com/v1/messages ", useAccount = false),
        )
        assertEquals(
            "https://api.anthropic.com/v1/messages",
            ProviderEndpoints.resolveAnthropicEndpoint("  https://api.anthropic.com/v1/messages ", false, "messages"),
        )

        // 2. DEEPSEEK_EXT (account, RankAI free, DeepSeek/RankAI hosts, or explicit /anthropic path)
        assertEquals(
            AnthropicWireMode.DEEPSEEK_EXT,
            ProviderEndpoints.resolveAnthropicMode("https://api.anthropic.com", useAccount = true),
        )
        assertEquals(
            AnthropicWireMode.DEEPSEEK_EXT,
            ProviderEndpoints.resolveAnthropicMode("https://custom.example.com", useAccount = false, isRankAiFree = true),
        )
        assertEquals(
            AnthropicWireMode.DEEPSEEK_EXT,
            ProviderEndpoints.resolveAnthropicMode("https://gateway.example.com/anthropic/v1", useAccount = false),
        )
        assertEquals(
            "https://gateway.example.com/anthropic/v1/messages",
            ProviderEndpoints.resolveAnthropicEndpoint("https://gateway.example.com/anthropic", false, "messages"),
        )

        // 3. STANDARD_PROXY (preserves custom base path like /api/v1 without injecting /anthropic)
        assertEquals(
            AnthropicWireMode.STANDARD_PROXY,
            ProviderEndpoints.resolveAnthropicMode("https://openrouter.ai/api/v1", useAccount = false),
        )
        assertEquals(
            "https://openrouter.ai/api/v1/messages",
            ProviderEndpoints.resolveAnthropicEndpoint("https://openrouter.ai/api/v1", false, "messages"),
        )
        assertEquals(
            "https://oneapi.example.com/v1/messages",
            ProviderEndpoints.resolveAnthropicEndpoint("https://oneapi.example.com", false, "messages"),
        )
    }

    /** 验证 `verifyApiKey` 对标准第三方 Anthropic 代理豁免 `/models` 404/405，但对 401 或官方 Anthropic 404 严格抛错。 */
    @Test
    fun verifyApiKeyExempts404And405OnlyOnStandardProxyWhileRejecting401AndOfficial404() = runBlocking {
        fun clientReturning(status: Int): AiStreamClient {
            val quick = OkHttpClient.Builder().addInterceptor { chain ->
                Response.Builder()
                    .request(chain.request())
                    .protocol(Protocol.HTTP_1_1)
                    .code(status)
                    .message("fixture")
                    .header("Content-Type", "application/json")
                    .body("""{"error":{"message":"status $status"}}""".toResponseBody("application/json".toMediaType()))
                    .build()
            }.build()
            return AiStreamClient(null, quick) { quick }
        }

        // STANDARD_PROXY 404 & 405 succeed
        clientReturning(404).verifyApiKey(ApiProtocol.ANTHROPIC, "https://openrouter.ai/api/v1", "test-key")
        clientReturning(405).verifyApiKey(ApiProtocol.ANTHROPIC, "https://oneapi.example.com", "test-key")

        // STANDARD_PROXY 401 still throws 401
        val proxy401 = assertThrows(AiStreamException::class.java) {
            runBlocking { clientReturning(401).verifyApiKey(ApiProtocol.ANTHROPIC, "https://oneapi.example.com", "test-key") }
        }
        assertEquals(401, proxy401.httpStatus)

        // OFFICIAL 404 still throws 404
        val official404 = assertThrows(AiStreamException::class.java) {
            runBlocking { clientReturning(404).verifyApiKey(ApiProtocol.ANTHROPIC, "https://api.anthropic.com", "test-key") }
        }
        assertEquals(404, official404.httpStatus)
    }

    /** 验证官方与第三方代理 Anthropic 请求体绝不混入 DeepSeek 私有字段，显式携带 `max_tokens` 与 `anthropic-version`，且官方开启搜索时挂载 `web_search_20250305`。 */
    @Test
    fun officialAndProxyAnthropicPayloadsIsolateDeepSeekExtensionsAndAttachOfficialWebSearch() {
        val officialParams = StreamChatParams(
            protocol = ApiProtocol.ANTHROPIC,
            baseUrl = "https://api.anthropic.com",
            secret = "test-official-key",
            useAccount = false,
            model = "claude-sonnet-4-20250514",
            systemPrompt = "",
            history = emptyList(),
            compactions = null,
            question = ChatMessage(role = "user", content = "search latest news"),
            thinkingEnabled = true,
            searchEnabled = true,
            latestReminder = "2026-12-17,Thursday,Beijing,Android,Chinese",
        )
        val (officialReq, officialBody) = captureRequest(officialParams)
        assertEquals("https://api.anthropic.com/v1/messages", officialReq.url.toString())
        assertEquals("2023-06-01", officialReq.header("anthropic-version"))
        assertEquals("test-official-key", officialReq.header("x-api-key"))
        assertEquals(8192, officialBody.getInt("max_tokens"))
        assertFalse(officialBody.has("safety_check"))
        assertFalse(officialBody.has("system"))
        assertEquals("enabled", officialBody.getJSONObject("thinking").getString("type"))
        assertEquals(4096, officialBody.getJSONObject("thinking").getInt("budget_tokens"))
        val tools = officialBody.getJSONArray("tools")
        assertEquals(1, tools.length())
        assertEquals("web_search_20250305", tools.getJSONObject(0).getString("type"))
        assertEquals("web_search", tools.getJSONObject(0).getString("name"))
        val officialMessages = officialBody.getJSONArray("messages")
        for (i in 0 until officialMessages.length()) {
            assertNotEquals("latest_reminder", officialMessages.getJSONObject(i).getString("role"))
        }

        val proxyParams = officialParams.copy(
            baseUrl = "https://openrouter.ai/api/v1",
            thinkingEnabled = false,
            searchEnabled = true,
        )
        val (proxyReq, proxyBody) = captureRequest(proxyParams)
        assertEquals("https://openrouter.ai/api/v1/messages", proxyReq.url.toString())
        assertEquals("2023-06-01", proxyReq.header("anthropic-version"))
        assertEquals(8192, proxyBody.getInt("max_tokens"))
        assertFalse(proxyBody.has("safety_check"))
        assertFalse(proxyBody.has("tools"))
        assertFalse(proxyBody.has("system"))
    }

    /** 验证 `AnthropicStreamDecoder` 累积 `input_json_delta` 回填官方 `web_search` 查询词，并完整保留 `pause_turn`、`stop_sequence` 与 `message_delta` 输出 Token 数。 */
    @Test
    fun anthropicDecoderAccumulatesInputJsonDeltaQueriesAndPreservesPauseTurnStopSequence() {
        val sse = """
            event: message_start
            data: {"type":"message_start","message":{"usage":{"input_tokens":120,"cache_creation_input_tokens":0,"cache_read_input_tokens":30,"output_tokens":1}}}

            event: content_block_start
            data: {"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"srvtoolu_01","name":"web_search","input":{}}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"que"}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"ry\":\"Claude 4 web search\"}"}}

            event: content_block_stop
            data: {"type":"content_block_stop","index":0}

            event: message_delta
            data: {"type":"message_delta","delta":{"stop_reason":"pause_turn"},"usage":{"output_tokens":45}}

            event: message_stop
            data: {"type":"message_stop"}

        """.trimIndent()

        val events = mutableListOf<StreamEvent>()
        AnthropicStreamDecoder.decode(sse.byteInputStream(), wantsTitle = false, emit = events::add)

        val toolStarts = events.filterIsInstance<StreamEvent.BlockStart>()
        assertEquals(1, toolStarts.size)
        val toolBlock = toolStarts.single().block as ReplyBlock.ServerToolUse
        assertEquals("srvtoolu_01", toolBlock.info.id)
        assertEquals(listOf("Claude 4 web search"), toolBlock.info.queries)
        assertTrue(events.any { it is StreamEvent.BlockStop && it.index == 0 })

        val usages = events.filterIsInstance<StreamEvent.Usage>()
        assertEquals(150, usages.first().inputTokens)
        assertEquals(45, usages.last().outputTokens)

        val meta = events.filterIsInstance<StreamEvent.Meta>().single()
        assertEquals("pause_turn", meta.stopReason)

        // Verify stop_sequence preservation + title eligibility
        val stopSeqSse = """
            event: message_delta
            data: {"type":"message_delta","delta":{"stop_reason":"stop_sequence","title":"自动标题"}}

            event: message_stop
            data: {"type":"message_stop"}

        """.trimIndent()
        val stopSeqEvents = mutableListOf<StreamEvent>()
        AnthropicStreamDecoder.decode(stopSeqSse.byteInputStream(), wantsTitle = true, emit = stopSeqEvents::add)
        val stopSeqMeta = stopSeqEvents.filterIsInstance<StreamEvent.Meta>().single()
        assertEquals("stop_sequence", stopSeqMeta.stopReason)
        assertEquals("自动标题", stopSeqMeta.title)
    }

    /** 验证 AOSP `org.json` 环境下 `ProviderErrors` 与三大协议 SSE 解码器对显式 JSON `null` 彻底免疫（绝不输出 `"null"`），且 Gemini 新安全/未知终止原因正确分类。 */
    @Test
    fun aospOrgJsonNullSafetyAcrossProviderErrorsAndAllThreeStreamDecoders() {
        // Confirm AOSP android-json behavior is active in unit test runtime
        assertEquals("null", JSONObject("""{"k":null}""").optString("k"))

        // 1. ProviderErrors skips nested null error.message to find outer context-length message
        val nestedNullErr = classifyHttpError(
            400,
            """{"error":{"message":null},"message":"This model's maximum context length is 65536 tokens"}""",
            ApiProtocol.OPENAI,
        )
        assertTrue(nestedNullErr.sizeRejected)

        // 2. AnthropicStreamDecoder ignores null text/thinking deltas
        val anthropicNullSse = """
            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":null}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":null}}

            event: content_block_delta
            data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"正常文本"}}

            event: message_delta
            data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}

            event: message_stop
            data: {"type":"message_stop"}

        """.trimIndent()
        val anthropicEvents = mutableListOf<StreamEvent>()
        AnthropicStreamDecoder.decode(anthropicNullSse.byteInputStream(), false, anthropicEvents::add)
        assertTrue(anthropicEvents.filterIsInstance<StreamEvent.ThinkingDelta>().isEmpty())
        assertEquals(listOf("正常文本"), anthropicEvents.filterIsInstance<StreamEvent.TextDelta>().map { it.text })

        // 3. OpenAIStreamDecoder falls back to srvtoolu_oai_<index> when tool id is JSON null and ignores null citations/content
        val openAiNullSse = """
            data: {"choices":[{"server_tool_event":{"type":"call_started","call":{"id":null,"index":0,"type":"deepseek_web_search","action":{"type":"search","queries":["q1",null]}}}}]}

            data: {"choices":[{"server_tool_event":{"type":"call_started","call":{"id":null,"index":1,"type":"deepseek_web_search","action":{"type":"search","queries":["q2"]}}}}]}

            data: {"choices":[{"server_tool_event":{"type":"call_completed","call":{"id":null,"index":0,"sources":[{"url":null,"title":null},{"url":"https://ok.example.com","title":null}]}}}]}

            data: {"choices":[{"delta":{"content":null,"reasoning_content":null}}]}

            data: {"choices":[{"delta":{"content":"回答"},"finish_reason":"stop"}]}

            data: [DONE]

        """.trimIndent()
        val openAiEvents = mutableListOf<StreamEvent>()
        OpenAIStreamDecoder.decode(openAiNullSse.byteInputStream(), openAiEvents::add)
        val startedTools = openAiEvents.filterIsInstance<StreamEvent.BlockStart>()
            .map { it.block }
            .filterIsInstance<ReplyBlock.ServerToolUse>()
        assertEquals(listOf("srvtoolu_oai_0", "srvtoolu_oai_1"), startedTools.map { it.info.id })
        assertEquals(listOf("q1"), startedTools[0].info.queries)
        val searchRes = openAiEvents.filterIsInstance<StreamEvent.BlockStart>()
            .map { it.block }
            .filterIsInstance<ReplyBlock.WebSearchResult>()
            .single()
        assertEquals("srvtoolu_oai_0", searchRes.toolUseId)
        assertEquals(1, searchRes.items.size)
        assertEquals("https://ok.example.com", searchRes.items.single().url)
        assertEquals("https://ok.example.com", searchRes.items.single().title)
        assertEquals(listOf("回答"), openAiEvents.filterIsInstance<StreamEvent.TextDelta>().map { it.text })

        // 4. GeminiStreamDecoder maps new safety finishReasons to refusal, ignores UNSPECIFIED, and maps OTHER/LANGUAGE to end_turn
        for (safetyReason in listOf("IMAGE_SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "IMAGE_PROHIBITED_CONTENT", "RECITATION", "SAFETY")) {
            val gEvents = mutableListOf<StreamEvent>()
            val gSse = """data: {"candidates":[{"content":{"parts":[{"text":null}]},"finishReason":"$safetyReason"}]}""" + "\n\n"
            GeminiStreamDecoder.decode(gSse.byteInputStream(), gEvents::add)
            assertTrue(gEvents.filterIsInstance<StreamEvent.TextDelta>().isEmpty())
            assertEquals("refusal", gEvents.filterIsInstance<StreamEvent.Meta>().single().stopReason)
        }
        for (otherTerminal in listOf("OTHER", "LANGUAGE")) {
            val gEvents = mutableListOf<StreamEvent>()
            val gSse = """
                data: {"candidates":[{"content":{"parts":[{"text":"前半段"}]},"finishReason":"FINISH_REASON_UNSPECIFIED"}]}

                data: {"candidates":[{"content":{"parts":[{"text":"后半段"}]},"finishReason":"$otherTerminal"}]}

            """.trimIndent()
            GeminiStreamDecoder.decode(gSse.byteInputStream(), gEvents::add)
            assertEquals("前半段后半段", gEvents.filterIsInstance<StreamEvent.TextDelta>().joinToString("") { it.text })
            assertEquals("end_turn", gEvents.filterIsInstance<StreamEvent.Meta>().single().stopReason)
        }
    }

    /** 验证 R8 类名混淆下基于强类型的 `ConnectionShutdownException` 与 `StreamResetException` 断连重试判定依然精准生效。 */
    @Test
    fun r8SafeHttp2ConnectionShutdownAndStreamResetRetryClassification() {
        val shutdown = ConnectionShutdownException()
        val reset = StreamResetException(ErrorCode.REFUSED_STREAM)
        val wrappedShutdown = IOException(null, ConnectionShutdownException())

        assertTrue(AiStreamClient.isBrokenSocketTransportError(shutdown))
        assertTrue(AiStreamClient.isBrokenSocketTransportError(reset))
        assertTrue(AiStreamClient.isBrokenSocketTransportError(wrappedShutdown))

        assertTrue(AiStreamClient.isPreHeaderSafeSocketRetryable(shutdown))
        assertTrue(AiStreamClient.isPreHeaderSafeSocketRetryable(reset))
        assertTrue(AiStreamClient.isPreHeaderSafeSocketRetryable(wrappedShutdown))
    }

    /** 验证跨协议 `continueReply` 在官方 Anthropic（未签名/已签名思考块）、OpenAI（DeepSeek `prefix` vs 通用端点）与 Gemini 上均构造零 400 合法消息序列。 */
    @Test
    fun crossProtocolContinueReplyPrevents400AcrossAnthropicOpenAiAndGemini() {
        val unsignedPartial = ChatMessage(
            id = "a-unsigned",
            role = "assistant",
            content = "半截小说正文",
            blocks = listOf(
                ReplyBlock.Thinking(text = "未完成且无签名的思考", signature = null),
                ReplyBlock.Text(text = "半截小说正文"),
            ),
            status = ReplyStatus.STOPPED,
        )
        assertTrue(unsignedPartial.canContinueReply)

        // 1a. Official Anthropic + thinkingEnabled + unsigned thinking -> strips unsigned thinking & appends synthetic user prompt
        val (_, officialUnsignedBody) = captureRequest(
            StreamChatParams(
                protocol = ApiProtocol.ANTHROPIC,
                baseUrl = "https://api.anthropic.com",
                secret = "k",
                useAccount = false,
                model = "claude-sonnet-4-20250514",
                systemPrompt = "",
                history = emptyList(),
                compactions = null,
                question = ChatMessage(role = "user", content = "写一章"),
                prefixReply = unsignedPartial,
                thinkingEnabled = true,
            )
        )
        val officialUnsignedMsgs = officialUnsignedBody.getJSONArray("messages")
        assertEquals(3, officialUnsignedMsgs.length())
        assertEquals("user", officialUnsignedMsgs.getJSONObject(0).getString("role"))
        val midAssistant = officialUnsignedMsgs.getJSONObject(1)
        assertEquals("assistant", midAssistant.getString("role"))
        assertEquals(1, midAssistant.getJSONArray("content").length())
        assertEquals("text", midAssistant.getJSONArray("content").getJSONObject(0).getString("type"))
        assertEquals("user", officialUnsignedMsgs.getJSONObject(2).getString("role"))

        // 1b. Official Anthropic + thinkingEnabled + signed thinking -> keeps signed thinking at index 0 AND
        // appends a synthetic user continuation turn (standard Anthropic rejects any assistant prefill under extended thinking).
        val signedPartial = unsignedPartial.copy(
            blocks = listOf(
                ReplyBlock.Thinking(text = "完整签名思考", signature = "sig_valid_123"),
                ReplyBlock.Text(text = "半截小说正文"),
            )
        )
        val (_, officialSignedBody) = captureRequest(
            StreamChatParams(
                protocol = ApiProtocol.ANTHROPIC,
                baseUrl = "https://api.anthropic.com",
                secret = "k",
                useAccount = false,
                model = "claude-sonnet-4-20250514",
                systemPrompt = "",
                history = emptyList(),
                compactions = null,
                question = ChatMessage(role = "user", content = "写一章"),
                prefixReply = signedPartial,
                thinkingEnabled = true,
            )
        )
        val officialSignedMsgs = officialSignedBody.getJSONArray("messages")
        assertEquals(3, officialSignedMsgs.length())
        val prefillBlocks = officialSignedMsgs.getJSONObject(1).getJSONArray("content")
        assertEquals("thinking", prefillBlocks.getJSONObject(0).getString("type"))
        assertEquals("sig_valid_123", prefillBlocks.getJSONObject(0).getString("signature"))
        assertEquals("text", prefillBlocks.getJSONObject(1).getString("type"))
        val signedContinuation = officialSignedMsgs.getJSONObject(2)
        assertEquals("user", signedContinuation.getString("role"))
        assertTrue(signedContinuation.getString("content").isNotBlank())

        // 2a. OpenAI on DeepSeek -> trailing assistant with "prefix": true
        val (_, dsOpenAiBody) = captureRequest(
            StreamChatParams(
                protocol = ApiProtocol.OPENAI,
                baseUrl = "https://api.deepseek.com/v1",
                secret = "k",
                useAccount = false,
                model = "deepseek-chat",
                systemPrompt = "sys",
                history = emptyList(),
                compactions = null,
                question = ChatMessage(role = "user", content = "写一章"),
                prefixReply = unsignedPartial,
            )
        )
        val dsMsgs = dsOpenAiBody.getJSONArray("messages")
        val dsLast = dsMsgs.getJSONObject(dsMsgs.length() - 1)
        assertEquals("assistant", dsLast.getString("role"))
        assertTrue(dsLast.getBoolean("prefix"))

        // 2b. OpenAI on generic endpoint -> partial assistant (no "prefix") + trailing synthetic user turn
        val (_, genericOpenAiBody) = captureRequest(
            StreamChatParams(
                protocol = ApiProtocol.OPENAI,
                baseUrl = "https://api.openai.com/v1",
                secret = "k",
                useAccount = false,
                model = "gpt-4o",
                systemPrompt = "sys",
                history = emptyList(),
                compactions = null,
                question = ChatMessage(role = "user", content = "写一章"),
                prefixReply = unsignedPartial,
            )
        )
        val genMsgs = genericOpenAiBody.getJSONArray("messages")
        val genPrev = genMsgs.getJSONObject(genMsgs.length() - 2)
        val genLast = genMsgs.getJSONObject(genMsgs.length() - 1)
        assertEquals("assistant", genPrev.getString("role"))
        assertFalse(genPrev.has("prefix"))
        assertEquals("user", genLast.getString("role"))

        // 3. Gemini -> partial "model" turn followed by synthetic "user" turn (never ending with "model")
        val (_, geminiBody) = captureRequest(
            StreamChatParams(
                protocol = ApiProtocol.GEMINI,
                baseUrl = "https://generativelanguage.googleapis.com",
                secret = "k",
                useAccount = false,
                model = "gemini-2.5-pro",
                systemPrompt = "sys",
                history = emptyList(),
                compactions = null,
                question = ChatMessage(role = "user", content = "写一章"),
                prefixReply = unsignedPartial,
            )
        )
        val gemContents = geminiBody.getJSONArray("contents")
        assertEquals(3, gemContents.length())
        assertEquals("user", gemContents.getJSONObject(0).getString("role"))
        assertEquals("model", gemContents.getJSONObject(1).getString("role"))
        assertEquals("user", gemContents.getJSONObject(2).getString("role"))
    }

    /** 验证 `RankChordAccountService` 在离线 `IOException` 时不记录 `lastExchangeAttempt` 锁死 60 秒重试窗口，且 `uploadAvatar` 统一映射为 `RankChordApiException`。 */
    @Test
    fun rankChordAccountServiceTransientIoDoesNotLockOutManagedKeyRetryAndMapsUploadAvatarIo() = runBlocking {
        val attempts = AtomicInteger(0)
        val service = RankChordAccountService {
            OkHttpClient.Builder().addInterceptor { chain ->
                val n = attempts.incrementAndGet()
                val path = chain.request().url.encodedPath
                if (path.endsWith("/avatar")) {
                    throw SocketTimeoutException("avatar upload timed out")
                }
                if (n == 1) {
                    throw UnknownHostException("offline")
                }
                Response.Builder()
                    .request(chain.request())
                    .protocol(Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .header("Content-Type", "application/json")
                    .body(
                        """{"api_key":"managed-personal-key","key_id":"kid-1","app_daily_quota_mode":null}"""
                            .toResponseBody("application/json".toMediaType())
                    )
                    .build()
            }.build()
        }

        val signedIn = AppSettings(
            authMode = AuthMode.RANKAI_FREE,
            rcUser = RankChordAccountUser(id = "user-1", nickname = "Tester"),
            rcAccessToken = "valid-access-token",
            rcRefreshToken = "valid-refresh-token",
            rcAccessExpiresAtSec = (System.currentTimeMillis() / 1000L) + 3600L,
            rcDeviceId = "dev-1",
        )

        // 1st call fails offline before receiving any HTTP response -> mapped to RankChordApiException
        val offlineErr = assertThrows(RankChordApiException::class.java) {
            runBlocking { service.exchangeManagedRankAIKey({ signedIn }, {}, {}, force = false) }
        }
        assertEquals("network_offline", offlineErr.code)

        // Immediate 2nd call (force = false) MUST NOT be locked out by 60s throttle!
        val exchanged = service.exchangeManagedRankAIKey({ signedIn }, {}, {}, force = false)
        assertNotNull(exchanged)
        assertEquals("managed-personal-key", exchanged!!.apiKey)
        assertEquals("kid-1", exchanged.keyId)
        assertEquals("unlimited", exchanged.dailyQuotaMode)

        // Immediate 3rd call (force = false) IS throttled within 60s after HTTP response was received
        assertNull(service.exchangeManagedRankAIKey({ signedIn }, {}, {}, force = false))
        assertEquals(2, attempts.get())

        // uploadAvatar routes IOException through executeHttp -> RankChordApiException("network_timeout")
        val avatarErr = assertThrows(RankChordApiException::class.java) {
            runBlocking { service.uploadAvatar(byteArrayOf(1, 2, 3), { signedIn }, {}, {}) }
        }
        assertEquals("network_timeout", avatarErr.code)
    }
}
