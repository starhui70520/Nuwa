package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.EOFException
import java.net.SocketTimeoutException
import java.net.UnknownHostException

class AiStreamClientTest {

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

    @Test
    fun friendlyNetworkErrorMessage_mapsCommonTransportFailures() {
        assertTrue(AiStreamClient.friendlyNetworkErrorMessage(UnknownHostException("api.deepseek.com"), AppLocale.ZH_CN).contains("域名"))
        assertTrue(AiStreamClient.friendlyNetworkErrorMessage(SocketTimeoutException("timeout"), AppLocale.ZH_CN).contains("超时"))
        assertTrue(AiStreamClient.friendlyNetworkErrorMessage(EOFException("eof"), AppLocale.ZH_CN).contains("断开"))
    }

    @Test
    fun formatCurrency_handlesCnyUsdAndSmallFractions() {
        assertEquals("¥12.50", AiStreamClient.formatCurrency("CNY", 12.5))
        assertEquals("\$0.0025", AiStreamClient.formatCurrency("USD", 0.0025))
        assertEquals("€3.00", AiStreamClient.formatCurrency("EUR", 3.0))
    }
}
