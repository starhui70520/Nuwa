package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MediaCleanupQueueTest {
    @Test fun removalWhileReadingAnotherDraftWaitsForIdleAndRetainsColdScanOnBlockedWrite() = runBlocking {
        var busy = true
        val attempts = mutableListOf<MediaCleanupQueue.Batch>()
        val queue = MediaCleanupQueue(this, { !busy }, { batch ->
            attempts += batch
            attempts.size != 1
        }, { throw it })
        queue.request(listOf("draft-a"))
        queue.request(listOf("draft-b"), setOf("old-portrait"))
        yield()
        assertTrue(attempts.isEmpty())
        busy = false
        queue.resume()
        yield()
        assertEquals(1, attempts.size)
        assertEquals(setOf("draft-a", "draft-b"), attempts.first().files)
        assertTrue(attempts.first().cold)
        queue.resume()
        yield()
        assertEquals(attempts.first(), attempts.last())
        queue.resume()
        yield()
        assertEquals(2, attempts.size)
        queue.request(listOf("draft-c"))
        yield()
        assertFalse(attempts.last().cold)
        assertEquals(setOf("draft-c"), attempts.last().files)
    }

    @Test fun concurrentRemovalDuringRecoveryCannotBeLostOrRunTwoCollectors() = runBlocking {
        val hold = CompletableDeferred<Unit>()
        val attempts = mutableListOf<MediaCleanupQueue.Batch>()
        val queue = MediaCleanupQueue(this, { true }, { batch ->
            attempts += batch
            if (attempts.size == 1) { hold.await(); false } else true
        }, { throw it })
        queue.request(listOf("a"))
        yield()
        queue.request(listOf("b"))
        yield()
        assertEquals(1, attempts.size)
        hold.complete(Unit)
        yield()
        assertEquals(2, attempts.size)
        assertEquals(setOf("a", "b"), attempts.last().files)
    }

    @Test fun recoverableIoFailureCannotCauseALoopOrDropPortrait() = runBlocking {
        var failed = 0
        var calls = 0
        val queue = MediaCleanupQueue(this, { true }, { batch ->
            assertEquals(setOf("avatar"), batch.portraits)
            if (++calls == 1) throw java.io.IOException()
            true
        }, { failed++ })
        queue.request(retired = setOf("avatar"))
        yield()
        yield()
        assertEquals(1, calls)
        queue.resume()
        yield()
        assertEquals(2, calls)
        assertEquals(1, failed)
    }
}
