package com.rankchord.nuwa.nativeapp.service

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import kotlin.math.sqrt
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * 模块职责：系统原生 TTS 分片话语队列（[NativeUtterances]）、可复用 TTS 引擎生命周期状态机（[NativeSpeechSession]）、原生语音识别会话超时守卫（[RecognitionSession]）及互斥非阻塞 PCM 录音器（[PcmRecording]）。
 * 调用链与依赖：作为纯状态与并发原语组件由 [SpeechService] 组合调用（通过泛型解耦 Android SDK 具体类以便单元测试）。
 * 核心约束与容错边界：
 * 1. 话语世代防串音：[NativeUtterances] 按 1800 字符切分长文（规避 Android `TextToSpeech.getMaxSpeechInputLength` 4000 字上限）并为每次播放生成唯一 UUID 前缀，迟到的旧批次回调无法误关新播放；若引擎在异步初始化途中被 `stop()`，立即释放半成品实例绝不复用。
 * 2. 识别收尾防卡死：[RecognitionSession.waitForResults] 在调用 `stopListening()` 后启动 2200ms 兜底定时器，防止部分国产 ROM 识别服务不回调 `onResults` 导致界面永久卡在“转写中”。
 * 3. 有界非阻塞麦克风采集：[PcmRecording.capture] 在 `microphone` [Mutex] 锁内以 16ms 轮询非阻塞读取 `AudioRecord`，实时计算 RMS 音量电平，并对内存 PCM 缓冲施加 7.8 MB（约 243 秒 16kHz 音频）硬上限防止 OOM。
 */
internal class NativeUtterances(text: String) {
    private val prefix = UUID.randomUUID().toString() + ":"
    val chunks = text.chunked(1800)

    /** 生成第 [index] 个文本分片的唯一 `utteranceId`。 */
    fun id(index: Int) = prefix + index

    /** 判断回调传入的 `utteranceId` [id] 是否归属当前这一次播放队列。 */
    fun contains(id: String?): Boolean {
        if (id == null || !id.startsWith(prefix)) return false
        return id.substring(prefix.length).toIntOrNull()?.let { it in chunks.indices } == true
    }
}

/**
 * 主线程独占的系统 TTS 引擎三态（未装 -> `initializing` -> `ready`）复用与当前朗读队列绑定状态机。
 */
internal class NativeSpeechSession<T : Any>(
    private val stopEngine: (T) -> Unit,
    private val releaseEngine: (T) -> Unit,
) {
    private var initializing: T? = null
    var ready: T? = null
        private set
    var current: NativeUtterances? = null
        private set

    fun begin(text: String): NativeUtterances {
        check(current == null)
        return NativeUtterances(text).also { current = it }
    }

    fun installing(engine: T) {
        check(initializing == null && ready == null)
        initializing = engine
    }

    fun initialized(queue: NativeUtterances): T? {
        if (current !== queue) return null
        ready = initializing ?: return null
        initializing = null
        return ready
    }

    fun completed(queue: NativeUtterances, id: String?): Boolean {
        if (current !== queue || id != queue.id(queue.chunks.lastIndex)) return false
        current = null
        return true
    }

    fun stop() {
        val wasActive = current != null
        current = null
        if (wasActive) ready?.let { runCatching { stopEngine(it) } }
        // An interrupted initialization cannot be reused by the next speaker.
        initializing?.let { runCatching { releaseEngine(it) } }
        initializing = null
    }

    fun shutdown() {
        stop()
        ready?.let { runCatching { releaseEngine(it) } }
        ready = null
    }
}

/**
 * 主线程独占的 `SpeechRecognizer` 实例所有权与 `stopListening` 结果等待超时保护容器。
 */
internal class RecognitionSession<T : Any> {
    var current: T? = null
        private set
    private var timeout: Job? = null

    fun attach(recognizer: T) {
        check(current == null)
        current = recognizer
    }

    fun waitForResults(scope: CoroutineScope, timeoutMs: Long = 2200L, onTimeout: () -> Unit) {
        val owner = current ?: return
        timeout?.cancel()
        timeout = scope.launch {
            delay(timeoutMs)
            if (current === owner) onTimeout()
        }
    }

    fun detach(): T? {
        val owner = current
        current = null
        timeout?.cancel()
        timeout = null
        return owner
    }
}

/** 抽象底层 16-bit PCM 麦克风采样源接口（解耦 Android `AudioRecord`）。 */
internal interface PcmSource {
    fun start()
    fun read(samples: ShortArray): Int
    fun stop()
    fun release()
}

/**
 * IO 线程独占的非阻塞 PCM 音频采集会话：通过 `Mutex` 确保快速连续启停时前一次硬件 `release()` 完成后才打开新录音器。
 */
internal class PcmRecording {
    @Volatile private var finished = false

    fun finish() {
        finished = true
    }

    suspend fun capture(microphone: Mutex, open: () -> PcmSource, onLevel: suspend (Float) -> Unit): ByteArray =
        microphone.withLock {
            currentCoroutineContext().ensureActive()
            if (finished) return@withLock ByteArray(0)
            val pcm = ByteArrayOutputStream()
            val samples = ShortArray(1024)
            val frame = ByteBuffer.allocate(samples.size * 2).order(ByteOrder.LITTLE_ENDIAN)
            val source = open()
            try {
                source.start()
                while (!finished) {
                    currentCoroutineContext().ensureActive()
                    val count = source.read(samples)
                    currentCoroutineContext().ensureActive()
                    if (count == 0) {
                        delay(16)
                        continue
                    }
                    check(count in 1..samples.size) { "无法读取麦克风录音" }
                    frame.clear()
                    var sum = 0.0
                    for (index in 0 until count) {
                        val sample = samples[index]
                        frame.putShort(sample)
                        sum += sample.toDouble() * sample
                    }
                    if (pcm.size() + frame.position() <= 7_800_000) pcm.write(frame.array(), 0, frame.position())
                    onLevel((sqrt(sum / count) / 16000.0).toFloat().coerceIn(0.08f, 1f))
                }
            } finally {
                runCatching { source.stop() }
                runCatching { source.release() }
            }
            currentCoroutineContext().ensureActive()
            pcm.toByteArray()
        }
}
