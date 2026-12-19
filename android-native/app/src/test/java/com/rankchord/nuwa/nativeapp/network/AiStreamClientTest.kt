package com.rankchord.nuwa.nativeapp.network

import android.content.ContextWrapper
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLException

/**
 * 多协议 AI 流式传输客户端（[AiStreamClient]）端点归一化、SSE 解析、Anthropic 历史块重组与断线重试策略单元测试套件。
 *
 * - **模块职责**：验证 OpenAI / Gemini / Anthropic 三大协议 URL 归一化、服务端文件 `providerScope` 密钥与主机隔离、OpenAI 联网搜索模式无环降级状态机、OpenAI SSE 服务端工具事件（`call_started`/`call_completed` 索引回退匹配与多帧 `search_results` 累加）、Anthropic 助手历史消息块构建（省略历史思考块时保留段落双换行、有签名/无签名 `read_link` 网页读取块处理、前缀续写空思考块防多余空行）、响应头前陈旧连接安全重试判定、粘连 `[DONE]` 帧解析及中途断流可续写（`canContinueReply`）状态。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [AiStreamClient] 及其配套解码器与消息模型属性。
 * - **核心约束**：
 *   1. 联网搜索降级链（`DEEPSEEK_TOOLS -> OPENAI_WEB_SEARCH_OPTIONS -> NONE`）必须单向收敛至 `NONE`，严禁出现死循环乒乓重试。
 *   2. 仅响应头到达前的陈旧连接复位/EOF 允许自动安全重发；读超时、TLS 握手失败、DNS 失败及主动取消严禁自动重试。
 */
class AiStreamClientTest {

    /** 验证 OpenAI 兼容端点解析支持纯域名、带 `/v1/`、智谱 `/api/paas/v4`、完整 `/v2/chat/completions` 及自定义子路径（如 `"files"`）。 */
    @Test
    fun resolveOpenAIEndpoint_handlesOriginsPathsAndFullUrls() {
        assertEquals(
            "https://api.deepseek.com/v1/chat/completions",
            AiStreamClient.resolveOpenAIEndpoint("https://api.deepseek.com"),
        )
        assertEquals(
            "https://api.deepseek.com/v1/chat/completions",
            AiStreamClient.resolveOpenAIEndpoint("https://api.deepseek.com/v1/"),
        )
        assertEquals(
            "https://open.bigmodel.cn/api/paas/v4/chat/completions",
            AiStreamClient.resolveOpenAIEndpoint("https://open.bigmodel.cn/api/paas/v4"),
        )
        assertEquals(
            "https://custom.example.com/v2/chat/completions",
            AiStreamClient.resolveOpenAIEndpoint("https://custom.example.com/v2/chat/completions"),
        )
        assertEquals(
            "https://rankai.rankchord.com/v1/files",
            AiStreamClient.resolveOpenAIEndpoint("https://rankai.rankchord.com/v1", "files"),
        )
    }

    /** 验证 Gemini 流式地址自动补齐 `/v1beta/models/<default-or-clean-model>:streamGenerateContent?alt=sse` 并剥离冗余前缀与旧后缀。 */
    @Test
    fun resolveGeminiStreamUrl_appendsV1BetaAndStripsTail() {
        assertEquals(
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-flash-latest:streamGenerateContent?alt=sse",
            AiStreamClient.resolveGeminiStreamUrl("https://generativelanguage.googleapis.com", ""),
        )
        assertEquals(
            "https://proxy.example.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
            AiStreamClient.resolveGeminiStreamUrl(
                "https://proxy.example.com/v1beta/models/gemini-2.5-pro:streamGenerateContent",
                "models/gemini-2.5-pro",
            ),
        )
    }

    /** 验证 Anthropic 端点归一化区分官方主机、DeepSeek `/anthropic` 兼容路径以及账号模式强制锁定官方 DeepSeek 主机。 */
    @Test
    fun resolveAnthropicEndpoint_normalizesDeepSeekAndOfficialHosts() {
        assertEquals(
            "https://api.anthropic.com/v1/messages",
            AiStreamClient.resolveAnthropicEndpoint("https://api.anthropic.com", useAccount = false, path = "messages"),
        )
        assertEquals(
            "https://api.deepseek.com/anthropic/v1/messages",
            AiStreamClient.resolveAnthropicEndpoint("https://api.deepseek.com/anthropic", useAccount = false, path = "messages"),
        )
        assertEquals(
            "https://api.deepseek.com/anthropic/v1/messages",
            AiStreamClient.resolveAnthropicEndpoint("https://ignored.example.com", useAccount = true, path = "messages"),
        )
    }

