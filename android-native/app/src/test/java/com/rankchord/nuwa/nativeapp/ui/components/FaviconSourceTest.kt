package com.rankchord.nuwa.nativeapp.ui.components

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.net.InetAddress

class FaviconSourceTest {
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
    }

    @Test fun nonPublicResolvedAddressesAreNotEligibleForAutomaticIconRequests() {
        for (bytes in listOf(
            byteArrayOf(127, 0, 0, 1), byteArrayOf(10, 1, 1, 1),
            byteArrayOf(192.toByte(), 168.toByte(), 1, 1), byteArrayOf(100, 64, 1, 1),
            ByteArray(16).also { it[0] = 0xfd.toByte() },
        )) {
            assertFalse(isPublicFaviconAddress(InetAddress.getByAddress(bytes)))
        }
        assertTrue(isPublicFaviconAddress(InetAddress.getByAddress(byteArrayOf(8, 8, 8, 8))))
    }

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
