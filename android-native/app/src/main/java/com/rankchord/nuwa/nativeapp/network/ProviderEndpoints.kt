package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import java.net.URI
import java.net.URLEncoder

/**
 * 模块职责：三大模型协议（Anthropic / OpenAI / Google Gemini）及官方渠道（DeepSeek / RankAI / OpenAI / Anthropic）的 URL 归一化、端点拼接与官方域名识别器。
 * 调用链与依赖：被 [AiStreamClient]、[ProviderRequests]、[FileReferenceScope]、[CharacterVisionImage] 与 [RequestFallbacks] 共用。
 * 核心约束：
 * 1. 所有主机身份判定（`isDeepSeekHost`、`isRankAIHost`、`isAnthropicOfficialHost` 等）必须通过 `java.net.URI` 解析出的 `host` 精确匹配或后缀匹配 `.domain`，严禁用 URL 字符串 `contains` 判断以防路径/查询串欺骗。
 * 2. Gemini 流式模型名需做 UTF-8 URL 编码并将 `+` 转为 `%20`，统一附加 `:streamGenerateContent?alt=sse`。
 */
/** Anthropic 协议三态线格式路由模式：Anthropic 官方直连 / DeepSeek `/anthropic` 兼容扩展 / 通用第三方标准 Anthropic 代理。 */
enum class AnthropicWireMode {
    OFFICIAL,
    DEEPSEEK_EXT,
    STANDARD_PROXY,
}

internal object ProviderEndpoints {
    private val DEEPSEEK_ANTHROPIC_PATH_REGEX = Regex(
        """/anthropic(?:/v1(?:/(?:messages|files|models)(?:/[^/?#]+)?)?)?$""",
        RegexOption.IGNORE_CASE,
    )

    /** 剥离末尾斜杠以及常见的 `/v1`、`/anthropic`、`/anthropic/v1` 后缀，提取标准化源站前缀（空值回退至 DeepSeek 官方源站）。 */
    fun normalizeOrigin(raw: String): String {
        val clean = raw.trim().trimEnd('/')
        if (clean.isEmpty()) return NuwaDefaults.DEEPSEEK_ORIGIN
        return clean.replace(Regex("""/(?:v1|anthropic(?:/v1)?)$""", RegexOption.IGNORE_CASE), "")
    }

    /** 判定当前 Anthropic 协议端点属于官方直连（`OFFICIAL`）、DeepSeek 扩展（`DEEPSEEK_EXT`）或通用标准中转代理（`STANDARD_PROXY`）。 */
    fun resolveAnthropicMode(
        rawBaseUrl: String,
        useAccount: Boolean,
        isRankAiFree: Boolean = false,
    ): AnthropicWireMode {
        if (useAccount || isRankAiFree) return AnthropicWireMode.DEEPSEEK_EXT
        val clean = rawBaseUrl.trim().trimEnd('/').ifEmpty { NuwaDefaults.DEEPSEEK_ORIGIN }
        if (isAnthropicOfficialHost(clean)) return AnthropicWireMode.OFFICIAL
        if (isDeepSeekHost(clean) || isRankAIHost(clean) || DEEPSEEK_ANTHROPIC_PATH_REGEX.containsMatchIn(clean)) {
            return AnthropicWireMode.DEEPSEEK_EXT
        }
        return AnthropicWireMode.STANDARD_PROXY
    }

    /** 按三态 Anthropic 路由规则解析完整接口 URL：`OFFICIAL` 走 `/v1/<path>`，`DEEPSEEK_EXT` 走 `/anthropic/v1/<path>`，`STANDARD_PROXY` 保留标准路径或自定义前缀且绝不注入 `/anthropic`。 */
    fun resolveAnthropicEndpoint(
        rawBaseUrl: String,
        useAccount: Boolean,
        path: String,
        isRankAiFree: Boolean = false,
    ): String {
        val clean = rawBaseUrl.trim().trimEnd('/')
        return when (resolveAnthropicMode(clean, useAccount, isRankAiFree)) {
            AnthropicWireMode.OFFICIAL -> {
                val stripped = clean.replace(Regex("""/(?:anthropic/)?v1(?:/messages)?$""", RegexOption.IGNORE_CASE), "")
                val origin = normalizeOrigin(stripped)
                "$origin/v1/$path"
            }
            AnthropicWireMode.DEEPSEEK_EXT -> {
                if (useAccount) {
                    "${NuwaDefaults.DEEPSEEK_ORIGIN}/anthropic/v1/$path"
                } else {
                    val stripped = clean.replace(Regex("""/(?:anthropic/)?v1/messages$""", RegexOption.IGNORE_CASE), "")
                    val origin = normalizeOrigin(stripped)
                    "$origin/anthropic/v1/$path"
                }
            }
            AnthropicWireMode.STANDARD_PROXY -> {
                val stripped = clean.replace(Regex("""/messages$""", RegexOption.IGNORE_CASE), "").trimEnd('/')
                val uriPath = runCatching { URI(stripped).path?.trimEnd('/').orEmpty() }.getOrDefault("")
                if (uriPath.isEmpty()) "$stripped/v1/$path" else "$stripped/$path"
            }
        }
    }

    /** 解析 OpenAI 兼容协议接口完整 URL：无路径前缀时自动补 `/v1/<endpoint>`，已带版本路径或 `/chat/completions` 时按需替换子端点。 */
    fun resolveOpenAIEndpoint(rawBaseUrl: String, endpoint: String = "chat/completions"): String {
        val clean = rawBaseUrl.trim().trimEnd('/')
        if (clean.isEmpty()) return "${NuwaDefaults.DEEPSEEK_ORIGIN}/v1/$endpoint"
        if (clean.endsWith("/chat/completions")) {
            return if (endpoint == "chat/completions") clean else clean.removeSuffix("/chat/completions") + "/$endpoint"
        }
        val path = runCatching { URI(clean).path?.trimEnd('/').orEmpty() }.getOrDefault("")
        return if (path.isEmpty()) "$clean/v1/$endpoint" else "$clean/$endpoint"
    }

    /** 归一化 Gemini API 根路径（剥离用户误填的 `/models/...` 或 `:streamGenerateContent`，无版本段时默认补 `/v1beta`）。 */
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

    /** 构建 Gemini SSE 流式生成完整 URL（`.../models/<encodedModel>:streamGenerateContent?alt=sse`）。 */
    fun resolveGeminiStreamUrl(rawBase: String, rawModel: String): String {
        val base = resolveGeminiBaseUrl(rawBase)
        val model = rawModel.trim()
            .ifEmpty { NuwaDefaults.DEFAULT_GEMINI_MODEL }
            .replace(Regex("""^models/""", RegexOption.IGNORE_CASE), "")
        val encoded = URLEncoder.encode(model, "UTF-8").replace("+", "%20")
        return "$base/models/$encoded:streamGenerateContent?alt=sse"
    }

    private fun hostOf(url: String): String =
        runCatching { URI(url.trim()).host?.lowercase().orEmpty() }.getOrDefault("")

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