    /** 验证 `providerScope` 基于协议、主机与密钥指纹生成确定性隔离域，禁止跨密钥复用服务端 `file_id`。 */
    @Test
    fun providerScope_isolatesSecretsAndHostsDeterministically() {
        val scopeA = AiStreamClient.providerScope(ApiProtocol.OPENAI, "https://rankai.rankchord.com/v1", "sk-aaa", false)
        val scopeB = AiStreamClient.providerScope(ApiProtocol.OPENAI, "https://rankai.rankchord.com/v1", "sk-bbb", false)
        val scopeAccount = AiStreamClient.providerScope(ApiProtocol.ANTHROPIC, "https://api.deepseek.com", "tok-123", true)

        assertNotEquals(scopeA, scopeB)
        assertTrue(scopeAccount.startsWith("dsh:https://api.deepseek.com:"))
        assertTrue(AiStreamClient.isServerIdUsable("file-1", scopeA, scopeA, isOpenAI = true))
        assertFalse(AiStreamClient.isServerIdUsable("file-1", scopeA, scopeB, isOpenAI = true))
        assertFalse(AiStreamClient.isServerIdUsable("", scopeA, scopeA, isOpenAI = true))
    }

    /** 验证 OpenAI 联网搜索能力按主机与模型选型，并在代理网关拒绝后单向降级直至 `OpenAISearchMode.NONE` 终止。 */
    @Test
    fun capabilityFallbacks_followHostRulesAndNeverLoop() {
        val client = AiStreamClient()
        assertEquals(OpenAISearchMode.DEEPSEEK_TOOLS, client.openAISearchModeFor("https://rankai.rankchord.com/v1", "deepseek-chat"))
        assertEquals(OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS, client.openAISearchModeFor("https://api.openai.com/v1", "gpt-4o"))
        assertEquals(
            OpenAISearchMode.NONE,
            client.nextOpenAISearchFallback("https://api.deepseek.com", OpenAISearchMode.DEEPSEEK_TOOLS, setOf(OpenAISearchMode.DEEPSEEK_TOOLS)),
        )
        val firstFallback = client.nextOpenAISearchFallback(
            "https://rankai.rankchord.com/v1",
            OpenAISearchMode.DEEPSEEK_TOOLS,
            setOf(OpenAISearchMode.DEEPSEEK_TOOLS),
        )
        assertEquals(OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS, firstFallback)
        // Second fallback MUST terminate at NONE rather than ping-ponging back to DEEPSEEK_TOOLS!
        val secondFallback = client.nextOpenAISearchFallback(
            "https://rankai.rankchord.com/v1",
            firstFallback,
            setOf(OpenAISearchMode.DEEPSEEK_TOOLS, firstFallback),
        )
        assertEquals(OpenAISearchMode.NONE, secondFallback)
    }

    /** 验证 OpenAI SSE 解析支持通过 `call.index` 关联无显式 ID 的 `call_started`/`call_completed` 工具事件，并跨多帧累积顶层 `search_results` 兜底搜索源。 */
    @Test
    fun parseOpenAISse_matchesIndexFallbackIdHonorsCallCompletedAndAccumulatesFallbackSources() {
        val client = AiStreamClient()
        val sse = """
            data: {"choices":[{"server_tool_event":{"type":"call_started","call":{"index":0,"type":"deepseek_web_search","action":{"type":"search","queries":["影视剧本模板"]}}}}]}

            data: {"choices":[{"server_tool_event":{"type":"call_completed","call":{"index":0,"type":"deepseek_web_search","sources":[{"url":"https://a.example.com/1","title":"模板A"},{"url":"https://b.example.com/2","title":"模板B"}]}}}]}

            data: {"choices":[{"delta":{"content":"参考模板如下。"},"finish_reason":"stop"}]}

            data: [DONE]

        """.trimIndent()
        val events = mutableListOf<StreamEvent>()
        client.parseOpenAISse(ByteArrayInputStream(sse.toByteArray(Charsets.UTF_8))) { events.add(it) }

        val toolUses = events.filterIsInstance<StreamEvent.BlockStart>().map { it.block }.filterIsInstance<ReplyBlock.ServerToolUse>()
        val toolResults = events.filterIsInstance<StreamEvent.BlockStart>().map { it.block }.filterIsInstance<ReplyBlock.WebSearchResult>()
        assertEquals(1, toolUses.size)
        assertEquals(1, toolResults.size)
        assertEquals(toolUses[0].info.id, toolResults[0].toolUseId)
        assertEquals(2, toolResults[0].items.size)

        // Multi-chunk top-level search_results must accumulate instead of dropping chunk 2
        val sseMulti = """
            data: {"search_results":[{"url":"https://one.example.com","title":"One"}],"choices":[{"delta":{"content":"第一段"}}]}

            data: {"search_results":[{"url":"https://two.example.com","title":"Two"}],"choices":[{"delta":{"content":"第二段"},"finish_reason":"stop"}]}

            data: [DONE]

        """.trimIndent()
        val multiEvents = mutableListOf<StreamEvent>()
        client.parseOpenAISse(ByteArrayInputStream(sseMulti.toByteArray(Charsets.UTF_8))) { multiEvents.add(it) }
        val prepended = multiEvents.filterIsInstance<StreamEvent.PrependToolBlocks>().flatMap { it.blocks }
        val synthRes = prepended.filterIsInstance<ReplyBlock.WebSearchResult>()
        assertEquals(1, synthRes.size)
        assertEquals(2, synthRes[0].items.size)
    }

