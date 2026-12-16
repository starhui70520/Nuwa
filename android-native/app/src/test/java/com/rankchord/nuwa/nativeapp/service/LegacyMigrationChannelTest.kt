package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream

class LegacyMigrationChannelTest {
    @Test fun cancellationReleasesWebViewAndStreamsWithoutAnIndependentWatchdog() = runBlocking {
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val input = LegacyMigrationChannel(done)
        val released = mutableListOf<String>()
        val job = launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                input.consume({ error("No message expected") }, {})
                error("Cancellation must propagate")
            } catch (error: CancellationException) {
                assertFalse(currentCoroutineContext().isActive)
                throw error
            } finally {
                input.release(
                    { released.add("page") }, { released.add("streams") },
                    Dispatchers.Unconfined, Dispatchers.Unconfined,
                )
            }
        }
        withTimeout(2_000) { job.cancelAndJoin() }
        assertTrue(done.isCancelled)
        assertTrue(job.isCancelled)
        assertEquals(listOf("page", "streams"), released)
        input.accept("late reply")
        assertTrue(job.children.none())
    }

    @Test fun cleanupStillClosesStreamsWhenPageTeardownFails() = runBlocking {
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val input = LegacyMigrationChannel(done)
        var closed = false
        val result = runCatching {
            input.release(
                { error("simulated page shutdown") }, { closed = true },
                Dispatchers.Unconfined, Dispatchers.Unconfined,
            )
        }
        assertTrue(result.isFailure)
        assertTrue(closed)
    }

    @Test fun idleAndUnexpectedMessagesCannotCompleteAnOrigin() = runBlocking {
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val input = LegacyMigrationChannel(done, 20)
        val result = withTimeout(2_000) { input.consume({ true }, {}) }
        assertFalse(result.first)
        assertTrue(result.second.orEmpty().contains("timeout"))
        val overflow = CompletableDeferred<Pair<Boolean, String?>>()
        val extra = LegacyMigrationChannel(overflow)
        extra.accept("first")
        extra.accept("second")
        assertFalse(overflow.await().first)
    }

    @Test fun acknowledgementOnlyFollowsACompletedWriteAndTheSourceRemainsIntact() = runBlocking {
        val source = listOf("a", "b", "done")
        val copied = ByteArrayOutputStream()
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val messages = LegacyMigrationChannel(done)
        var index = 0
        messages.accept(source.first())
        val result = messages.consume({ part ->
            if (part == "done") done.complete(true to null) else copied.write(part.toByteArray())
            true
        }) { acknowledged ->
            assertTrue(acknowledged)
            index++
            assertEquals(index, copied.size())
            messages.accept(source[index])
        }
        assertTrue(result.first)
        assertEquals("ab", copied.toString("UTF-8"))
        assertEquals(listOf("a", "b", "done"), source)
    }

    @Test fun incompleteOrOversizedSessionBuffersNeverReachTheDecoder() {
        assertThrows(IllegalArgumentException::class.java) { LegacySessionBuffer(0) }
        assertThrows(IllegalArgumentException::class.java) {
            LegacySessionBuffer(LegacyMigrationChannel.MAX_SESSION_CHARS + 1)
        }
        val buffer = LegacySessionBuffer(5)
        buffer.append("ab")
        assertThrows(IllegalStateException::class.java) { buffer.finish() }
        assertThrows(IllegalArgumentException::class.java) { buffer.append("cdef") }
        buffer.append("cde")
        assertEquals("abcde", buffer.finish())
    }

    @Test fun builtInDocumentTargetsOnlyTheTwoLegacyOriginsAndReadonlyStores() {
        val nonce = "0123456789abcdef".repeat(2)
        for (origin in listOf("http://localhost", "https://localhost")) {
            assertEquals(origin + "/__nuwa_legacy_migrate__.html", LegacyMigrationDocument.target(origin))
            val html = LegacyMigrationDocument.html(origin, nonce)
            assertTrue(html.contains("window.top!==window"))
            assertTrue(html.contains("location.origin!=='" + origin + "'"))
            assertTrue(html.contains("frame-src 'none'"))
            assertTrue(html.contains("'readonly'"))
            assertFalse(html.contains("'readwrite'"))
            assertFalse(html.contains("AndroidLegacyBridge"))
        }
        assertThrows(IllegalArgumentException::class.java) {
            LegacyMigrationDocument.html("https://example.test", nonce)
        }
    }
}
