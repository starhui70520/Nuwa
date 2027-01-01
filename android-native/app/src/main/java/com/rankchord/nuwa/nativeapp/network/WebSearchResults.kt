package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import com.rankchord.nuwa.nativeapp.service.WEB_SEARCH_MAX_RESULTS
import com.rankchord.nuwa.nativeapp.service.WebSearchException
import com.rankchord.nuwa.nativeapp.service.WebSearchProblem
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import com.rankchord.nuwa.nativeapp.service.parseWebUrl
import org.json.JSONObject

internal fun parseSearchResults(
    provider: WebSearchProvider,
    raw: String,
    secret: String = "",
    endpoint: String = "",
): List<WebSearchResultItem> {
    val root = try {
        JSONObject(raw)
    } catch (_: Exception) {
        throw WebSearchException(WebSearchProblem.INVALID_RESPONSE)
    } catch (_: StackOverflowError) {
        // Android's JSON reader is recursive. Reject pathological nesting even for a small body.
        throw WebSearchException(WebSearchProblem.INVALID_RESPONSE)
    }
    val results = when (provider) {
        WebSearchProvider.BRAVE -> root.optJSONObject("web")?.optJSONArray("results")
        WebSearchProvider.CUSTOM -> root.optJSONArray("results") ?: root.optJSONObject("web")?.optJSONArray("results")
        else -> root.optJSONArray("results")
    } ?: throw WebSearchException(WebSearchProblem.INVALID_RESPONSE)
    val fields = when (provider) {
        WebSearchProvider.DEEPSEEK -> listOf("summary", "snippet")
        WebSearchProvider.TAVILY -> listOf("content")
        WebSearchProvider.BRAVE -> listOf("description")
        else -> listOf("snippet", "content", "description", "summary")
    }
    val seen = HashSet<String>()
    val sources = mutableListOf<WebSearchResultItem>()
    for (index in 0 until results.length()) {
        val item = results.optJSONObject(index) ?: continue
        val url = (item.opt("url") as? String)?.trim() ?: continue
        val parsed = parseWebUrl(url) ?: continue
        val title = (item.opt("title") as? String).orEmpty()
        val snippet = fields.firstNotNullOfOrNull { (item.opt(it) as? String)?.takeIf(String::isNotBlank) }
        // Some self-hosted endpoints reflect request details in errors shaped like a result.
        // Check before truncation to avoid saving even a partial credential.
        fun echoes(value: String) = value.isNotEmpty() &&
            (value in url || value in title || value in snippet.orEmpty())
        if (echoes(secret) || echoes(endpoint)) continue
        if (!seen.add(parsed.newBuilder().fragment(null).build().toString())) continue
        sources += WebSearchResultItem(
            url = url,
            title = title.searchText(160).ifBlank { parsed.host.searchText(160) },
            snippet = snippet?.searchText(600)?.takeIf(String::isNotBlank),
            siteName = parsed.host.searchText(160),
        )
        if (sources.size == WEB_SEARCH_MAX_RESULTS) break
    }
    if (sources.isEmpty()) throw WebSearchException(WebSearchProblem.NO_RESULTS)
    return sources
}

/** UTF-16 budgets must never leave half of a supplementary character in a title or prompt. */
private fun String.searchText(limit: Int): String = buildString {
    var i = 0
    var space = false
    while (i < this@searchText.length && length < limit) {
        val point = this@searchText.codePointAt(i)
        i += Character.charCount(point)
        if (Character.isWhitespace(point) || Character.isISOControl(point)) {
            space = isNotEmpty()
            continue
        }
        if (point in 0xD800..0xDFFF || point in 0x202A..0x202E || point in 0x2066..0x2069) continue
        if (length + Character.charCount(point) + (if (space) 1 else 0) > limit) break
        if (space) append(' ')
        appendCodePoint(point)
        space = false
    }
}
