package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

/** UI-dispatcher ownership. Retries retire only their own predecessor, even when IDs
 * are repeated in another draft. A removed draft must never be recreated by a callback. */
internal class DraftUploads(private val scope: CoroutineScope) {
    private data class Key(val draft: String, val file: String)

    private val active = mutableMapOf<Key, Job>()

    fun <T> start(
        draft: String,
        file: String,
        request: AccountOperations.ChatRequest,
        onRevoked: () -> Unit,
        upload: suspend () -> T,
        onComplete: (Result<T>) -> Unit,
    ) {
        val key = Key(draft, file)
        active.remove(key)?.cancel()
        val job = scope.launch(start = CoroutineStart.LAZY) {
            val self = coroutineContext[Job]
            try {
                request.bind()
                val result = try {
                    Result.success(upload())
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    Result.failure(error)
                }
                coroutineContext.ensureActive()
                if (!request.isCurrent()) throw CancellationException("聊天渠道已更换")
                if (active[key] === self) onComplete(result)
            } catch (cancelled: CancellationException) {
                if (active[key] === self) onRevoked()
                throw cancelled
            } finally {
                if (active[key] === self) active.remove(key)
            }
        }
        active[key] = job
        job.start()
    }

    fun remove(draft: String, file: String) {
        active.remove(Key(draft, file))?.cancel()
    }

    fun clear(draft: String? = null) {
        for (key in active.keys.filter { draft == null || it.draft == draft }) active.remove(key)?.cancel()
    }
}
