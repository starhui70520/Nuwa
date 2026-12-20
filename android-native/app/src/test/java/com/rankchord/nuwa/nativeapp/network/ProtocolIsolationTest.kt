package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/**
 * 跨协议请求体隔离、Token 用量解析、文件引用域指纹（[FileReferenceScope]）与渠道密钥边界单元测试。
 *
 * - **模块职责**：验证各协议流式请求序列化与响应解码的隔离边界：
 *   1. OpenAI 请求默认携带 `stream_options.include_usage = true`，网关显式报 `unsupported parameter: stream_options`（400/422 且在有界长度内）时按主机记忆降级且后续请求不再重复试错；
 *   2. 流式 `usage` 帧遇到后续 `null`/负数/非法字符串时不覆盖为虚假的 `0`，而真实的 `cached_tokens: 0` 被准确保留（仅在非法时回退 `prompt_cache_hit_tokens`）；
 *   3. `latestReminder` 环境提醒在所有协议中仅投影一次且绝不污染原 `ChatMessage.content`；
 *   4. 旧版无 `serverIdScope` 的文件引用与新版带 UTF-8 密钥指纹的 `FileReferenceScope` 严格限制在原协议与安全 HTTPS 主机内，严禁跨渠道/跨协议串用密钥或凭据。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [AiStreamClient]、[OpenAIStreamDecoder]、[FileReferenceScope]、[ProviderRequests]、[InputRejections] 与 [AppSettings.effectiveSecret]。
 * - **核心约束**：显式选中某一认证渠道（如 `RANKAI_FREE` 或 `DEEPSEEK_ACCOUNT`）但该渠道缺凭据时，`effectiveSecret` 必须为空，严禁借用 `apiKey` 字段发起请求。
 */
class ProtocolIsolationTest {
    private val reminder = "2026-01-12,Monday,TestCity,Android,English"
    /** 构造携带环境时间/地点提醒（`latestReminder`）的指定协议流式请求参数。 */
    private fun params(protocol: ApiProtocol, endpoint: String = "https://offline.invalid/v1") =
        StreamChatParams(
            protocol, endpoint, "sample", false, "test", "stable system", emptyList(), null,
            ChatMessage(role = "user", content = "current message"),
            latestReminder = reminder,
        )

    /** 通过离线 OkHttp 拦截器捕获序列化后的完整请求 JSON 对象（不产生任何真实 Socket 连接）。 */
    private fun body(params: StreamChatParams): JSONObject {
        var body: JSONObject? = null
        val client = AiStreamClient(null) {
            OkHttpClient.Builder().addInterceptor { chain ->
                val buffer = Buffer()
                chain.request().body!!.writeTo(buffer)
                body = JSONObject(buffer.readUtf8())
                error("captured, no transport")
            }.build()
        }
        val failure = runCatching { runBlocking { client.streamChat(params).collect() } }.exceptionOrNull()
        return checkNotNull(body) { failure?.javaClass?.name.orEmpty() }
    }

    /** 验证 OpenAI 协议请求体默认注入 `stream_options.include_usage = true`。 */
    @Test fun streamingUsageRequested() {
        val request = body(params(ApiProtocol.OPENAI, "https://api.openai.com"))
        assertTrue(request.optJSONObject("stream_options")?.optBoolean("include_usage") == true)
    }

    /** 压缩调用可显式使用低温度，普通聊天参数仍不携带该字段。 */
    @Test fun optionalSamplingTemperatureIsScopedToCall() {
        assertFalse(body(params(ApiProtocol.OPENAI, "https://api.openai.com")).has("temperature"))
        val request = body(params(ApiProtocol.OPENAI, "https://api.openai.com").copy(samplingTemperature = 0.15))
        assertEquals(0.15, request.optDouble("temperature"), 0.0001)
    }

