package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.data.LocationCatalog
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import okhttp3.Request
import org.json.JSONObject

/** Build each provider's wire contract before starting IO. Never infer authority from a path substring. */
internal object ProviderRequests {
    private const val CLAUDE_VERSION = "2023-06-01"

    fun verify(protocol: ApiProtocol, base: String, key: String): Request {
        val builder = Request.Builder()
        when (protocol) {
            ApiProtocol.GEMINI -> builder
                .url("${AiStreamClient.resolveGeminiBaseUrl(base)}/models?pageSize=1")
                .header("x-goog-api-key", key)
            ApiProtocol.OPENAI -> builder
                .url(AiStreamClient.resolveOpenAIEndpoint(base, "models"))
                .header("Authorization", "Bearer $key")
            ApiProtocol.ANTHROPIC -> {
                if (AiStreamClient.isAnthropicOfficialHost(base)) {
                    builder.url(AiStreamClient.resolveAnthropicEndpoint(base, false, "models"))
                    anthropic(builder, key, account = false, official = true, files = false)
                } else {
                    // DeepSeek's compatible messages and model-discovery URLs intentionally differ.
                    builder.url("${AiStreamClient.normalizeOrigin(base)}/models")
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
        if (files) builder.header("anthropic-beta", AiStreamClient.FILES_BETA_HEADER)
    }

    fun fileRequest(url: String, secret: String, account: Boolean, openAI: Boolean): Request.Builder {
        val builder = Request.Builder().url(url)
        if (openAI) builder.header("Authorization", "Bearer $secret")
        else anthropic(builder, secret, account, AiStreamClient.isAnthropicOfficialHost(url), files = true)
        return builder
    }

    /** Keep volatile location/date context at the end of the history, outside the saved question. */
    fun currentText(params: StreamChatParams): String {
        val reminder = params.latestReminder?.trim()?.takeIf { it.isNotEmpty() } ?: return params.question.content
        val safe = LocationCatalog.normalizeLatestReminder(reminder).lineSequence().first().take(256)
        return "[Current context: $safe]\n\n${params.question.content}"
    }

    fun openAIUsage(usage: JSONObject): StreamEvent.Usage {
        val cached = usage.optJSONObject("prompt_tokens_details")?.count("cached_tokens")
            ?: usage.count("prompt_cache_hit_tokens")
        return StreamEvent.Usage(usage.count("prompt_tokens"), usage.count("completion_tokens"), cached)
    }

    private fun JSONObject.count(name: String): Int? {
        val value = opt(name)
        if (value !is Number && value !is String) return null
        return value.toString().toIntOrNull()?.takeIf { it >= 0 }
    }

    /** Accept a compatibility retry only for an explicit parameter validation failure before streaming. */
    fun rejectsUsage(status: Int, error: String): Boolean {
        if (status != 400 && status != 422) return false
        val message = error.take(4096).lowercase()
        return ("stream_options" in message || "include_usage" in message) &&
            listOf("unsupported", "not supported", "unknown parameter", "unrecognized", "extra inputs", "not permitted",
                "not allowed", "unexpected", "不支持", "未知参数").any { it in message }
    }

    /** Gateways occasionally send plain status lines as an SSE error. Never echo a raw proxy response. */
    fun gatewayError(raw: String): AiStreamException {
        val status = Regex("""^(?:HTTP/\d(?:\.\d)?\s+)?([45]\d{2})\b""", RegexOption.IGNORE_CASE)
            .find(raw)?.groupValues?.get(1)
        val message = if (status != null) "流式请求失败（HTTP $status）" else "流式服务返回错误，请稍后重试。"
        return AiStreamException(message, gatewayStatus = status?.toIntOrNull())
    }
}
