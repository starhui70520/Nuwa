package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Run on the serial stream dispatcher. Delayed publication cannot outlive this collection. */
internal class LiveReplyDelivery(
    private val reply: LiveReply,
    private val smooth: Boolean,
    private val isCurrent: () -> Boolean,
    private val publish: (ChatMessage) -> Unit,
    private val checkpoint: (ChatMessage) -> Unit,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private var publishedAt: Long? = null
    private var checkpointAt = clock()
    private var checkpointChars = reply.characters

    private fun interval(): Long = when {
        reply.characters > 10_000 -> if (smooth) 75L else 60L
        reply.characters > 4_000 -> if (smooth) 55L else 42L
        else -> if (smooth) 36L else 24L
    }

    private fun flush(now: Long) {
        if (!isCurrent()) return
        val value = reply.snapshot()
        if (!isCurrent()) return
        publishedAt = now
        publish(value)
        val since = now - checkpointAt
        val due = since >= 3000L || (reply.characters - checkpointChars >= 600 && since >= 1500L)
        if (due && isCurrent()) {
            checkpointAt = now
            checkpointChars = reply.characters
            checkpoint(value)
        }
    }

    suspend fun <T> collect(stream: suspend ((StreamEvent) -> Unit) -> T): T = coroutineScope {
        var pending: Job? = null
        try {
            stream { event ->
                if (isCurrent()) {
                    reply.accept(event)
                    val now = clock()
                    val wait = publishedAt?.let { interval() - (now - it) } ?: 0L
                    if (wait <= 0L) {
                        pending?.cancel()
                        pending = null
                        flush(now)
                    } else if (pending == null) {
                        pending = launch {
                            delay(wait.coerceAtLeast(16L))
                            pending = null
                            flush(clock())
                        }
                    }
                }
            }
        } finally {
            pending?.cancel()
        }
    }
}
