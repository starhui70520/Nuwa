package com.rankchord.nuwa.nativeapp.ui.components

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.InetAddress

internal const val MAX_FAVICON_BYTES = 512 * 1024
internal const val MAX_FAVICON_DATA_URI = ((MAX_FAVICON_BYTES + 2) / 3) * 4 + 256

private fun faviconUrl(raw: String?): HttpUrl? {
    if (raw == null || raw.length > 8192) return null
    val value = raw.trim()
    val normalized = if (value.startsWith("//")) "https:$value" else value
    val url = normalized.toHttpUrlOrNull() ?: return null
    if (url.username.isNotEmpty() || url.password.isNotEmpty()) return null
    if (url.port != HttpUrl.defaultPort(url.scheme)) return null
    val host = url.host
    if (host.endsWith('.') || host.substringAfterLast('.') in setOf(
            "localhost", "local", "localdomain", "lan", "internal", "corp", "home", "arpa", "onion", "invalid",
        )
    ) return null
    return url.takeIf { it.topPrivateDomain() != null }
}

internal fun extractHostFromUrl(raw: String?): String? = faviconUrl(raw)?.host

/** Only the source site and its own icon hosts. Never forward a search URL to a lookup service. */
internal fun buildFaviconCandidateUrls(siteIcon: String?, pageUrl: String): List<String> {
    val page = faviconUrl(pageUrl) ?: return emptyList()
    val site = page.topPrivateDomain() ?: return emptyList()
    val host = page.host
    val candidates = linkedSetOf<String>()
    val icon = faviconUrl(siteIcon)
    if (icon != null && icon.topPrivateDomain() == site && icon.encodedPath != "/") {
        // Page-specific query parameters, fragments and user info do not belong in icon requests.
        candidates.add("https://${icon.host}${icon.encodedPath}")
    }
    candidates.add("https://$host/favicon.ico")
    if (host.removePrefix("www.") != site) {
        candidates.add("https://www.$site/favicon.ico")
        candidates.add("https://$site/favicon.ico")
    }
    candidates.add("https://$host/favicon.png")
    return candidates.toList()
}

/** Check resolved addresses as well as the URL. A public-looking name may resolve locally. */
internal fun isPublicFaviconAddress(address: InetAddress): Boolean {
    if (address.isAnyLocalAddress || address.isLoopbackAddress || address.isLinkLocalAddress ||
        address.isSiteLocalAddress || address.isMulticastAddress
    ) return false
    val bytes = address.address
    val first = bytes[0].toInt() and 255
    val second = bytes[1].toInt() and 255
    return when (bytes.size) {
        4 -> first in 1..223 && !(first == 100 && second in 64..127) &&
            !(first == 198 && second in 18..19) && !(first == 192 && second == 0)
        16 -> first in 0x20..0x3f
        else -> false
    }
}

/** The cap also applies to decompressed or chunked bodies without Content-Length. */
internal fun readFaviconBytes(stream: InputStream, declaredLength: Long): ByteArray? {
    if (declaredLength > MAX_FAVICON_BYTES || declaredLength == 0L) return null
    val out = ByteArrayOutputStream()
    val buffer = ByteArray(8192)
    while (true) {
        val remaining = MAX_FAVICON_BYTES - out.size()
        val count = stream.read(buffer, 0, minOf(buffer.size, remaining + 1))
        if (count < 0) break
        if (count == 0 || count > remaining) return null
        out.write(buffer, 0, count)
    }
    if (out.size() == 0 || (declaredLength >= 0 && declaredLength != out.size().toLong())) return null
    return out.toByteArray()
}
