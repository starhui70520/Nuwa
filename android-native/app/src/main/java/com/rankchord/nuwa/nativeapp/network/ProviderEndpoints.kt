package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import java.net.URI
import java.net.URLEncoder

/** Provider URL conventions shared by discovery, streaming and file operations. */
internal object ProviderEndpoints {
    fun normalizeOrigin(raw: String): String {
        val clean = raw.trim().trimEnd('/')
        if (clean.isEmpty()) return NuwaDefaults.DEEPSEEK_ORIGIN
        return clean.replace(Regex("""/(?:v1|anthropic(?:/v1)?)$""", RegexOption.IGNORE_CASE), "")
    }

    fun resolveAnthropicEndpoint(rawBaseUrl: String, useAccount: Boolean, path: String): String {
        if (useAccount) return "${NuwaDefaults.DEEPSEEK_ORIGIN}/anthropic/v1/$path"
        val origin = normalizeOrigin(rawBaseUrl.trim().trimEnd('/').removeSuffix("/v1/messages"))
        return if (isAnthropicOfficialHost(origin)) {
            "$origin/v1/$path"
        } else {
            "$origin/anthropic/v1/$path"
        }
    }

    fun resolveOpenAIEndpoint(rawBaseUrl: String, endpoint: String = "chat/completions"): String {
        val clean = rawBaseUrl.trim().trimEnd('/')
        if (clean.isEmpty()) return "${NuwaDefaults.DEEPSEEK_ORIGIN}/v1/$endpoint"
        if (clean.endsWith("/chat/completions")) {
            return if (endpoint == "chat/completions") clean else clean.removeSuffix("/chat/completions") + "/$endpoint"
        }
        val path = runCatching { URI(clean).path?.trimEnd('/').orEmpty() }.getOrDefault("")
        return if (path.isEmpty()) "$clean/v1/$endpoint" else "$clean/$endpoint"
    }

    fun resolveGeminiBaseUrl(raw: String): String {
        val trimmed = raw.trim().trimEnd('/').ifEmpty { NuwaDefaults.DEFAULT_GEMINI_BASE_URL }
        val stripped = trimmed
            .replace(Regex(""":(?:streamGenerateContent|generateContent)$""", RegexOption.IGNORE_CASE), "")
            .replace(Regex("""/models(?:/[^/]+)?$""", RegexOption.IGNORE_CASE), "")
            .trimEnd('/')
        return if (Regex("""/v1(?:beta|alpha)?$""", RegexOption.IGNORE_CASE).containsMatchIn(stripped)) {
            stripped
        } else {
            "$stripped/v1beta"
        }
    }

    fun resolveGeminiStreamUrl(rawBase: String, rawModel: String): String {
        val base = resolveGeminiBaseUrl(rawBase)
        val model = rawModel.trim()
            .ifEmpty { NuwaDefaults.DEFAULT_GEMINI_MODEL }
            .replace(Regex("""^models/""", RegexOption.IGNORE_CASE), "")
        val encoded = URLEncoder.encode(model, "UTF-8").replace("+", "%20")
        return "$base/models/$encoded:streamGenerateContent?alt=sse"
    }

    private fun hostOf(url: String): String =
        runCatching { URI(url).host?.lowercase().orEmpty() }.getOrDefault("")

    fun isDeepSeekHost(url: String): Boolean {
        val h = hostOf(url)
        return h == "deepseek.com" || h.endsWith(".deepseek.com")
    }

    fun isRankAIHost(url: String): Boolean {
        val h = hostOf(url)
        return h == "rankai.rankchord.com" || h.endsWith(".rankai.rankchord.com")
    }

    fun isOpenAIOfficialHost(url: String): Boolean {
        val h = hostOf(url)
        return h == "api.openai.com" || h.endsWith(".openai.com")
    }

    fun isAnthropicOfficialHost(url: String): Boolean {
        val h = hostOf(url)
        return h == "anthropic.com" || h.endsWith(".anthropic.com")
    }

    fun isKnownDeepSeekFilesHost(url: String): Boolean = isDeepSeekHost(url) || isRankAIHost(url)
}
