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

/**
 * 云端 TTS 音频播放句柄协调器（`SpeechPlayback`）与可取消网络调用（`consumeCancellable`）单元测试。
 *
 * - 模块职责：验证 `Call.consumeCancellable` 在网络阻塞及响应体读取后的即时取消与迟到 PCM 拦截，
 *   以及 `SpeechPlayback` 在新旧播放协程并发切换与 `AudioTrack` 构建期取消时的所有权隔离。
 * - 调用链与依赖：被 `SpeechService.speakCloud` 与 `playPcm24k` 调用，桥接 OkHttp 请求取消与 Android `AudioTrack` 停止生命周期。
 * - 核心约束：
 *   1. 用户停止朗读取消协程时，无论请求正阻塞在 `execute()` 还是刚读完 PCM 字节准备返回，都必须立即触发 `Call.cancel()` 且严禁进入后续播放逻辑。
 *   2. 已取消的旧播放协程尝试调用 `playback.start` 时必须立即抛出 `CancellationException`，既不能启动自身播放，也不能误停已接管的新播放实例。
 *   3. 旧写入协程在 `finally` 块中延迟执行 `playback.finish("old")` 时，绝不能中断正在进行的新一轮播放。
 */
class SpeechPlaybackTest {
    /** 构造通过应用层拦截器在离线内存直接返回 2 字节 PCM 响应（不建立真实 Socket）的测试 `OkHttp` 调用。 */
    private fun offlineCall(onRequest: () -> Unit = {}): Call =
        OkHttpClient.Builder().addInterceptor { chain ->
            onRequest()
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                .code(200).message("OK").body(byteArrayOf(1, 2).toResponseBody()).build()
        }.build().newCall(Request.Builder().url("https://offline.invalid/speech").build())

    /**
     * 验证在请求执行期与响应体读取完成后的两个阻塞点取消工作协程时，底层 OkHttp `Call` 均被立即取消且播放计数保持为 0。
     */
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

    /**
     * 验证旧播放任务在构建音轨期间已被取消且新播放任务已启动时，旧任务的 `start` 抛 `CancellationException` 且其 `finish` 不会误停新音轨。
     */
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

    /**
     * 验证旧播放流被停止并替换为新播放流后，旧流延迟到达的 `finish("old")` 不会触发新流的 `stop` 回调。
     */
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

    /**
     * 验证未发生取消的正常读取完整返回响应体字节且不会误将已完成请求标记为取消。
     */
    @Test fun normalReadKeepsBytesAndDoesNotCancelCall() = runBlocking(Dispatchers.IO) {
        val call = offlineCall()
        val bytes = call.consumeCancellable { checkNotNull(it.body).bytes() }
        assertArrayEquals(byteArrayOf(1, 2), bytes)
        assertFalse(call.isCanceled())
    }
}
