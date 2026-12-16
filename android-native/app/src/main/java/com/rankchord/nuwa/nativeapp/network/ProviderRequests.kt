package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import okhttp3.Request

/** Build each provider's wire contract before starting IO. Never infer authority from a path substring. */
internal object ProviderRequests {
    const val FILES_BETA_HEADER = "files-api-2025-04-14"
    private const val CLAUDE_VERSION = "2023-06-01"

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
                if (ProviderEndpoints.isAnthropicOfficialHost(base)) {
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

    fun anthropic(builder: Request.Builder, secret: String, account: Boolean, official: Boolean, files: Boolean) {
        if (account) builder.header("x-dsh-auth-token", secret)
        else builder.header("x-api-key", secret)
        if (!account && official) builder.header("anthropic-version", CLAUDE_VERSION)
        if (files) builder.header("anthropic-beta", FILES_BETA_HEADER)
    }

    fun fileRequest(url: String, secret: String, account: Boolean, openAI: Boolean): Request.Builder {
        val builder = Request.Builder().url(url)
        if (openAI) builder.header("Authorization", "Bearer $secret")
        else anthropic(builder, secret, account, ProviderEndpoints.isAnthropicOfficialHost(url), files = true)
        return builder
    }

    /** Keep volatile location/date context at the end of the history, outside the saved question. */
    fun currentText(params: StreamChatParams): String {
        val reminder = params.latestReminder?.trim()?.takeIf { it.isNotEmpty() } ?: return params.question.content
        val safe = LocationCatalog.normalizeLatestReminder(reminder).lineSequence().first().take(256)
        return "[Current context: $safe]\n\n${params.question.content}"
    }
}
