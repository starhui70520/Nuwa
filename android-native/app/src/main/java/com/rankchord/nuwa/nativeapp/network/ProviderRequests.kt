package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import okhttp3.Request

/**
 * 模块职责：各上游协议（Anthropic / OpenAI / Gemini / DeepSeek 账号）的鉴权请求头装配与非持久化时空环境前缀注入工具。
 * 调用链与依赖：被 [AiStreamClient] 与 [CharacterVisionImage] 在发起网络 I/O 前调用，依赖 [ProviderEndpoints] 与 [LocationCatalog]。
 * 核心约束：
 * 1. DeepSeek 账号令牌走 `x-dsh-auth-token`；Anthropic 官方接口才附加 `anthropic-version: 2023-06-01`；携带文件引用或访问文件端点时附加 `anthropic-beta: files-api-2025-04-14`。
 * 2. 非 DeepSeek 原生 `latest_reminder` 渠道通过 [currentText] 仅在当轮在线请求的末尾用户文本前临时冠以单行 `[Current context: ...]`（限长 256 字符），绝不污染落盘的 [ChatMessage.content]。
 */
internal object ProviderRequests {
    const val FILES_BETA_HEADER = "files-api-2025-04-14"
    private const val CLAUDE_VERSION = "2023-06-01"

    /** 构建用于校验 API Key 连通性的轻量 `GET /models` 请求。 */
    fun verify(protocol: ApiProtocol, base: String, key: String): Request {
        val builder = Request.Builder()
        when (protocol) {
            ApiProtocol.GEMINI -> builder
                .url("${ProviderEndpoints.resolveGeminiBaseUrl(base)}/models?pageSize=1")
                .header("x-goog-api-key", key)
            ApiProtocol.OPENAI -> builder
                .url(ProviderEndpoints.resolveOpenAIEndpoint(base, "models"))
                .header("Authorization", "Bearer $key")
            ApiProtocol.ANTHROPIC -> {
                val mode = ProviderEndpoints.resolveAnthropicMode(base, useAccount = false)
                if (mode != AnthropicWireMode.DEEPSEEK_EXT) {
                    builder.url(ProviderEndpoints.resolveAnthropicEndpoint(base, false, "models"))
                    anthropic(builder, key, account = false, official = true, files = false)
                } else {
                    // DeepSeek's compatible messages and model-discovery URLs intentionally differ.
                    builder.url("${ProviderEndpoints.normalizeOrigin(base)}/models")
                        .header("Authorization", "Bearer $key")
                }
            }
        }
        return builder.get().build()
    }

    /** 按账号模式、是否为 Anthropic 官方源站及是否使用 Files API 装配 Anthropic 协议鉴权与版本头。 */
    fun anthropic(builder: Request.Builder, secret: String, account: Boolean, official: Boolean, files: Boolean) {
        if (account) builder.header("x-dsh-auth-token", secret)
        else builder.header("x-api-key", secret)
        if (!account && official) builder.header("anthropic-version", CLAUDE_VERSION)
        if (files) builder.header("anthropic-beta", FILES_BETA_HEADER)
    }

    /** 构建文件上传或远程删除请求的鉴权 Builder。 */
    fun fileRequest(url: String, secret: String, account: Boolean, openAI: Boolean): Request.Builder {
        val builder = Request.Builder().url(url)
        if (openAI) {
            builder.header("Authorization", "Bearer $secret")
        } else {
            val isStandard = ProviderEndpoints.resolveAnthropicMode(url, account) != AnthropicWireMode.DEEPSEEK_EXT
            anthropic(builder, secret, account, isStandard, files = true)
        }
        return builder
    }

    /** 为不支持独立 `latest_reminder` 角色的上游协议生成附带归一化单行时空上下文前缀的当轮用户提问文本。 */
    fun currentText(params: StreamChatParams): String {
        val reminder = params.latestReminder?.trim()?.takeIf { it.isNotEmpty() } ?: return params.question.content
        val safe = LocationCatalog.normalizeLatestReminder(reminder).lineSequence().first().take(256)
        return "[Current context: $safe]\n\n${params.question.content}"
    }
}
