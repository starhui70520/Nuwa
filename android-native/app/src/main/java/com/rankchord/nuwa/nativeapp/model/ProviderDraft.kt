package com.rankchord.nuwa.nativeapp.model

import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/**
 * 模块职责：自定义 API 渠道表单编辑态草稿模型，用于在协议切换与 Base URL 变更时推导默认端点/模型并判断是否可安全沿用原密钥。
 * 调用链与依赖：被设置页自定义渠道表单及 `ChatViewModel` 调用，依赖 [ApiProtocol]、[NuwaDefaults] 与 OkHttp `HttpUrl` 解析。
 * 核心约束：表单编辑态在连接校验通过前绝不修改已保存凭据或当前生效路由；仅当协议、主机、端口完全一致且不含 URL 用户凭据时才允许携带旧 API Key，防止密钥跨站泄露。
 */
internal data class ProviderDraft(val baseUrl: String, val model: String) {
    private val endpoint get() = baseUrl.trim().toHttpUrlOrNull()

    /**
     * 切换到新协议 [next] 时推导目标草稿：若当前 URL 为空或属于已知官方标准端点，则自动替换为新协议默认地址与模型；
     * 若用户已填写第三方自定义中转地址，则保留原草稿不变。
     */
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

    /**
     * 判断当前草稿对应的密钥是否可安全复用到 [nextBase]：严格要求同源（scheme/host/port 相同）且均无 userinfo 字段。
     */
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
