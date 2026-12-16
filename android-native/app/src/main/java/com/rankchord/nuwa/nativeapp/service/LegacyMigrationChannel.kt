package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** One outstanding local-page message. The next slice is requested only after the prior IO operation returns. */
internal class LegacyMigrationChannel(
    private val done: CompletableDeferred<Pair<Boolean, String?>>,
    private val idleMillis: Long = 45_000,
) {
    private val inbox = Channel<String>(1)

    init {
        done.invokeOnCompletion { inbox.close() }
    }

    fun accept(value: String?) {
        if (done.isCompleted) return
        if (value == null || value.length > MAX_MESSAGE_CHARS || inbox.trySend(value).isFailure) {
            fail("Invalid legacy migration message")
        }
    }

    fun fail(message: String) {
        done.complete(false to message)
    }

    suspend fun consume(
        process: (String) -> Boolean,
        acknowledge: suspend (Boolean) -> Unit,
    ): Pair<Boolean, String?> {
        while (!done.isCompleted) {
            // This timeout belongs to the calling job. No independent watchdog survives cancellation.
            val next = withTimeoutOrNull(idleMillis) { inbox.receiveCatching().getOrNull() }
            if (done.isCompleted) break
            if (next == null) {
                fail("Legacy migration idle timeout")
                break
            }
            currentCoroutineContext().ensureActive()
            val result = process(next)
            if (!done.isCompleted) acknowledge(result)
        }
        return done.await()
    }

    suspend fun release(
        stopPage: () -> Unit,
        closeStreams: () -> Unit,
        main: CoroutineDispatcher = Dispatchers.Main.immediate,
        io: CoroutineDispatcher = Dispatchers.IO,
    ) = withContext(NonCancellable) {
        done.cancel()
        inbox.cancel()
        try {
            withContext(main) { stopPage() }
        } finally {
            withContext(io) { closeStreams() }
        }
    }

    companion object {
        const val MAX_MESSAGE_CHARS = 8 * 1024 * 1024
        const val FILE_SLICE_BYTES = 384 * 1024
        const val SESSION_SLICE_CHARS = 400_000
        const val MAX_SESSION_CHARS = 16 * 1024 * 1024
        const val MAX_VAULT_BYTES = MAX_SESSION_CHARS * 4
        const val MAX_FILE_BYTES = 8L * 1024 * 1024 * 1024
        const val SPACE_RESERVE = 128L * 1024 * 1024
    }
}

internal class LegacySessionBuffer(private val expected: Int) {
    init {
        require(expected in 1..LegacyMigrationChannel.MAX_SESSION_CHARS)
    }
    private val data = StringBuilder(minOf(expected, LegacyMigrationChannel.SESSION_SLICE_CHARS))

    fun append(chunk: String) {
        require(chunk.isNotEmpty() && chunk.length <= LegacyMigrationChannel.SESSION_SLICE_CHARS)
        require(chunk.length <= expected - data.length)
        data.append(chunk)
    }

    fun finish(): String {
        check(data.length == expected)
        return data.toString()
    }
}
