package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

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
    fun capabilityFallbacks_followHostRules() {
        val client = AiStreamClient()
        assertEquals(OpenAISearchMode.DEEPSEEK_TOOLS, client.openAISearchModeFor("https://rankai.rankchord.com/v1", "deepseek-chat"))
        assertEquals(OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS, client.openAISearchModeFor("https://api.openai.com/v1", "gpt-4o"))
        assertEquals(OpenAISearchMode.NONE, client.nextOpenAISearchFallback("https://api.deepseek.com", OpenAISearchMode.DEEPSEEK_TOOLS))
        assertEquals(
            OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS,
            client.nextOpenAISearchFallback("https://rankai.rankchord.com/v1", OpenAISearchMode.DEEPSEEK_TOOLS),
        )
    }

    @Test
    fun formatCurrency_handlesCnyUsdAndSmallFractions() {
        assertEquals("¥12.50", AiStreamClient.formatCurrency("CNY", 12.5))
        assertEquals("\$0.0025", AiStreamClient.formatCurrency("USD", 0.0025))
        assertEquals("€3.00", AiStreamClient.formatCurrency("EUR", 3.0))
    }
}
