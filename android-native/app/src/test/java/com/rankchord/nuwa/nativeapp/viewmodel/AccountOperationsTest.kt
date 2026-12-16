package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import com.rankchord.nuwa.nativeapp.network.RankChordAuthResult
import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class AccountOperationsTest {
    private val first = RankChordAccountUser(id = "user-a", nickname = "First")
    private val other = RankChordAccountUser(id = "user-b")
    private var state = AppSettings(
        authMode = AuthMode.RANKAI_FREE, rcUser = first, rcAccessToken = "access",
        rcSessionId = "original", rcRefreshToken = "refresh", rcRankaiApiKey = "managed",
    )
    private var writable = true
    private val operations = AccountOperations({ state }) { prev, next, _ ->
        assertEquals(state, prev)
        if (writable) state = next
        writable
    }

    private fun auth(user: RankChordAccountUser = first) =
        RankChordAuthResult("rotated", "second", 123L, "", false, user)

    @Test
    fun lateRefreshProfileExchangeAndInvalidationCannotCrossSignIn() {
        for (user in listOf(first, other)) {
            val pending = operations.beginRankRequest()
            assertTrue(operations.update(setOf(AuthMode.RANKAI_FREE)) {
                it.copy(rcUser = user, rcAccessToken = "new-login")
            })
            val next = state
            assertThrows(CancellationException::class.java) { pending.settings() }
            assertThrows(CancellationException::class.java) { pending.refreshed(auth()) }
            assertFalse(pending.applyProfile(first))
            assertFalse(pending.updateIfActive { it.copy(rcRankaiApiKey = "late") })
            pending.invalid()
            assertEquals(next, state)
        }
    }

    @Test
    fun refreshPreservesAnEditedProfileAndRejectsWrongOwner() {
        val request = operations.beginRankRequest()
        val edited = first.copy(nickname = "New")
        assertTrue(request.applyProfile(edited))
        assertThrows(CancellationException::class.java) { request.refreshed(auth(other)) }
        assertFalse(request.applyProfile(other))
        request.refreshed(auth())
        assertFalse(request.applyProfile(first, background = true))
        assertEquals(edited, state.rcUser)
        assertEquals("rotated", state.rcAccessToken)
        assertEquals("second", state.rcRefreshToken)
        assertEquals("original", state.rcSessionId)
        assertEquals(123L, state.rcAccessExpiresAtSec)
    }

    @Test
    fun failedWriteDoesNotPublishOrInvalidateTheActiveAccount() {
        val request = operations.beginRankRequest()
        val old = state
        writable = false
        assertFalse(operations.signOutRankChord())
        assertThrows(CancellationException::class.java) { request.refreshed(auth()) }
        assertEquals(old, request.settings())
        writable = true
        assertTrue(operations.signOutRankChord())
        assertNull(state.rcUser)
        assertEquals("", state.rcRankaiApiKey)
        assertEquals("", state.rcRefreshToken)
        assertThrows(CancellationException::class.java) { request.settings() }
    }

    @Test
    fun latestBalanceWinsAndAccountChangeResetsThrottle() {
        val old = operations.beginBalance(10L, false)!!
        assertNull(operations.beginBalance(11L, false))
        val latest = operations.beginBalance(12L, true)!!
        assertFalse(old.updateIfLatest { it.copy(rcDailyQuotaMode = "old") })
        assertTrue(latest.updateIfLatest { it.copy(rcDailyQuotaMode = "new") })
        assertEquals("new", state.rcDailyQuotaMode)
        operations.update { it.copy(apiBaseUrl = "https://different.invalid") }
        assertFalse(latest.updateIfLatest { it })
        assertTrue(operations.beginBalance(13L, false) != null)
    }

    @Test
    fun newVerificationAndSignOutInvalidateInFlightConfiguration() {
        val old = operations.beginApiVerification()
        val current = operations.beginApiVerification()
        assertThrows(CancellationException::class.java) { old.apply { it } }
        assertTrue(current.apply { it.copy(apiKey = "new") })
        assertEquals("new", state.apiKey)
        val abandoned = operations.beginApiVerification()
        operations.signOutRankChord()
        assertThrows(CancellationException::class.java) { abandoned.apply { it.copy(apiKey = "late") } }
        assertEquals("new", state.apiKey)
    }
}