    /** 验证常见底层网络异常（DNS 解析失败、Socket 超时、EOF 断流）映射为可读的本地化中文提示。 */
    @Test
    fun friendlyNetworkErrorMessage_mapsCommonTransportFailures() {
        assertTrue(AiStreamClient.friendlyNetworkErrorMessage(UnknownHostException("api.deepseek.com"), AppLocale.ZH_CN).contains("域名"))
        assertTrue(AiStreamClient.friendlyNetworkErrorMessage(SocketTimeoutException("timeout"), AppLocale.ZH_CN).contains("超时"))
        assertTrue(AiStreamClient.friendlyNetworkErrorMessage(EOFException("eof"), AppLocale.ZH_CN).contains("断开"))
    }

    /** 验证人民币、美元、欧元及微小小数金额的货币符号与精度格式化。 */
    @Test
    fun formatCurrency_handlesCnyUsdAndSmallFractions() {
        assertEquals("¥12.50", AiStreamClient.formatCurrency("CNY", 12.5))
        assertEquals("\$0.0025", AiStreamClient.formatCurrency("USD", 0.0025))
        assertEquals("€3.00", AiStreamClient.formatCurrency("EUR", 3.0))
    }

    /** 验证构建 Anthropic 历史助手块时：被省略的思考块两侧文本自动补齐 `\n\n` 分隔，且带签名的 `read_link` 工具调用与网页正文结果完整保留。 */
    @Test
    fun buildAnthropicAssistantBlocks_preservesDoubleNewlineAcrossOmittedThinkingAndFullReadLinkFields() {
        val client = AiStreamClient()
        val msg = ChatMessage(
            role = "assistant",
            content = "第一段正文第二段正文",
            blocks = listOf(
                ReplyBlock.Text(text = "第一段正文"),
                ReplyBlock.Thinking(text = "中间思考块在历史轮次省略", signature = "sig-think"),
                ReplyBlock.Text(text = "第二段正文"),
                ReplyBlock.ServerToolUse(
                    info = ServerToolUseInfo(
                        id = "srvtoolu_rl_9",
                        name = "deepseek_read_url",
                        kind = "read_link",
                        action = "read_link",
                        url = "https://example.com/article",
                    )
                ),
                ReplyBlock.WebFetchResult(
                    toolUseId = "srvtoolu_rl_9",
                    kind = "read_link",
                    signature = "sig-page-1",
                    result = WebFetchResultInfo(
                        url = "https://example.com/article",
                        title = "示例标题",
                        publishedAt = "2026-05-01",
                        documentText = "网页正文",
                    ),
                ),
                ReplyBlock.Text(text = "第三段总结"),
            ),
        )

        val arr = client.buildAnthropicAssistantBlocks(
            reply = msg,
            isPrefix = false,
            includeThinking = false,
            includeReadLinks = true,
        )
        assertEquals(5, arr.length())
        assertEquals("第一段正文", arr.getJSONObject(0).getString("text"))
        assertEquals("\n\n第二段正文", arr.getJSONObject(1).getString("text"))
        val callObj = arr.getJSONObject(2)
        assertEquals("read_link", callObj.getString("kind"))
        val resObj = arr.getJSONObject(3)
        assertEquals("read_link", resObj.getString("kind"))
        assertEquals("sig-page-1", resObj.getString("signature"))
        val contentObj = resObj.getJSONObject("content")
        assertEquals("2026-05-01", contentObj.getString("published_at"))
        val sourceObj = contentObj.getJSONObject("content").getJSONObject("source")
        assertEquals("text/plain", sourceObj.getString("media_type"))
        assertEquals("网页正文", sourceObj.getString("data"))
        assertEquals("\n\n第三段总结", arr.getJSONObject(4).getString("text"))
    }

