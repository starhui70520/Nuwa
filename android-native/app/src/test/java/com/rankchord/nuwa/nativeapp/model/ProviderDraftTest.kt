package com.rankchord.nuwa.nativeapp.model

import com.rankchord.nuwa.nativeapp.ui.components.ApiVerification
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

class ProviderDraftTest {
    @Test fun knownRoutesSwitchTogetherButCustomRelaysRemainUntouched() {
        val openai = ProviderDraft("https://api.openai.com/v1", "gpt-model")
        assertEquals(ProviderDraft(NuwaDefaults.DEEPSEEK_ORIGIN, NuwaDefaults.DEFAULT_ANTHROPIC_MODEL),
            openai.forProtocol(ApiProtocol.ANTHROPIC))
        val thirdParty = openai.forProtocol(ApiProtocol.ANTHROPIC, thirdParty = true)
        assertEquals("https://api.anthropic.com", thirdParty.baseUrl)
        assertFalse(openai.canCarryKeyTo(thirdParty.baseUrl))
        assertFalse(openai.canCarryKeyTo("http://api.openai.com/v1"))
        assertFalse(openai.canCarryKeyTo("https://api.openai.com:8180/"))
        assertFalse(openai.canCarryKeyTo("https://api.openai.com@other.invalid/"))
        assertTrue(openai.canCarryKeyTo("https://API.OPENAI.com:443/v1/"))
        for (base in listOf("https://api.openai.com.invalid", "https://unit.invalid/api.anthropic.com",
            "https://api.deepseek.com:8181", "https://unit.invalid/v1")) {
            val relay = ProviderDraft(base, "custom")
            assertSame(relay, relay.forProtocol(ApiProtocol.GEMINI))
        }
    }

    @Test fun cancellationAndAnObsoleteReplyCannotMutateANewerForm() = runBlocking {
        val verification = ApiVerification()
        val gate = CompletableDeferred<Unit>()
        var saved = false
        verification.start(this) { gate.await(); saved = true }
        yield()
        assertTrue(verification.busy)
        verification.reset()
        gate.complete(Unit)
        verification.start(this) { error("new request") }
        yield()
        assertFalse(verification.busy)
        assertFalse(saved)
        assertEquals("new request", verification.error)
        verification.reset()
        assertNull(verification.error)
    }
}
