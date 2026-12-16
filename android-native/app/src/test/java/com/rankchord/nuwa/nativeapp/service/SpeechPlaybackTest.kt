package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.network.consumeCancellable
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class SpeechPlaybackTest {
    // An application interceptor always returns the response, without opening a socket.
    private fun offlineCall(onRequest: () -> Unit = {}): Call =
        OkHttpClient.Builder().addInterceptor { chain ->
            onRequest()
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                .code(200).message("OK").body(byteArrayOf(1, 2).toResponseBody()).build()
        }.build().newCall(Request.Builder().url("https://offline.invalid/speech").build())

    @Test fun stopCancelsBlockedCallAndRejectsLatePcm() = runBlocking {
        // Pause either in execute() or after the bytes arrive, before returning to playback.
        for (afterRead in listOf(false, true)) {
            val entered = CompletableDeferred<Unit>()
            val unblock = CountDownLatch(1)
            fun block() {
                entered.complete(Unit)
                check(unblock.await(10, TimeUnit.SECONDS))
            }
            val call = offlineCall { if (!afterRead) block() }
            val plays = AtomicInteger()
            val worker = launch(Dispatchers.IO) {
                call.consumeCancellable { res ->
                    val pcm = checkNotNull(res.body).bytes()
                    if (afterRead) block()
                    pcm
                }
                plays.incrementAndGet()
            }
            try {
                withTimeout(5_000L) { entered.await() }
                worker.cancel()
                assertTrue("Call was still running after cancellation", call.isCanceled())
            } finally {
                unblock.countDown()
                withTimeout(5_000L) { worker.join() }
            }
            assertEquals(0, plays.get())
        }
    }

    @Test fun cancelDuringTrackConstructionCannotStartOrStopReplacement() {
        val events = mutableListOf<String>()
        val oldOwner = Job()
        val newOwner = Job()
        val playback = SpeechPlayback<String> { events.add("stop $it") }
        oldOwner.cancel()
        playback.stop()
        playback.start(newOwner, "new") { events.add("play $it") }
        assertThrows(CancellationException::class.java) {
            playback.start(oldOwner, "old") { events.add("play $it") }
        }
        playback.finish("old")
        newOwner.cancel()
        playback.stop()
        playback.finish("new")
        assertEquals(listOf("play new", "stop new"), events)
    }

    @Test fun oldWriterFinishingDoesNotStopNewPlayback() {
        val events = mutableListOf<String>()
        val playback = SpeechPlayback<String> { events.add("stop $it") }
        val old = Job()
        playback.start(old, "old") { events.add("play $it") }
        old.cancel()
        playback.stop()
        playback.start(Job(), "new") { events.add("play $it") }
        playback.finish("old")
        assertEquals(listOf("play old", "stop old", "play new"), events)
        playback.finish("new")
        assertEquals(listOf("play old", "stop old", "play new", "stop new"), events)
    }

    @Test fun normalReadKeepsBytesAndDoesNotCancelCall() = runBlocking(Dispatchers.IO) {
        val call = offlineCall()
        val bytes = call.consumeCancellable { checkNotNull(it.body).bytes() }
        assertArrayEquals(byteArrayOf(1, 2), bytes)
        assertFalse(call.isCanceled())
    }
}
