package com.rankchord.nuwa.nativeapp.ui.components

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.net.InetAddress

/**
 * 站点图标（Favicon）安全源构造、内网 SSRF 防护与二进制边界测试套件（`FaviconSourceTest`）。
 *
 * - 模块职责：验证 `buildFaviconCandidateUrls` 同源清洗、`isPublicFaviconAddress` 非公网 IP 拦截、
 *   `readFaviconBytes` 已知/未知长度流有界读取，以及 `.ico` 范围校验（`icoRangeFits` / `selectBestIcoEntry` / `decodeIcoDibToArgb`）防越界保护。
 * - 调用链与依赖：支撑 `FaviconLoader` 与 `FaviconIco` 在联网搜索来源卡片渲染站点图标时的网络抓取与本地解码安全。
 * - 核心约束：
 *   1. 候选图标 URL 严禁携带原网页路径、查询参数或锚点，不转发给第三方聚合图标服务（如 `favicon.im`），忽略外域 `siteIcon`，并拒绝 `localhost` / `.local` 等内网域名。
 *   2. DNS 解析结果必须通过 `isPublicFaviconAddress` 拦截环回（`127.0.0.1`）、私网（`10/8`、`192.168/16`）、CGNAT（`100.64/10`）及 IPv6 ULA（`fd00::/8`）地址。
 *   3. 图标响应流严格限制 `MAX_FAVICON_BYTES`（512 KiB）且校验实际字节数与声明 `Content-Length` 一致；畸形或不足 40 字节 DIB 头的 `.ico` 条目一律安全返回 `null`。
 */
class FaviconSourceTest {
    /**
     * 验证候选 Favicon URL 仅限原站同注册域、剥离查询串与路径参数、忽略跨站 `siteIcon`，且对 `localhost` 与 `.local` 域名返回空列表。
     */
    @Test fun candidateUrlsStayOnTheSourceSiteWithoutPageOrQueryData() {
        val page = "https://news.example.co.uk/item/文章 1?search=private"
        val urls = buildFaviconCandidateUrls("https://cdn.example.co.uk/logo.png?v=1#logo", page)
        assertEquals("https://cdn.example.co.uk/logo.png", urls.first())
        assertTrue("https://news.example.co.uk/favicon.ico" in urls)
        assertTrue("https://example.co.uk/favicon.ico" in urls)
        assertTrue(urls.none { "?" in it || "/item/" in it || "favicon.im" in it })
        assertEquals(buildFaviconCandidateUrls(null, page),
            buildFaviconCandidateUrls("https://other.example.org/icon.png", page))
        assertTrue(buildFaviconCandidateUrls(null, "https://localhost/").isEmpty())
        assertTrue(buildFaviconCandidateUrls(null, "https://gallery.local/photo").isEmpty())

        val apexUrls = buildFaviconCandidateUrls(null, "https://example.com/article?id=1")
        assertTrue("https://example.com/favicon.ico" in apexUrls)
        assertTrue("https://www.example.com/favicon.ico" in apexUrls)

        val wwwUrls = buildFaviconCandidateUrls(null, "https://www.example.com/article?id=1")
        assertTrue("https://www.example.com/favicon.ico" in wwwUrls)
        assertTrue("https://example.com/favicon.ico" in wwwUrls)
    }

    /**
     * 验证环回地址、RFC1918 私网、运营商级 NAT（`100.64.x.x`）、IPv6 本地唯一地址（ULA）以及 6to4（`2002::/16`）、Teredo（`2001:0000::/32`）和文档段（`2001:0db8::/32`）均被 `isPublicFaviconAddress` 拒绝，仅公网 IPv4/IPv6 地址放行。
     */
    @Test fun nonPublicResolvedAddressesAreNotEligibleForAutomaticIconRequests() {
        for (bytes in listOf(
            byteArrayOf(127, 0, 0, 1), byteArrayOf(10, 1, 1, 1),
            byteArrayOf(192.toByte(), 168.toByte(), 1, 1), byteArrayOf(100, 64, 1, 1),
            ByteArray(16).also { it[0] = 0xfd.toByte() },
            // IPv6 6to4 (2002::/16) wrapping 127.0.0.1
            ByteArray(16).also { it[0] = 0x20; it[1] = 0x02; it[2] = 0x7f; it[5] = 0x01 },
            // IPv6 Teredo (2001:0000::/32)
            ByteArray(16).also { it[0] = 0x20; it[1] = 0x01; it[2] = 0x00; it[3] = 0x00; it[15] = 0x01 },
            // IPv6 RFC 3849 Documentation (2001:0db8::/32)
            ByteArray(16).also { it[0] = 0x20; it[1] = 0x01; it[2] = 0x0d; it[3] = 0xb8.toByte(); it[15] = 0x01 },
        )) {
            assertFalse(isPublicFaviconAddress(InetAddress.getByAddress(bytes)))
        }
        assertTrue(isPublicFaviconAddress(InetAddress.getByAddress(byteArrayOf(8, 8, 8, 8))))
        val publicV6 = ByteArray(16).also { it[0] = 0x26; it[1] = 0x06; it[2] = 0x47; it[15] = 0x11 }
        assertTrue(isPublicFaviconAddress(InetAddress.getByAddress(publicV6)))
    }

    /**
     * 验证 `readFaviconBytes` 对声明长度不符、声明超限以及未知长度（`-1`）但实际字节数超过 `MAX_FAVICON_BYTES` 的输入流均在超限首字节处中止并返回 `null`。
     */
    @Test fun byteLimitAppliesToKnownLengthAndUnknownLengthStreams() {
        val bytes = byteArrayOf(1, 2, 3, 4)
        assertArrayEquals(bytes, readFaviconBytes(bytes.inputStream(), -1))
        assertNull(readFaviconBytes(bytes.inputStream(), 5))
        assertNull(readFaviconBytes(bytes.inputStream(), MAX_FAVICON_BYTES + 1L))
        val exact = ByteArray(MAX_FAVICON_BYTES)
        assertArrayEquals(exact, readFaviconBytes(exact.inputStream(), -1))
        val tooLarge = ByteArrayInputStream(ByteArray(MAX_FAVICON_BYTES + 16))
        assertNull(readFaviconBytes(tooLarge, -1))
        assertEquals(15, tooLarge.available())
    }

    /**
     * 验证 `icoRangeFits`、`selectBestIcoEntry` 与 `decodeIcoDibToArgb` 安全拒绝负偏移、越界区间、过短目录及不足 40 字节的残缺位图头。
     */
    @Test fun incompleteIconRangesAndShortBitmapHeadersAreRejected() {
        assertTrue(icoRangeFits(64, 24, 40))
        assertFalse(icoRangeFits(64, -1, 4))
        assertFalse(icoRangeFits(64, 24, 41))
        assertFalse(icoRangeFits(64, 65, 1))
        assertFalse(icoRangeFits(64, 24, 0))
        assertNull(selectBestIcoEntry(ByteArray(12)))
        assertNull(decodeIcoDibToArgb(ByteArray(64), ParsedIcoPayload(false, 1, 1, 24, 39)))
    }
}