    /** 验证前缀续写（`isPrefix = true`）忽略空白无签名思考块且不插入多余 `\n\n`；历史无签名 `read_link` 成对省略工具调用与结果并保持前后正文双换行分隔。 */
    @Test
    fun buildAnthropicAssistantBlocks_handlesEmptyPrefixThinkingAndOmitsUnsignedReadLinksCleanly() {
        val client = AiStreamClient()
        // 1. Prefix continuation with empty thinking block must NOT insert spurious \n\n between adjacent text blocks
        val prefixWithEmptyThink = ChatMessage(
            id = "a-pref",
            role = "assistant",
            blocks = listOf(
                ReplyBlock.Thinking(text = "   ", signature = ""),
                ReplyBlock.Text(text = "前半句"),
                ReplyBlock.Thinking(text = "", signature = null),
                ReplyBlock.Text(text = "后半句"),
            ),
        )
        val prefArr = client.buildAnthropicAssistantBlocks(
            reply = prefixWithEmptyThink,
            isPrefix = true,
            includeThinking = true,
            includeReadLinks = true,
        )
        assertEquals(1, prefArr.length())
        assertEquals("前半句后半句", prefArr.getJSONObject(0).getString("text"))

        // 2. Historical unsigned read_link (missing signature) omits both tool call & result while preserving \n\n across text
        val unsignedReadLinkMsg = ChatMessage(
            id = "a-unsigned",
            role = "assistant",
            blocks = listOf(
                ReplyBlock.Text(text = "引言"),
                ReplyBlock.ServerToolUse(
                    info = ServerToolUseInfo(
                        id = "srvtoolu_unsigned",
                        name = "deepseek_read_url",
                        kind = "read_link",
                        action = "read_link",
                        url = "https://example.com/unsigned",
                    )
                ),
                ReplyBlock.WebFetchResult(
                    toolUseId = "srvtoolu_unsigned",
                    kind = "read_link",
                    signature = null,
                    result = WebFetchResultInfo(url = "https://example.com/unsigned", title = null, documentText = "无签名正文"),
                ),
                ReplyBlock.Text(text = "结论"),
            ),
        )
        val unsignedArr = client.buildAnthropicAssistantBlocks(
            reply = unsignedReadLinkMsg,
            isPrefix = false,
            includeThinking = false,
            includeReadLinks = true,
        )
        assertEquals(2, unsignedArr.length())
        assertEquals("引言", unsignedArr.getJSONObject(0).getString("text"))
        assertEquals("\n\n结论", unsignedArr.getJSONObject(1).getString("text"))
    }

