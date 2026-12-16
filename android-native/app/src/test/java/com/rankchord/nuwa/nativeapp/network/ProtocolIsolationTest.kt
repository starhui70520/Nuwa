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

class ProtocolIsolationTest {
    private val reminder = "2026-01-12,Monday,TestCity,Android,English"
    private fun params(protocol: ApiProtocol, endpoint: String = "https://offline.invalid/v1") =
        StreamChatParams(
            protocol, endpoint, "sample", false, "test", "stable system", emptyList(), null,
            ChatMessage(role = "user", content = "current message"),
            latestReminder = reminder,
        )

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

    @Test fun streamingUsageRequested() {
        val request = body(params(ApiProtocol.OPENAI, "https://api.openai.com"))
        assertTrue(request.optJSONObject("stream_options")?.optBoolean("include_usage") == true)
    }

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

    @Test fun selectedCurrentReminderIsProjectedWithoutMutatingTheSavedQuestion() {
        for (protocol in ApiProtocol.entries) {
            val p = params(protocol, if (protocol == ApiProtocol.ANTHROPIC) "https://api.anthropic.com" else "https://offline.invalid")
            val payload = body(p)
            assertEquals(protocol.key, 1, payload.toString().split("TestCity").size - 1)
            assertEquals("current message", p.question.content)
            assertFalse(body(p.copy(latestReminder = null)).toString().contains("TestCity"))
        }
    }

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

    @Test fun plainGatewayErrorKeepsTheStatusWithoutExposingGatewayDetails() {
        val payload = "event: error\ndata: 502 Bad Gateway private-test-data\n\n"
        val exception = assertThrows(AiStreamException::class.java) {
            AiStreamClient().parseAnthropicSse(payload.byteInputStream(), false) {}
        }
        assertTrue(exception.message?.contains("502") == true)
        assertFalse(exception.message.orEmpty().contains("private-test-data"))
    }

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
        assertTrue(AiStreamClient.resolveAnthropicEndpoint("https://offline.invalid/api.anthropic.com", false, "files")
            .endsWith("/anthropic/v1/files"))
    }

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
