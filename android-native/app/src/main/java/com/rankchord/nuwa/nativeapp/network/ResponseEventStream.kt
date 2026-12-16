package com.rankchord.nuwa.nativeapp.network

import okio.BufferedSource
import java.io.FilterInputStream
import java.io.InputStream
import java.io.InterruptedIOException
import java.net.SocketTimeoutException
import java.util.concurrent.TimeUnit

/**
 * Some gateways keep an SSE body open after the final marker. Bound only that tail,
 * with a little more time for usage sent after a finish reason. An absolute deadline
 * prevents heartbeats from extending the wait. An earlier caller deadline still wins.
 */
internal class ResponseEventStream(
    private val source: BufferedSource,
    private val now: () -> Long = System::nanoTime,
) : FilterInputStream(source.inputStream()) {
    private var tailDeadline: Long? = null

    fun expectEnd(definitive: Boolean) {
        val timeout = source.timeout()
        val next = now() + TimeUnit.MILLISECONDS.toNanos(if (definitive) 500L else 1_500L)
        if (tailDeadline?.let { it - next <= 0 } == true) return
        if (timeout.hasDeadline() && timeout.deadlineNanoTime() - next <= 0) return
        tailDeadline = next
        timeout.deadlineNanoTime(next)
    }

    private fun ended() = tailDeadline?.let { now() - it >= 0 } == true

    override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (ended()) return -1
        return try {
            super.read(bytes, offset, length)
        } catch (failure: InterruptedIOException) {
            val timedOut = failure is SocketTimeoutException || failure.message == "deadline reached"
            if (timedOut && ended() && !Thread.currentThread().isInterrupted) -1 else throw failure
        }
    }
}

internal fun InputStream.expectResponseEnd(definitive: Boolean = true) {
    (this as? ResponseEventStream)?.expectEnd(definitive)
}