    /** 验证后续 SSE chunk 中出现 `null`、非数字字符串或负数 `prompt_tokens` 时不会错误发射 0 覆盖真实输入用量，而合法的 `completion_tokens: 0` 正常保留。 */
    @Test fun subsequentNullsAndInvalidNumbersDoNotPublishZero() {
        val stream = """
            data: {"usage":{"prompt_tokens":4500,"completion_tokens":7},"choices":[]}

            data: {"usage":{"prompt_tokens":null,"completion_tokens":"unknown"},"choices":[]}

            data: {"usage":{"prompt_tokens":-1,"completion_tokens":0},"choices":[]}

            data: [DONE]

        """.trimIndent()
        val events = mutableListOf<StreamEvent>()
        AiStreamClient().parseOpenAISse(stream.byteInputStream()) { events.add(it) }
        val usage = events.filterIsInstance<StreamEvent.Usage>()
        assertEquals(listOf(4500), usage.mapNotNull { it.inputTokens })
        assertEquals(listOf(7, 0), usage.mapNotNull { it.outputTokens })
    }

    /** 验证所有协议均将 `latestReminder` 准确投影进线上请求体恰好一次，同时保持原始提问模型 `question.content` 不被篡改。 */
    @Test fun selectedCurrentReminderIsProjectedWithoutMutatingTheSavedQuestion() {
        for (protocol in ApiProtocol.entries) {
            val p = params(protocol, if (protocol == ApiProtocol.ANTHROPIC) "https://api.anthropic.com" else "https://offline.invalid")
            val payload = body(p)
            assertEquals(protocol.key, 1, payload.toString().split("TestCity").size - 1)
            assertEquals("current message", p.question.content)
            assertFalse(body(p.copy(latestReminder = null)).toString().contains("TestCity"))
        }
    }

    /** 验证缺少历史 `serverIdScope` 的旧版文件引用仅在 `https://api.deepseek.com` 官方 HTTPS 域下允许失效续期，拒绝第三方域名或明文 HTTP。 */
    @Test fun unknownLegacyReferenceCanOnlyBeRetriedWhereItCouldHaveBeenSent() {
        val file = FileAttachment("legacy", "doc1", null, "notes.txt", 3, false, "text/plain")
        val trace = RequestAttachments(
            mapOf((0 to 0) to RequestAttachments.Part(file, current = false, reference = true)),
            0, 0,
        )
        fun expired(base: String) = trace.expiredFiles(
            setOf("doc1"), AiStreamClient.providerScope(ApiProtocol.OPENAI, base, "sample", false)
        )
        assertEquals(setOf(file), expired("https://api.deepseek.com"))
        assertTrue(expired("https://offline.invalid").isEmpty())
        assertTrue(expired("http://api.deepseek.com").isEmpty())
    }

    /** 验证 `FileReferenceScope` 对含首尾空白、大小写混合 URL 及 Unicode 密钥计算稳定 UTF-8 指纹，且严格隔离不同协议、账号模式与路径伪造域名。 */
    @Test fun savedScopesKeepTheUtf8FingerprintAndLegacyReferencesStayOnTheirProtocol() {
        val base = " https://API.Anthropic.com/anthropic/v1/ "
        val scope = FileReferenceScope.providerScope(ApiProtocol.ANTHROPIC, base, " 测试-✓ ", false)
        assertEquals("anthropic:https://api.anthropic.com:cf6ae7b9", scope)
        assertEquals(scope, AiStreamClient.providerScope(ApiProtocol.ANTHROPIC, base, "测试-✓", false))
        val account = FileReferenceScope.providerScope(ApiProtocol.ANTHROPIC, base, "测试-✓", true)
        assertEquals("dsh:https://api.deepseek.com:cf6ae7b9", account)

        val legacy = FileAttachment("legacy", "doc1", null, "notes.txt", 3, false, "text/plain")
        val openAI = FileReferenceScope.providerScope(ApiProtocol.OPENAI, base, "测试-✓", false)
        assertTrue(legacy.canReferenceFrom(scope))
        assertFalse(legacy.canReferenceFrom(openAI))
        assertFalse(legacy.copy(serverIdScope = scope).canReferenceFrom(account))
        assertFalse(legacy.copy(serverId = " ").canReferenceFrom(scope))
        assertFalse(legacy.canReferenceFrom("anthropic:https://offline.invalid/api.anthropic.com:cf6ae7b9"))
    }