    /** 验证响应头前连接复位重试白名单、零内容与半截断流文案区分、无空行粘连 `data: [DONE]` 正常收尾，以及仅含部分已生成正文的错误消息开启 `canContinueReply`。 */
    @Test
    fun preHeaderSocketRetryPolicy_sseCoalescedDoneAndMidStreamErrorContinue() {
        // 1. Pre-header stale socket failures are retryable; timeouts / TLS / DNS / cancel are NEVER retried
        assertTrue(AiStreamClient.isPreHeaderSafeSocketRetryable(EOFException("\\n not found: limit=0")))
        assertTrue(AiStreamClient.isPreHeaderSafeSocketRetryable(IOException("unexpected end of stream on https://api.deepseek.com/...")))
        assertTrue(AiStreamClient.isPreHeaderSafeSocketRetryable(IOException("stream was reset: REFUSED_STREAM")))
        assertTrue(AiStreamClient.isPreHeaderSafeSocketRetryable(SocketException("Connection reset")))
        assertTrue(AiStreamClient.isPreHeaderSafeSocketRetryable(SocketException("Software caused connection abort")))

        assertFalse(AiStreamClient.isPreHeaderSafeSocketRetryable(SocketTimeoutException("Read timed out")))
        assertFalse(AiStreamClient.isPreHeaderSafeSocketRetryable(SSLException("Handshake failed")))
        assertFalse(AiStreamClient.isPreHeaderSafeSocketRetryable(UnknownHostException("api.deepseek.com")))
        assertFalse(AiStreamClient.isPreHeaderSafeSocketRetryable(IOException("Canceled")))

        // 2. Error copy accurately distinguishes 0-token pre-response drop vs mid-reply drop
        val preMsg = AiStreamClient.friendlyNetworkErrorMessage(EOFException("eof"), AppLocale.ZH_CN, receivedAnyContent = false)
        val midMsg = AiStreamClient.friendlyNetworkErrorMessage(EOFException("eof"), AppLocale.ZH_CN, receivedAnyContent = true)
        assertTrue(preMsg.contains("未能收到服务端响应"))
        assertTrue(midMsg.contains("连接中途意外断开"))

        // 3. Coalesced OpenAI SSE data: JSON + data: [DONE] without blank line must NOT throw InterruptedStream
        val client = AiStreamClient()
        val coalescedSse =
            "data: {\"choices\":[{\"delta\":{\"content\":\"收尾句\"},\"finish_reason\":null}]}\n" +
                "data: [DONE]\n"
        val events = mutableListOf<StreamEvent>()
        client.parseOpenAISse(ByteArrayInputStream(coalescedSse.toByteArray(Charsets.UTF_8))) { events.add(it) }
        val texts = events.filterIsInstance<StreamEvent.TextDelta>().joinToString("") { it.text }
        assertEquals("收尾句", texts)

        // 4. Mid-stream interrupted reply with partial content enables canContinueReply; empty error reply does not
        val partialErrorMsg = ChatMessage(
            id = "a-err-partial",
            role = "assistant",
            content = "已生成的两千字小说前半章",
            blocks = listOf(ReplyBlock.Text(text = "已生成的两千字小说前半章")),
            status = ReplyStatus.ERROR,
            errorMessage = midMsg,
        )
        assertTrue(partialErrorMsg.canContinueReply)

        val emptyErrorMsg = ChatMessage(
            id = "a-err-empty",
            role = "assistant",
            content = "",
            status = ReplyStatus.ERROR,
            errorMessage = preMsg,
        )
        assertFalse(emptyErrorMsg.canContinueReply)
    }

