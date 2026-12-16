package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.ManagedKeyExchangeResult
import com.rankchord.nuwa.nativeapp.service.ReplyBilling
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

class ManagedRankAccessTest {
    private var state = AppSettings(
        authMode = AuthMode.RANKAI_FREE,
        rcAccessToken = "test",
        rcUser = RankChordAccountUser("a"),
    )
    private var writable = true
    private val accounts = AccountOperations({ state }) { _, next, _ ->
        if (writable) state = next
        writable
    }
    private val issued = ManagedKeyExchangeResult("user-a", "id", "strict_billing")

    @Test fun accountFailureNeverAuthorizesAPersonalOperation() = runBlocking {
        val access = ManagedRankAccess { _, _ -> null }
        assertTrue(runCatching { access.resolve(accounts.beginRankRequest()) }.isFailure)
        assertTrue(state.effectiveSecret.isEmpty())
        state = state.copy(rcRankaiApiKey = "old")
        assertTrue(runCatching { access.resolve(accounts.beginRankRequest(), force = true) }.isFailure)
        assertTrue(runCatching { access.resolve(accounts.beginRankRequest()) }.isSuccess)
    }

    @Test fun lateResponseAfterNewLoginDoesNotPublishEvenForSameUser() = runBlocking {
        for (id in listOf("a", "b")) {
            val started = CompletableDeferred<Unit>()
            val gate = CompletableDeferred<Unit>()
            val access = ManagedRankAccess { _, _ -> started.complete(Unit); gate.await(); issued }
            val pending = async { runCatching { access.resolve(accounts.beginRankRequest()) }.exceptionOrNull() }
            started.await()
            accounts.signOutRankChord()
            accounts.update(setOf(AuthMode.RANKAI_FREE)) {
                it.copy(rcAccessToken = "new", authMode = AuthMode.RANKAI_FREE, rcUser = RankChordAccountUser(id))
            }
            gate.complete(Unit)
            assertTrue(pending.await() is CancellationException)
            assertFalse(state.hasPersonalRankAIKey)
        }
    }

    @Test fun simultaneousReadsUseOneExchangeAndBillingTracksTheSelectedChannel() = runBlocking {
        var calls = 0
        val access = ManagedRankAccess { _, _ -> calls++; yield(); issued }
        List(12) { async { access.resolve(accounts.beginRankRequest()) } }.awaitAll()
        assertEquals(1, calls)
        assertTrue(state.hasPersonalRankAIKey)
        assertEquals(ReplyBilling.SOURCE_RANKAI_BILLED, ReplyBilling.resolveBillingSource(state))
        state = state.copy(authMode = AuthMode.API_KEY, apiKey = "own", apiBaseUrl = "https://api.rankai.rankchord.com/v1")
        assertEquals(ReplyBilling.SOURCE_RANKAI_BILLED, ReplyBilling.resolveBillingSource(state))
        assertSame(state, access.chatSettings(state, accounts.beginRankRequest()))
        assertEquals(1, calls)
    }

    @Test fun diskFailureDoesNotAdvanceAccessOrDiscloseAnUncommittedKey() = runBlocking {
        writable = false
        val access = ManagedRankAccess { _, _ -> issued }
        assertTrue(runCatching { access.resolve(accounts.beginRankRequest()) }.isFailure)
        assertTrue(state.effectiveSecret.isEmpty())
        assertFalse(state.hasPersonalRankAIKey)
    }
}
