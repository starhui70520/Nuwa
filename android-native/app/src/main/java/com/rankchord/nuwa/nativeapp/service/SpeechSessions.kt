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

/** A replay of the same message needs a new ID for every native callback. */
internal class NativeUtterances(text: String) {
    private val prefix = UUID.randomUUID().toString() + ":"
    val chunks = text.chunked(1800)

    fun id(index: Int) = prefix + index
    fun contains(id: String?): Boolean {
        if (id == null || !id.startsWith(prefix)) return false
        return id.substring(prefix.length).toIntOrNull()?.let { it in chunks.indices } == true
    }
}

/** Main-thread lifecycle for a reusable TTS engine and its current queue. */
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

/** Main-thread ownership keeps a late callback or timeout out of the next recording. */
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

internal interface PcmSource {
    fun start()
    fun read(samples: ShortArray): Int
    fun stop()
    fun release()
}

/** Only the IO reader touches the recorder or buffer. A quick restart waits for its release. */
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
