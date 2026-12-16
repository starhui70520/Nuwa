package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ForegroundSyncTest {
    @Test fun leavingBeforeCatalogReadyDoesNotStartNetworkWork() = runBlocking {
        val catalog = Job()
        var requests = 0
        val sync = ForegroundSync(this) { requests++ }
        val waiter = launch(start = CoroutineStart.UNDISPATCHED) { sync.afterStartup(catalog) }
        assertFalse(waiter.isCompleted)
        waiter.cancelAndJoin()
        catalog.complete()
        yield()
        assertEquals(0, requests)
        sync.afterStartup(catalog)
        yield()
        assertEquals(1, requests)
    }

    @Test fun migrationFinishesIndependentlyAndReentryReadsTheNewAccount() = runBlocking {
        val catalog = Job()
        val first = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val observed = mutableListOf<Int>()
        var account = 7
        val sync = ForegroundSync(this) {
            observed += account
            if (observed.size == 1) {
                first.complete(Unit)
                release.await()
            }
        }
        val activity = launch(start = CoroutineStart.UNDISPATCHED) { sync.afterStartup(catalog) }
        assertTrue(observed.isEmpty())
        catalog.complete()
        try {
            withTimeout(5_000) {
                first.await()
                activity.join()
                catalog.join()
            }
            val paused = launch(start = CoroutineStart.UNDISPATCHED) { sync.afterStartup(catalog) }
            paused.cancelAndJoin()
            val next = launch(start = CoroutineStart.UNDISPATCHED) { sync.afterStartup(catalog) }
            assertFalse(next.isCompleted)
            assertEquals(listOf(7), observed)
            account = 8
            release.complete(Unit)
            withTimeout(5_000) { next.join() }
            yield()
            assertEquals(listOf(7, 8), observed)
        } finally {
            release.complete(Unit)
        }
    }

    @Test fun clearingTheOwnerCancelsWorkAndPreventsLateStarts() = runBlocking {
        val owner = Job()
        var calls = 0
        val started = CompletableDeferred<Unit>()
        val sync = ForegroundSync(CoroutineScope(coroutineContext + owner)) {
            calls++
            started.complete(Unit)
            CompletableDeferred<Unit>().await()
        }
        try {
            sync.afterStartup(null)
            withTimeout(5_000) { started.await() }
        } finally {
            owner.cancelAndJoin()
        }
        sync.afterStartup(null)
        yield()
        assertEquals(1, calls)
    }
}
