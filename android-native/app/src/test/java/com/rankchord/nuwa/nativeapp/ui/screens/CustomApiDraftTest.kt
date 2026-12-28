package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.model.ProviderDraft
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class CustomApiDraftTest {
    @Test fun protocolDefaultsFollowTheExistingProviderRules() {
        val form = CustomApiDraft()
        assertEquals(ApiProtocol.OPENAI, form.protocol)
        assertEquals(ProviderDraft("https://api.openai.com/v1", "gpt-4o-mini"), form.provider)
        for (p in listOf(ApiProtocol.ANTHROPIC, ApiProtocol.GEMINI, ApiProtocol.OPENAI)) {
            form.editKey("dummy")
            form.choose(p)
            assertEquals(p, form.protocol)
            assertEquals(ProviderDraft("", "").forProtocol(p, thirdParty = true), form.provider)
            assertTrue(form.keyCleared)
            assertEquals("", form.key)
            assertFalse(form.ready)
        }
    }

    @Test fun personalRelayAndModelSurviveProtocolChangeAndSameOriginPaths() {
        val form = CustomApiDraft()
        form.editAddress("https://relay.example/v1")
        form.editModel("image-model")
        form.editKey("dummy")
        form.choose(ApiProtocol.GEMINI)
        assertEquals(ProviderDraft("https://relay.example/v1", "image-model"), form.provider)
        form.editAddress("https://relay.example:443/v2")
        assertEquals("dummy", form.key)
        assertFalse(form.keyCleared)
        form.editModel("another")
        assertTrue(form.ready)
        assertEquals("dummy", form.key)
    }

    @Test fun neverCarryTheKeyAcrossOriginsOrToAnInvalidAddress() {
        for (url in listOf("http://relay.example", "https://relay.example:444", "https://new.example",
            "https://user@relay.example", "", "invalid")) {
            val form = CustomApiDraft()
            form.editAddress("https://relay.example/v1")
            form.editKey("dummy")
            form.editAddress(url)
            assertEquals("", form.key)
            assertTrue(form.keyCleared)
            form.editKey("replacement")
            assertFalse(form.keyCleared)
            form.discard()
            assertEquals("", form.key)
        }
    }

    @Test fun onlySubmitOnDemandAndOnlyOnce() = runBlocking {
        val form = CustomApiDraft()
        val scope = CoroutineScope(Dispatchers.Unconfined)
        var count = 0
        form.editKey("  ")
        form.submit(scope) { _, _, _, _ -> count++ }
        assertEquals(0, count)
        form.choose(ApiProtocol.GEMINI)
        form.editKey("dummy")
        val release = CompletableDeferred<Unit>()
        form.submit(scope) { protocol, url, model, value ->
            count++
            assertEquals(ApiProtocol.GEMINI, protocol)
            assertEquals(NuwaDefaults.DEFAULT_GEMINI_BASE_URL, url)
            assertEquals(NuwaDefaults.DEFAULT_GEMINI_MODEL, model)
            assertEquals("dummy", value)
            release.await()
        }
        form.submit(scope) { _, _, _, _ -> count++ }
        assertTrue(form.busy)
        assertEquals(1, count)
        release.complete(Unit)
        assertFalse(form.busy)
        assertNull(form.error)
    }

    @Test fun staleVerificationCannotReplaceEditedFieldsOrReportAnOldFailure() {
        val form = CustomApiDraft()
        val scope = CoroutineScope(Dispatchers.Unconfined)
        form.editKey("dummy")
        form.submit(scope) { _, _, _, _ -> error("simulated") }
        assertEquals("simulated", form.error)
        form.editModel("changed")
        assertNull(form.error)
        form.submit(scope) { _, _, _, _ -> awaitCancellation() }
        assertTrue(form.busy)
        form.editAddress("https://example.com/v1")
        assertFalse(form.busy)
        assertFalse(form.ready)
        form.editKey("dummy")
        form.submit(scope) { _, _, _, _ -> awaitCancellation() }
        form.discard()
        assertEquals("", form.key)
        assertFalse(form.busy)
        assertNull(form.error)
    }
}
