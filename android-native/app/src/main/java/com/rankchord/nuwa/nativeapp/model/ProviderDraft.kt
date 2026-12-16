package com.rankchord.nuwa.nativeapp.model

import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** A form edit changes neither the saved credential nor the active route until verification succeeds. */
internal data class ProviderDraft(val baseUrl: String, val model: String) {
    private val endpoint get() = baseUrl.trim().toHttpUrlOrNull()

    fun forProtocol(next: ApiProtocol, thirdParty: Boolean = false): ProviderDraft {
        val url = endpoint
        val host = url?.host
        val known = url != null && url.isHttps && url.port == 443 &&
            url.username.isEmpty() && url.password.isEmpty() &&
            host in official && url.encodedPath.trimEnd('/') in officialPaths &&
            url.query == null && url.fragment == null
        if (baseUrl.isNotBlank() && !known) return this
        val destination = when (next) {
            ApiProtocol.GEMINI -> NuwaDefaults.DEFAULT_GEMINI_BASE_URL
            ApiProtocol.OPENAI -> if (thirdParty) "https://api.openai.com/v1" else NuwaDefaults.DEFAULT_OPENAI_BASE_URL
            ApiProtocol.ANTHROPIC -> if (thirdParty) "https://api.anthropic.com" else NuwaDefaults.DEEPSEEK_ORIGIN
        }
        val defaultModel = when (next) {
            ApiProtocol.GEMINI -> NuwaDefaults.DEFAULT_GEMINI_MODEL
            ApiProtocol.OPENAI -> if (thirdParty) "gpt-4o-mini" else NuwaDefaults.DEFAULT_OPENAI_MODEL
            ApiProtocol.ANTHROPIC -> if (thirdParty) "claude-sonnet-4-20250514" else NuwaDefaults.DEFAULT_ANTHROPIC_MODEL
        }
        return ProviderDraft(destination, defaultModel)
    }

    fun canCarryKeyTo(nextBase: String): Boolean {
        val from = endpoint ?: return false
        val to = nextBase.trim().toHttpUrlOrNull() ?: return false
        if (from.username.isNotEmpty() || from.password.isNotEmpty() ||
            to.username.isNotEmpty() || to.password.isNotEmpty()
        ) return false
        return from.scheme == to.scheme && from.host == to.host && from.port == to.port
    }

    private companion object {
        val official = setOf("api.deepseek.com", "api.openai.com", "api.anthropic.com", "generativelanguage.googleapis.com")
        val officialPaths = setOf("", "/anthropic", "/v1", "/v1beta")
    }
}
