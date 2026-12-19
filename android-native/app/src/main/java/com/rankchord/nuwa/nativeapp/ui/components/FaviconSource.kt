package com.rankchord.nuwa.nativeapp.ui.components

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.InetAddress

/**
 * 模块职责：Favicon 候选地址同源隐私过滤、DNS 公网地址校验（防 SSRF / DNS Rebinding）与有界响应流读取器。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[FaviconLoader] 在构建候选链接、自定义 DNS 校验及读取 HTTP 响应体时调用本模块纯函数。
 *
 * 安全与隐私核心约束：
 * - 隐私零外泄：仅向搜索结果自身的源站及同顶级私域（eTLD+1）图标主机请求图标，绝不将用户搜索命中的 URL 转发给第三方 Favicon 聚合查询服务，并剥离图标 URL 上的 Query/Fragment/UserInfo。
 * - 抗 SSRF：拒绝非默认端口、特殊保留本地域后缀，并在 [isPublicFaviconAddress] 中拦截回环、链路本地、私网、CGNAT（`100.64.0.0/10`）、基准测试网段及非全局单播 IPv6 地址。
 * - 抗压缩炸弹：[readFaviconBytes] 对无 `Content-Length` 的分块传输或透明解压后字节流同样强制施加 512 KiB 硬上限。
 */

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

/** 从原始 URL 中安全提取通过合法性与公网域名初筛的规范化主机名。 */
internal fun extractHostFromUrl(raw: String?): String? = faviconUrl(raw)?.host

/**
 * 构造同源安全的 HTTPS Favicon 候选 URL 列表：
 * 仅采纳与页面共享同一 `topPrivateDomain` 的 `siteIcon` 路径（剥离查询参数），并补充站点根目录 `favicon.ico` / `favicon.png`。
 */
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
    val cleanHost = host.lowercase()
    val bare = cleanHost.removePrefix("www.")
    candidates.add("https://$cleanHost/favicon.ico")
    if (bare == site) {
        val altHost = if (cleanHost.startsWith("www.")) bare else "www.$bare"
        candidates.add("https://$altHost/favicon.ico")
    } else {
        candidates.add("https://www.$site/favicon.ico")
        candidates.add("https://$site/favicon.ico")
    }
    candidates.add("https://$cleanHost/favicon.png")
    return candidates.toList()
}

/** 校验 DNS 解析出的 `InetAddress` 是否严格属于公网可路由单播地址（拦截公网域名解析指向内网 IP 或 6to4/Teredo 隧道封装私网 IP 的 DNS Rebinding 攻击）。 */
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
        16 -> {
            val third = bytes[2].toInt() and 255
            val fourth = bytes[3].toInt() and 255
            val is6to4 = first == 0x20 && second == 0x02
            val isTeredo = first == 0x20 && second == 0x01 && third == 0x00 && fourth == 0x00
            val isDocV6 = first == 0x20 && second == 0x01 && third == 0x0d && fourth == 0xb8
            first in 0x20..0x3f && !is6to4 && !isTeredo && !isDocV6
        }
        else -> false
    }
}

/** 从输入流读取不超过 [MAX_FAVICON_BYTES]（512 KiB）的图标字节数组；超出上限、空响应或实际字节数与声明的 `Content-Length` 不符时返回 `null`。 */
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
