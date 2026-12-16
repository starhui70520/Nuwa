package com.rankchord.nuwa.nativeapp.service

import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class SpeechSessionsTest {
    @Test fun partialDoneAndPreviousReplayCannotClearTheCurrentMessage() {
        val speaker = NativeSpeechSession<Any>({}, {})
        val engine = Any()
        val text = "长".repeat(3601)
        val original = speaker.begin(text)
        speaker.installing(engine)
        assertSame(engine, speaker.initialized(original))
        assertEquals(listOf(1800, 1800, 1), original.chunks.map { it.length })
        assertFalse(speaker.completed(original, original.id(0)))
        assertFalse(speaker.completed(original, original.id(1)))
        assertSame(original, speaker.current)
        speaker.stop()
        val replay = speaker.begin(text)
        assertSame(engine, speaker.ready)
        assertNotEquals(original.id(2), replay.id(2))
        assertFalse(speaker.completed(original, original.id(2)))
        assertFalse(speaker.completed(replay, original.id(2)))
        assertFalse(replay.contains(original.id(0)))
        assertTrue(replay.contains(replay.id(0)))
        assertTrue(speaker.completed(replay, replay.id(2)))
        assertNull(speaker.current)
    }

    @Test fun failedOrInterruptedInitializationReleasesTheEngineAndCanBeRetried() {
        val released = mutableListOf<String>()
        val speaker = NativeSpeechSession<String>({}, { released += it })
        val first = speaker.begin("first")
        speaker.installing("failed")
        speaker.shutdown()
        assertNull(speaker.ready)
        speaker.begin("second")
        speaker.installing("interrupted")
        speaker.stop()
        val third = speaker.begin("third")
        speaker.installing("working")
        assertNull(speaker.initialized(first))
        assertEquals("working", speaker.initialized(third))
        assertEquals(listOf("failed", "interrupted"), released)
        speaker.shutdown()
        assertEquals(listOf("failed", "interrupted", "working"), released)
    }

    @Test fun recognizerTimeoutAndCallbacksBelongOnlyToTheOriginalOwner() = runBlocking {
        val session = RecognitionSession<Any>()
        val first = Any()
        val second = Any()
        val timedOut = CompletableDeferred<Any>()
        session.attach(first)
        session.waitForResults(this, 1) { timedOut.complete(first) }
        assertSame(first, session.detach())
        session.attach(second)
        assertFalse(session.current === first)
        session.waitForResults(this, 5) { timedOut.complete(second) }
        assertSame(second, withTimeout(2000) { timedOut.await() })
        assertSame(second, session.detach())
        assertNull(session.current)
    }

    private class Source(
        val events: MutableList<String>,
        val name: String,
        val reader: (ShortArray) -> Int,
    ) : PcmSource {
        override fun start() { events += "$name:start" }
        override fun read(samples: ShortArray): Int = reader(samples)
        override fun stop() { events += "$name:stop" }
        override fun release() { events += "$name:release" }
    }

    @Test fun readerOwnsPcmUntilFinishAndEmitsOnlyTheCurrentFrame() = runBlocking {
        val events = mutableListOf<String>()
        val recorder = PcmRecording()
        val source = Source(events, "a") {
            it[0] = 0x1234
            it[1] = -2
            2
        }
        val pcm = recorder.capture(Mutex(), { source }) { recorder.finish() }
        assertArrayEquals(byteArrayOf(0x34, 0x12, -2, -1), pcm)
        assertEquals(listOf("a:start", "a:stop", "a:release"), events)
    }

    @Test fun cancellationDuringReadReleasesOnlyAfterExitAndBeforeTheNextRecordingStarts() = runBlocking {
        val entered = CountDownLatch(1)
        val exit = CountDownLatch(1)
        val events = Collections.synchronizedList(mutableListOf<String>())
        val microphone = Mutex()
        val first = PcmRecording()
        val source = Source(events, "first") {
            entered.countDown()
            check(exit.await(3, TimeUnit.SECONDS))
            events += "first:read-exit"
            1
        }
        val job = launch(Dispatchers.IO) {
            first.capture(microphone, { source }) { error("cancelled recording emitted audio") }
        }
        try {
            assertTrue(entered.await(2, TimeUnit.SECONDS))
            job.cancel()
            val second = PcmRecording()
            val next = async(Dispatchers.IO) {
                second.capture(microphone, { Source(events, "second") { 1 } }) { second.finish() }
            }
            assertEquals(listOf("first:start"), events)
            exit.countDown()
            withTimeout(3000) { job.join(); next.await() }
            assertEquals(listOf(
                "first:start", "first:read-exit", "first:stop", "first:release",
                "second:start", "second:stop", "second:release",
            ), events)
        } finally {
            exit.countDown()
        }
    }

    @Test fun aReadFailureStillClosesTheMicrophoneAndAnEarlyFinishNeverOpensIt() = runBlocking {
        val events = mutableListOf<String>()
        val recorder = PcmRecording()
        val failure = runCatching {
            recorder.capture(Mutex(), { Source(events, "failed") { -1 } }) {}
        }.exceptionOrNull()
        assertTrue(failure is IllegalStateException)
        assertEquals(listOf("failed:start", "failed:stop", "failed:release"), events)
        recorder.finish()
        val empty = recorder.capture(Mutex(), { error("already finished") }) {}
        assertEquals(0, empty.size)
    }
}
