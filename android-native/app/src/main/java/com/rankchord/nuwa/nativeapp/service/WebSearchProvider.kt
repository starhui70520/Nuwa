package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import java.io.IOException

const val WEB_SEARCH_MAX_QUERY_LENGTH = 400
internal const val WEB_SEARCH_MAX_RESULTS = 5

enum class WebSearchProvider(val id: String, private val zh: String, private val en: String) {
    NATIVE("native", "跟随当前渠道", "Use current channel"),
    DEEPSEEK("deepseek", "DeepSeek 搜索", "DeepSeek Search"),
    TAVILY("tavily", "Tavily", "Tavily"),
    BRAVE("brave", "Brave Search", "Brave Search"),
    CUSTOM("custom", "自定义 API", "Custom API");

    val isIndependent: Boolean get() = this != NATIVE

    fun title(locale: AppLocale): String = if (locale == AppLocale.EN_US) en else zh

    companion object {
        fun fromId(id: String?): WebSearchProvider = entries.firstOrNull { it.id == id } ?: NATIVE
    }
}

/** A lookup only sees the text explicitly passed in for this turn. */
fun interface SearchToolClient<in Source> {
    suspend fun search(provider: Source, query: String): List<WebSearchResultItem>
}

/** Reserved for a future, separately authorized MCP connection. No discovery or calls are registered. */
internal interface McpSearchClient : SearchToolClient<String> {
    suspend fun listSearchTools(): List<String>
}

internal enum class WebSearchProblem(val zh: String, val en: String) {
    EMPTY_QUERY("请输入本轮要搜索的文字，或关闭智能搜索。", "Enter text to search for, or turn off smart search."),
    LONG_QUERY(
        "本轮文字超过 400 个字符，请缩短内容或关闭智能搜索。",
        "Shorten this message to 400 characters or turn off smart search.",
    ),
    SETUP("请先在「搜索与工具」中配置此服务。", "Set up this provider in Search & tools first."),
    CHANGED("搜索配置已变化，请重新选择后再发送。", "Search settings changed. Choose a provider and send again."),
    INVALID_KEY("请检查搜索服务的 API Key。", "Check the search provider’s API key."),
    INVALID_ENDPOINT(
        "请填写完整的 HTTPS 地址，不要包含账号、密码或片段标识。",
        "Enter a full HTTPS URL without a username, password or fragment.",
    ),
    UNREADABLE("无法读取已保存的配置，请重新填写或删除。", "The saved configuration is unreadable. Replace or delete it."),
    STORAGE("无法安全保存更改，请稍后重试。", "Couldn’t save changes securely. Try again later."),
    AUTH("搜索服务拒绝了请求，请检查密钥和权限。", "The search service denied access. Check your key and permissions."),
    QUOTA("搜索额度不足或请求过于频繁。", "Search quota or rate limit reached."),
    REDIRECT("搜索服务要求跳转，已停止请求。", "The search service requested a redirect. Search stopped."),
    TIMEOUT("搜索超时，请稍后重试。", "Search timed out. Try again later."),
    NETWORK("无法连接搜索服务，请检查网络或服务地址。", "Can’t reach the search service. Check the network or URL."),
    SERVICE("搜索服务暂时不可用，请检查配置或稍后重试。", "Search unavailable. Check the settings or try again later."),
    TOO_LARGE("搜索结果过大，已停止读取。", "The search response was too large."),
    INVALID_RESPONSE("无法识别搜索服务返回的数据。", "Unrecognized search response."),
    NO_RESULTS("未找到可用的网页来源。", "No usable web sources were found."),
}

/** Keep response bodies, URLs, query text, keys and lower-level exception messages out of logs and chat. */
class WebSearchException internal constructor(internal val problem: WebSearchProblem) : IOException(problem.name) {
    fun userMessage(locale: AppLocale): String = if (locale == AppLocale.EN_US) problem.en else problem.zh
}
