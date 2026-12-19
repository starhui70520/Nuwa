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

/**
 * 原生 TTS 分段会话（`NativeSpeechSession`）、ASR 识别会话（`RecognitionSession`）与 PCM 录音器（`PcmRecording`）单元测试。
 *
 * - 模块职责：验证长文本 1800 字分段朗读与跨轮重播 Utterance ID 隔离、TTS 引擎初始化失败/中断释放与重试、
 *   语音识别超时回调归属隔离，以及麦克风 PCM 16-bit 小端字节序采集在并发取消与异常退出下的互斥锁安全。
 * - 调用链与依赖：作为 `SpeechService` 的纯 JVM 状态与并发控制内核，解耦 Android `TextToSpeech`、`SpeechRecognizer` 与 `AudioRecord` 硬件依赖。
 * - 核心约束：
 *   1. 长文本按 1800 字符切块排队，仅最后一块完成才结束会话；停止后重播生成全新队列代次，旧轮迟到的 `onDone` 回调绝不能清除当前新朗读状态。
 *   2. TTS 引擎在 `installing` 期间若遭遇 `stop()` 或 `shutdown()`，必须确保销毁释放底层实例且后续重试可正常创建新引擎。
 *   3. `PcmRecording.capture` 在协程取消时必须等待阻塞 `read()` 真正退出并依序执行 `stop` -> `release` 后才释放麦克风 `Mutex`，严禁在旧读取线程仍在访问硬件时提前放行下一轮录音。
 */
class SpeechSessionsTest {
    /**
     * 验证 3601 字长文本按 `1800 + 1800 + 1` 分块朗读，前序分块完成与上一轮重播遗留的尾块完成回调均不会误清空当前活跃朗读会话。
     */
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

    /**
     * 验证 TTS 引擎异步初始化期间被关闭或中断时立即释放半成品引擎、拒绝过期初始化回调，并支持下一轮朗读重新初始化。
     */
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

    /**
     * 验证 `RecognitionSession` 在解绑旧识别器并绑定新识别器后，旧会话的等待超时定时器自动作废，仅新识别器会话能触发超时收尾回调。
     */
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

    /** 记录 `start` / `stop` / `release` 生命周期事件顺序的内存模拟麦克风 `PcmSource`。 */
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

    /**
     * 验证 `PcmRecording` 正确将 16-bit 有符号采样数组编码为小端字节序 PCM 数据，并在 `finish()` 后严格按 `start -> stop -> release` 释放音频源。
     */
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

    /**
     * 验证麦克风阻塞读取期间取消首次录音并立即发起第二次录音时，第二次录音严格等待首次读取线程退出并完成 `stop` 与 `release` 后才开始 `second:start`。
     */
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

    /**
     * 验证底层 `read` 返回负数错误码时仍保证执行 `stop` 与 `release` 关闭麦克风，且在调用 `capture` 前已提前 `finish()` 时不会打开硬件设备。
     */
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