    /**
     * 最终请求报文级验证（OpenAI / Anthropic 代理 / Gemini 三协议）：
     * 当历史尾部重发了规则文档（`writing-rules.txt`），但当前轮携带的大文档在逆序预算分配中耗尽 320K 字符内联上限、
     * 导致尾部规则文档在网络组装阶段被跳过或截断时，实际发往 OkHttp 的最终序列化 JSON 请求体中必须包含顶部
     * `<context_memory title="全局规则与设定原文锚定">` 原文锚定，确保规则不会在最终消息体里丢失。
     */
    @Test
    fun postBudgetWirePayloadRestoresDroppedTailRuleAcrossAllThreeProtocols() = runBlocking {
        val tempRoot = Files.createTempDirectory("nuwa-wire-rule-test").toFile()
        try {
            val fakeContext = object : ContextWrapper(null) {
                override fun getFilesDir(): File = tempRoot
                override fun getCacheDir(): File = tempRoot
            }
            val store = AttachmentStore(fakeContext)
            val ruleMarker = "STRICT_WIRE_RULE_TOKEN_98765_禁止出现现代网络用语"
            val ruleText = "写作规则说明：\n" + "请严格遵守历史设定与语气约束。\n".repeat(160) + "终条铁律：$ruleMarker\n"
            val ruleFile = File(store.filesDirectory, "rule_v1.txt").apply { writeText(ruleText, Charsets.UTF_8) }
            val bigTextA = "A".repeat(159_500)
            val bigFileA = File(store.filesDirectory, "big_a.txt").apply { writeText(bigTextA, Charsets.UTF_8) }
            val bigTextB = "B".repeat(159_500)
            val bigFileB = File(store.filesDirectory, "big_b.txt").apply { writeText(bigTextB, Charsets.UTF_8) }

            val ruleCompacted = FileAttachment(
                id = "rule-r1", name = "writing-rules.txt", size = ruleFile.length(),
                isImage = false, mimeType = "text/plain", localFileName = ruleFile.name,
            )
            val ruleTail = ruleCompacted.copy(id = "rule-r3")
            val bigAttA = FileAttachment(
                id = "big-a", name = "novel-part-1.txt", size = bigFileA.length(),
                isImage = false, mimeType = "text/plain", localFileName = bigFileA.name,
            )
            val bigAttB = FileAttachment(
                id = "big-b", name = "novel-part-2.txt", size = bigFileB.length(),
                isImage = false, mimeType = "text/plain", localFileName = bigFileB.name,
            )

            val history = listOf(
                ChatMessage(id = "u1", role = "user", content = "先记住规则", files = listOf(ruleCompacted), selectedChildId = "a1"),
                ChatMessage(id = "a1", parentId = "u1", role = "assistant", content = "已记住", status = ReplyStatus.DONE, selectedChildId = "u2"),
                ChatMessage(id = "u2", parentId = "a1", role = "user", content = "继续", selectedChildId = "a2"),
                ChatMessage(id = "a2", parentId = "u2", role = "assistant", content = "正文第二段", status = ReplyStatus.DONE, selectedChildId = "u3"),
                ChatMessage(id = "u3", parentId = "a2", role = "user", content = "尾部重发规则", files = listOf(ruleTail), selectedChildId = "a3"),
                ChatMessage(id = "a3", parentId = "u3", role = "assistant", content = "收到规则", status = ReplyStatus.DONE),
            )
            val compactions = listOf(
                CompactionSpan(
                    id = "sp-1", startMessageId = "u1", endMessageId = "a2", coveredRounds = 2,
                    originalTokensEstimate = 1200, summaryTokensEstimate = 80,
                    title = "前两轮记忆", summary = "摘要正文",
                    docTypes = mapOf("rule-r1" to "rule_or_persona"),
                    createdAt = 1L, updatedAt = 2L, source = CompactionSource.MANUAL,
                ),
            )
            val currentQuestion = ChatMessage(
                id = "u4", parentId = "a3", role = "user",
                content = "结合两个大文档继续写下一幕",
                files = listOf(bigAttA, bigAttB),
            )

            fun runAndCaptureWireBody(protocol: ApiProtocol, baseUrl: String, ssePayload: String): String {
                var captured = ""
                val client = AiStreamClient(store) {
                    OkHttpClient.Builder()
                        .addInterceptor { chain ->
                            val req = chain.request()
                            val buf = Buffer()
                            req.body?.writeTo(buf)
                            captured = buf.readUtf8()
                            Response.Builder()
                                .request(req)
                                .protocol(Protocol.HTTP_1_1)
                                .code(200)
                                .message("OK")
                                .header("Content-Type", "text/event-stream")
                                .body(ssePayload.toResponseBody("text/event-stream".toMediaType()))
                                .build()
                        }
                        .build()
                }
                runBlocking {
                    client.streamChat(
                        StreamChatParams(
                            protocol = protocol,
                            baseUrl = baseUrl,
                            secret = "sk-test-wire",
                            useAccount = false,
                            model = "test-model",
                            systemPrompt = "",
                            history = history,
                            compactions = compactions,
                            question = currentQuestion,
                            openAIForceInlineFallback = true,
                        ),
                    ).collect()
                }
                return captured
            }

            val openAiWire = runAndCaptureWireBody(
                ApiProtocol.OPENAI,
                "https://proxy.example.com/v1",
                "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
            )
            assertTrue("OpenAI wire JSON must re-anchor dropped tail rule", openAiWire.contains(ruleMarker))
            assertTrue("OpenAI wire JSON must include top rule-anchor tag", openAiWire.contains("全局规则与设定原文锚定"))

            val anthropicWire = runAndCaptureWireBody(
                ApiProtocol.ANTHROPIC,
                "https://proxy.example.com",
                "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10}}}\n\n" +
                    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" +
                    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
            )
            assertTrue("Anthropic proxy wire JSON must re-anchor dropped tail rule", anthropicWire.contains(ruleMarker))
            assertTrue("Anthropic proxy wire JSON must include top rule-anchor tag", anthropicWire.contains("全局规则与设定原文锚定"))

            val geminiWire = runAndCaptureWireBody(
                ApiProtocol.GEMINI,
                "https://generativelanguage.googleapis.com",
                "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"ok\"}]},\"finishReason\":\"STOP\"}]}\n\n",
            )
            assertTrue("Gemini wire JSON must re-anchor dropped tail rule", geminiWire.contains(ruleMarker))
            assertTrue("Gemini wire JSON must include top rule-anchor tag", geminiWire.contains("全局规则与设定原文锚定"))
        } finally {
            tempRoot.deleteRecursively()
        }
    }
}
