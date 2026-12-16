package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.AuthMode
import com.rankchord.nuwa.nativeapp.model.RankChordAccountUser
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

class ChatRequestScopeTest {
    private val all = AppSettings(
        authMode = AuthMode.RANKAI_FREE, rcAccessToken = "session", rcRankaiApiKey = "personal",
        rcUser = RankChordAccountUser("fixture"), apiKey = "custom", dshToken = "saved",
    )
    private var current = all
    private var writable = true
    private val accounts = AccountOperations({ current }) { _, next, _ ->
        if (writable) current = next
        writable
    }

    @Test fun invalidLoginRequiresUserSelectionEvenWithOtherPaidChannels() {
        accounts.beginRankRequest().invalid()
        assertEquals(AuthMode.RANKAI_FREE, current.authMode)
        assertFalse(current.shouldShowLegacyFreeUpgrade)
        assertFalse(current.hasActiveCredential)
        assertEquals("", current.effectiveSecret)
        assertEquals("custom", current.apiKey)
        assertEquals("saved", current.dshToken)
        accounts.update { it.copy(authMode = AuthMode.API_KEY) }
        assertTrue(current.hasActiveCredential)
        assertEquals("custom", current.effectiveSecret)
    }

    @Test fun deepSeekLogoutNeverSpendsFromOtherAccounts() {
        current = all.copy(authMode = AuthMode.DEEPSEEK_ACCOUNT)
        assertTrue(accounts.signOutDeepSeek())
        assertEquals(AuthMode.DEEPSEEK_ACCOUNT, current.authMode)
        assertFalse(current.hasActiveCredential)
        assertEquals("", current.effectiveSecret)
        assertTrue(current.hasPersonalRankAIKey)
        accounts.update { it.copy(authMode = AuthMode.RANKAI_FREE) }
        assertEquals("personal", current.effectiveSecret)
    }

    @Test fun onlyACommittedChangeToTheActiveRouteStopsWork() = runBlocking {
        val original = accounts.beginChatRequest()
        val job = launch(start = CoroutineStart.UNDISPATCHED) { original.bind(); awaitCancellation() }
        writable = false
        assertFalse(accounts.signOutRankChord())
        assertTrue(job.isActive)
        writable = true
        accounts.signOutDeepSeek()
        accounts.update { it.copy(thinkingEnabled = true, rcRankaiApiKey = "renewed") }
        assertTrue(job.isActive)
        accounts.update { it.copy(authMode = AuthMode.API_KEY) }
        assertTrue(job.isCancelled)
        assertFalse(original.isCurrent())
        job.join()
    }

    @Test fun sameUserReloginCannotAdoptALateRequestOrItsChildren() = runBlocking {
        val old = accounts.beginChatRequest()
        val gate = CompletableDeferred<Unit>()
        var nextStage = false
        val parent = launch(start = CoroutineStart.UNDISPATCHED) {
            old.bind()
            launch(start = CoroutineStart.UNDISPATCHED) { gate.await() }.join()
            nextStage = true
        }
        accounts.signOutRankChord()
        accounts.update(setOf(AuthMode.RANKAI_FREE)) { all }
        gate.complete(Unit)
        parent.join()
        assertFalse(nextStage)
        assertTrue(runCatching { old.bind() }.exceptionOrNull() is CancellationException)
        assertTrue(accounts.beginChatRequest().isCurrent())
    }

    @Test fun draftWorkerThatIgnoresCancellationCannotPublishAfterLogout() = runBlocking {
        val transfers = DraftUploads(this)
        val late = CompletableDeferred<String>()
        val changes = mutableListOf<String>()
        transfers.start("chat", "file", accounts.beginChatRequest(), onRevoked = { changes.add("local") },
            upload = { withContext(NonCancellable) { late.await() } },
            onComplete = { changes.add(it.getOrThrow()) })
        yield()
        accounts.signOutRankChord()
        late.complete("retired server id")
        yield()
        assertEquals(listOf("local"), changes)
    }

    @Test fun retriesAndRemovalOnlyAffectTheOwningDraft() = runBlocking {
        val transfers = DraftUploads(this)
        val changes = mutableListOf<String>()
        val waits = (1..3).map { CompletableDeferred<String>() }
        fun start(draft: String, index: Int) {
            transfers.start(draft, "same", accounts.beginChatRequest(), onRevoked = { changes.add("revoked") },
                upload = { waits[index].await() }, onComplete = { changes.add(it.getOrThrow()) })
        }
        start("a", 0)
        start("b", 1)
        yield()
        start("a", 2)
        transfers.remove("b", "same")
        waits.forEachIndexed { i, job -> job.complete(i.toString()) }
        yield()
        assertEquals(listOf("2"), changes)
    }
}
