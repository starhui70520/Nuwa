package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 语音云端/端侧路由与长文朗读保护（`SpeechRouting`，FL-23）纯 JVM 回归测试。
 *
 * - 模块职责：验证 `CLOUD` 档对 Gemini、官方/第三方 Anthropic 等无 `/v1/tools/asr`、`/v1/audio/transcriptions`、
 *   `/v1/tools/tts` 端点的渠道自动回退端侧能力，避免带 Bearer Key 打 404 且无回退；超 4000 字符原文转端侧 1800 字分段队列。
 * - 核心约束：AUTO 仍仅 DeepSeek 主机走云端；NATIVE 恒端侧；非 API_KEY 或空 Key 不走云端；
 *   `≤4000` 字符保留云端路径，`>4000` 字符改走端侧且 NativeSpeechSession 可完整切分承载全文。
 */
class SpeechRoutingAuditTest {
    private fun settings(
        protocol: ApiProtocol,
        baseUrl: String,
        engine: SpeechEngine = SpeechEngine.CLOUD,
        apiKey: String = "synthetic-key",
        authMode: AuthMode = AuthMode.API_KEY,
    ) = AppSettings(
        authMode = authMode, apiProtocol = protocol, apiBaseUrl = baseUrl,
        apiKey = apiKey, speechEngine = engine,
    )

    /** `CLOUD` 档只对具备云端语音端点的渠道生效：Gemini 与官方/第三方 Anthropic 必须回退端侧；DeepSeek/OpenAI 兼容保留云端。 */
    @Test
    fun cloudEngineNeverHitsGeminiOrStandardAnthropicEndpoints() {
        val gemini = settings(ApiProtocol.GEMINI, "https://generativelanguage.googleapis.com")
        assertFalse(SpeechRouting.supportsCloudEndpoint(gemini))
        assertFalse("Gemini 无 /v1/tools/asr、/v1/tools/tts", SpeechRouting.shouldUseCloud(gemini))
        assertFalse(SpeechRouting.shouldUseCloudTts(gemini, "短句"))

        val anthropicOfficial = settings(ApiProtocol.ANTHROPIC, "https://api.anthropic.com")
        assertFalse(SpeechRouting.supportsCloudEndpoint(anthropicOfficial))
        assertFalse("官方 Anthropic 无语音端点", SpeechRouting.shouldUseCloud(anthropicOfficial))

        val anthropicProxy = settings(ApiProtocol.ANTHROPIC, "https://relay.example.invalid/anthropic")
        assertFalse("非 DeepSeek 主机的 Anthropic 代理无语音端点", SpeechRouting.shouldUseCloud(anthropicProxy))

        val anthropicDeepSeek = settings(ApiProtocol.ANTHROPIC, "https://api.deepseek.com/anthropic")
        assertTrue(SpeechRouting.supportsCloudEndpoint(anthropicDeepSeek))
        assertTrue(SpeechRouting.shouldUseCloud(anthropicDeepSeek))

        val openAiDeepSeek = settings(ApiProtocol.OPENAI, "https://api.deepseek.com/v1")
        val openAiOfficial = settings(ApiProtocol.OPENAI, "https://api.openai.com/v1")
        val rankAi = settings(ApiProtocol.OPENAI, "https://api.rankai.rankchord.com/v1")
        assertTrue(SpeechRouting.shouldUseCloud(openAiDeepSeek))
        assertTrue("OpenAI 官方有 /v1/audio/transcriptions 与 TTS", SpeechRouting.shouldUseCloud(openAiOfficial))
        assertTrue(SpeechRouting.shouldUseCloud(rankAi))
    }

    /** AUTO 仍只在 DeepSeek 主机走云端；NATIVE 恒端侧；非 API_KEY 或空 Key 永不走云端。 */
    @Test
    fun autoAndNativeAndUnsupportedCredentialsKeepExistingBoundaries() {
        val autoDeepSeek = settings(ApiProtocol.OPENAI, "https://api.deepseek.com/v1", SpeechEngine.AUTO)
        val nativeDeepSeek = settings(ApiProtocol.OPENAI, "https://api.deepseek.com/v1", SpeechEngine.NATIVE)
        val autoOpenAi = settings(ApiProtocol.OPENAI, "https://api.openai.com/v1", SpeechEngine.AUTO)
        assertTrue(SpeechRouting.shouldUseCloud(autoDeepSeek))
        assertFalse(SpeechRouting.shouldUseCloud(nativeDeepSeek))
        assertFalse(SpeechRouting.shouldUseCloud(autoOpenAi))
        assertFalse(SpeechRouting.shouldUseCloud(settings(ApiProtocol.OPENAI, "https://api.deepseek.com/v1", apiKey = "   ")))
        assertFalse(SpeechRouting.shouldUseCloud(settings(ApiProtocol.OPENAI, "https://api.deepseek.com/v1", authMode = AuthMode.RANKAI_FREE)))
        assertFalse(SpeechRouting.supportsCloudEndpoint(settings(ApiProtocol.GEMINI, "https://api.deepseek.com/v1")))
    }

    /** 云端 TTS 原文上限 4000 字符：恰好 4000 保留云端；4001 转端侧 1800 字分段队列，完整承载后半篇而非静默截断。 */
    @Test
    fun longTextOver4000GoesToNativeChunkQueueInsteadOfSilentTruncation() {
        val deepSeekCloud = settings(ApiProtocol.OPENAI, "https://api.deepseek.com/v1")
        assertTrue(SpeechRouting.shouldUseCloudTts(deepSeekCloud, "长".repeat(4000)))
        assertFalse("超过单次云端承载上限必须转端侧", SpeechRouting.shouldUseCloudTts(deepSeekCloud, "长".repeat(4001)))
        assertFalse(SpeechRouting.shouldUseCloudTts(deepSeekCloud, "长".repeat(20_000)))

        // 端侧 NativeSpeechSession 以 1800 字分段排队，4001 字完整体现在队列总文本中且分成 3 段
        val text = "长".repeat(4001)
        val speaker = NativeSpeechSession<Any>({}, {})
        val queue = speaker.begin(text)
        assertEquals(listOf(1800, 1800, 401), queue.chunks.map { it.length })
        assertEquals("端侧分段不得截断长文后半篇", text, queue.chunks.joinToString(""))
        speaker.stop()
    }
}