    /** 验证 `mayRetryWithoutUsage` 仅在确实发送了 `include_usage`、非托管限流、状态码匹配且错误报文未超长填充时生效，同时区分真实 HTTP 413 与 SSE 网关 413 的 `sizeRejected` 语义。 */
    @Test fun usageRetryRequiresTheOriginalOptionAndAnExplicitBoundedRejection() {
        val request = params(ApiProtocol.OPENAI)
        val rejection = "INCLUDE_USAGE is not supported"
        assertTrue(request.mayRetryWithoutUsage(true, 422, rejection))
        assertFalse(request.mayRetryWithoutUsage(false, 422, rejection))
        assertFalse(request.mayRetryWithoutUsage(true, 413, rejection))
        assertFalse(request.mayRetryWithoutUsage(true, 422, " ".repeat(4096) + rejection))
        assertFalse(request.copy(sponsoredByteLimitExclusive = 512L).mayRetryWithoutUsage(true, 422, rejection))
        assertTrue(AiStreamException("", 413).sizeRejected)
        assertTrue(AiStreamException("", 422, AiFailureKind.Input32kLimit).sizeRejected)
        assertFalse(AiStreamException("too many tokens", 429, AiFailureKind.Input32kLimit).sizeRejected)
        assertFalse(AiStreamException("too many tokens", gatewayStatus = 413).sizeRejected)
    }

    /** 验证 OpenAI 缓存命中 Token 解析忠实保留 `cached_tokens = 0`（不被 `prompt_cache_hit_tokens` 覆盖），仅在字段为负或非数字时才回退至兼容字段或 `null`。 */
    @Test fun openAiUsagePreservesZeroAndFallsBackOnlyForInvalidCachedTokenCounts() {
        val payload = """
            data: {"usage":{"prompt_tokens_details":{"cached_tokens":0},"prompt_cache_hit_tokens":17}}

            data: {"usage":{"prompt_tokens_details":{"cached_tokens":-1},"prompt_cache_hit_tokens":"19"}}

            data: {"usage":{"prompt_tokens_details":{"cached_tokens":"bad"},"prompt_cache_hit_tokens":false}}

            data: [DONE]

        """.trimIndent()
        val usage = mutableListOf<Int?>()
        OpenAIStreamDecoder.decode(payload.byteInputStream()) {
            if (it is StreamEvent.Usage) usage.add(it.cachedInputTokens)
        }
        assertEquals(listOf(0, 19, null), usage)
    }

    /** 验证 `AppSettings.effectiveSecret` 严格绑定当前选中的 `authMode` 与有效用户态，绝不跨渠道混用其他模式保存的密钥。 */
    @Test fun explicitProviderSelectionCannotUseSecretsFromAnotherChannel() {
        val managed = AppSettings(
            authMode = AuthMode.RANKAI_FREE, rcUser = RankChordAccountUser("fixture"),
            rcAccessToken = "session", apiKey = "other",
        )
        // Never log the actual secret, even if this assertion fails.
        assertTrue(managed.effectiveSecret.isEmpty())
        assertTrue(managed.copy(rcUser = null).effectiveSecret.isEmpty())
        assertTrue(managed.copy(authMode = AuthMode.DEEPSEEK_ACCOUNT).effectiveSecret.isEmpty())
        assertTrue(managed.copy(rcRankaiApiKey = "personal").effectiveSecret == "personal")
        assertTrue(managed.copy(authMode = AuthMode.API_KEY).effectiveSecret == "other")
    }

    /** 验证纯文本格式的网关 SSE 错误帧（`502 Bad Gateway ...`）保留状态码提示并剥离后端附加的私密调试信息。 */
    @Test fun plainGatewayErrorKeepsTheStatusWithoutExposingGatewayDetails() {
        val payload = "event: error\ndata: 502 Bad Gateway private-test-data\n\n"
        val exception = assertThrows(AiStreamException::class.java) {
            AiStreamClient().parseAnthropicSse(payload.byteInputStream(), false) {}
        }
        assertTrue(exception.message?.contains("502") == true)
        assertFalse(exception.message.orEmpty().contains("private-test-data"))
    }

