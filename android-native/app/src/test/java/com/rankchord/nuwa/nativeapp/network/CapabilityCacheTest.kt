package com.rankchord.nuwa.nativeapp.network

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class CapabilityCacheTest {
    @Test fun readsDoNotRenewTtlAndReplacingAValueResetsItsDeadline() {
        var now = 0L
        val cache = CapabilityCache<String>(2) { now }
        cache.put("gateway", "no", 10)
        now = 9
        assertEquals("no", cache["gateway"])
        now = 10
        assertNull(cache["gateway"])
        now = 1
        assertNull(cache["gateway"]) // reading an expired entry also evicts it
        cache.put("gateway", "no", 10)
        now = 8
        cache.put("gateway", "yes", 10)
        now = 11
        assertEquals("yes", cache["gateway"])
        now = 18
        assertNull(cache["gateway"])
    }

    @Test fun overflowEvictsExpiredEntriesBeforeLeastRecentlyUsedLiveEntry() {
        var now = 0L
        val cache = CapabilityCache<Int>(2) { now }
        cache.put("old", 1, 100)
        cache.put("short", 2, 10)
        now = 10
        cache.put("new", 3, 100)
        assertNull(cache["short"])
        assertEquals(1, cache["old"])
        cache.put("another", 4, 100)
        assertNull(cache["new"])
        assertEquals(1, cache["old"])
        assertEquals(4, cache["another"])
    }

    @Test fun clientBoundsFileAndSearchKeysAndKeepsProviderDefaultsIndependent() {
        val client = AiStreamClient()
        val origin = "https://rankai.rankchord.com"
        client.cacheOpenAIFileStyle(origin, OpenAIFileStyle.UNSUPPORTED)
        client.cacheOpenAISearchMode(origin, "model", OpenAISearchMode.NONE)
        client.markOpenAIThinkingUnsupported(origin)
        assertEquals(OpenAIFileStyle.UNSUPPORTED, client.openAIFileStyleFor(origin))
        assertEquals(OpenAISearchMode.NONE, client.openAISearchModeFor(origin, "MODEL"))
        repeat(150) { i ->
            client.cacheOpenAIFileStyle("https://gateway-$i.example", OpenAIFileStyle.UNSUPPORTED)
            client.cacheOpenAISearchMode(origin, "model-$i", OpenAISearchMode.NONE)
        }
        assertEquals(AiStreamClient().openAIFileStyleFor(origin), client.openAIFileStyleFor(origin))
        assertEquals(OpenAISearchMode.DEEPSEEK_TOOLS, client.openAISearchModeFor(origin, "model"))
        assertEquals(OpenAISearchMode.NONE, client.openAISearchModeFor(origin, "model-149"))
        assertEquals(false, client.shouldIncludeOpenAIThinking(origin))
    }
}
