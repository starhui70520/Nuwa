package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import com.rankchord.nuwa.nativeapp.network.AiStreamClient

/**
 * 模块职责：语音朗读（TTS）与语音输入（ASR）的云端/端侧路由策略（FL-23）。
 * 调用链与依赖：由 [SpeechService] 在 `toggleSpeak` / `startRecording` 中调用；纯 Kotlin 决策，可在主机 JVM 回归。
 * 核心约束与容错边界：
 * 1. 云端语音端点仅存在于 DeepSeek / RankAI 等兼容网关；Gemini 与官方/第三方 Anthropic 均没有 `/v1/tools/asr`、
 *    `/v1/audio/transcriptions` 与 `/v1/tools/tts`，即使 `SpeechEngine.CLOUD` 也必须回退设备原生能力，避免带 Bearer Key 打 404。
 * 2. 云端 TTS 单次请求最多承载 4000 字符；超长文本（>4000 字符）必须转端侧 1800 字分段队列完整播报，严禁静默截断后半篇。
 */
internal object SpeechRouting {
    /** 云端 `/v1/tools/tts` 单次请求可承载的最大原文字符数（与服务端截断上限一致）。 */
    const val MAX_CLOUD_TTS_CHARS = 4_000

    /** 当前生效渠道是否具备云端语音能力：手动 API Key、非 Gemini、且 Anthropic 仅限 DeepSeek 主机。 */
    fun supportsCloudEndpoint(settings: AppSettings): Boolean {
        if (settings.authMode != AuthMode.API_KEY || settings.apiKey.trim().isEmpty()) return false
        return when (settings.effectiveProtocol) {
            ApiProtocol.GEMINI -> false
            ApiProtocol.ANTHROPIC -> AiStreamClient.isDeepSeekHost(settings.effectiveBaseUrl)
            ApiProtocol.OPENAI -> true
        }
    }

    /** 当前设置是否应走云端语音：`CLOUD` 仅在渠道具备云端能力时生效；`AUTO` 仅在 DeepSeek 主机；`NATIVE` 恒走端侧。 */
    fun shouldUseCloud(settings: AppSettings): Boolean {
        if (settings.authMode != AuthMode.API_KEY || settings.apiKey.trim().isEmpty()) return false
        return when (settings.speechEngine) {
            SpeechEngine.NATIVE -> false
            SpeechEngine.CLOUD -> supportsCloudEndpoint(settings)
            SpeechEngine.AUTO -> AiStreamClient.isDeepSeekHost(settings.effectiveBaseUrl) && supportsCloudEndpoint(settings)
        }
    }

    /** 云端 TTS 路由：仅当渠道支持云端语音且原文不超过 4000 字符；超出时转端侧分段队列完整播报。 */
    fun shouldUseCloudTts(settings: AppSettings, rawText: String): Boolean =
        shouldUseCloud(settings) && rawText.length <= MAX_CLOUD_TTS_CHARS
}