    /** 验证三态 Anthropic 路由（官方 Anthropic、标准第三方中转与 DeepSeek `/anthropic` 兼容端点）在模型探测（`/v1/models` vs `/models`）与文件上传请求头（`x-api-key`、`Bearer`、`x-dsh-auth-token`、`anthropic-beta`）上的精确隔离。 */
    @Test fun modelDiscoveryAndFileHeadersAreConsistentWithoutChangingDeepSeekPaths() {
        val base = "https://api.anthropic.com/v1/messages"
        val models = ProviderRequests.verify(ApiProtocol.ANTHROPIC, base, "test")
        assertEquals("/v1/models", models.url.encodedPath)
        assertEquals("2023-06-01", models.header("anthropic-version"))
        assertEquals("test", models.header("x-api-key"))
        val files = ProviderRequests.fileRequest("https://api.anthropic.com/v1/files", "test", false, false).build()
        assertEquals(models.header("anthropic-version"), files.header("anthropic-version"))
        assertEquals(AiStreamClient.FILES_BETA_HEADER, files.header("anthropic-beta"))
        assertEquals("test", files.header("x-api-key"))
        val compat = ProviderRequests.verify(ApiProtocol.ANTHROPIC, "https://api.deepseek.com/anthropic/v1", "test")
        assertEquals("/models", compat.url.encodedPath)
        assertEquals("Bearer test", compat.header("Authorization"))
        assertNull(compat.header("x-api-key"))
        val account = ProviderRequests.fileRequest("https://api.deepseek.com/anthropic/v1/files", "test", true, false).build()
        assertNull(account.header("anthropic-version"))
        assertEquals("test", account.header("x-dsh-auth-token"))
        assertNull(account.header("x-api-key"))
        val proxyVerify = ProviderRequests.verify(ApiProtocol.ANTHROPIC, "https://offline.invalid/v1", "test")
        assertEquals("/v1/models", proxyVerify.url.encodedPath)
        assertEquals("2023-06-01", proxyVerify.header("anthropic-version"))
        assertEquals("test", proxyVerify.header("x-api-key"))
        assertEquals(AnthropicWireMode.STANDARD_PROXY,
            ProviderEndpoints.resolveAnthropicMode("https://offline.invalid/api.anthropic.com", false))
        assertTrue(AiStreamClient.resolveAnthropicEndpoint("https://offline.invalid/api.anthropic.com", false, "files")
            .endsWith("/api.anthropic.com/files"))
        assertTrue(AiStreamClient.resolveAnthropicEndpoint("https://offline.invalid/anthropic", false, "files")
            .endsWith("/anthropic/v1/files"))
    }

    /** 验证网关在生成前因不支持 `stream_options` 返回 400 时自动去掉该字段重发成功并缓存该端点能力（第二次请求直接不带 `stream_options`），而 503 或无关 400 不误判。 */
    @Test fun gatewayCompatibilityRetriesOnlyAnExplicitPreGenerationRejection() = runBlocking {
        val requests = mutableListOf<Boolean>()
        val client = AiStreamClient(null) {
            OkHttpClient.Builder().addInterceptor { chain ->
                val buffer = Buffer()
                chain.request().body!!.writeTo(buffer)
                val requested = JSONObject(buffer.readUtf8()).has("stream_options")
                requests.add(requested)
                val text = if (requested) """{"error":{"message":"unsupported parameter: stream_options"}}"""
                    else "data: {\"choices\":[{\"delta\":{\"content\":\"yes\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
                okhttp3.Response.Builder().request(chain.request()).message("fixture").protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(if (requested) 400 else 200)
                    .header("Content-Type", if (requested) "application/json" else "text/event-stream")
                    .body(text.toResponseBody()).build()
            }.build()
        }
        repeat(2) { client.streamChat(params(ApiProtocol.OPENAI)).collect() }
        assertEquals(listOf(true, false, false), requests)
        assertFalse(InputRejections.rejectsUsage(503, "stream_options not supported"))
        assertFalse(InputRejections.rejectsUsage(400, "client not supported"))
    }
}
