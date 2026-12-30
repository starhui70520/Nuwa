package com.rankchord.nuwa.nativeapp.service

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** No generated toString/copy. This value is only opened by the search store and transport. */
internal class WebSearchAccess(
    val provider: WebSearchProvider,
    val endpoint: String,
    val key: String,
) {
    init {
        if (!provider.isIndependent) throw WebSearchException(WebSearchProblem.SETUP)
        if (provider == WebSearchProvider.CUSTOM) {
            val url = parseWebUrl(endpoint)
            if (url == null || !url.isHttps || url.fragment != null) {
                throw WebSearchException(WebSearchProblem.INVALID_ENDPOINT)
            }
        } else if (endpoint.isNotEmpty()) {
            throw WebSearchException(WebSearchProblem.INVALID_ENDPOINT)
        }
        if ((provider != WebSearchProvider.CUSTOM && key.isBlank()) ||
            key.length > 4096 || key.any { it.code !in 33..126 }
        ) {
            throw WebSearchException(WebSearchProblem.INVALID_KEY)
        }
    }
}

// OkHttp also accepts browser-style abbreviations such as "https:host" and backslashes.
// Require an unambiguous absolute web address before handing it to a browser or sending a key.
internal fun parseWebUrl(value: String): HttpUrl? {
    if (value.length !in 1..2048) return null
    if (!value.startsWith("https://", true) && !value.startsWith("http://", true)) return null
    var index = 0
    while (index < value.length) {
        val point = value.codePointAt(index)
        if (Character.isISOControl(point) || Character.isWhitespace(point) || Character.isSpaceChar(point) ||
            point == '\\'.code || point in 0xD800..0xDFFF || point in 0x202A..0x202E || point in 0x2066..0x2069
        ) return null
        index += Character.charCount(point)
    }
    val authority = value.substringAfter("://").takeWhile { it != '/' && it != '?' && it != '#' }
    if (authority.isEmpty() || '@' in authority) return null
    return value.toHttpUrlOrNull()?.takeIf { it.username.isEmpty() && it.password.isEmpty() }
}
