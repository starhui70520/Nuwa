package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.ChatSession
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Monotonically ordered, crash-safe, single-writer persistence coordinator for [ChatSession]s.
 *
 * Guarantees:
 * 1. **Zero stale-checkpoint rollback**: every finalized [enqueueCommit] advances a per-session
 *    monotonic `commitSeq`; mid-stream [enqueueCheckpoint] calls carry the stream's `expectedCommitSeq`
 *    and are atomically rejected if any newer commit has occurred (or if a finalized commit is queued).
 * 2. **Zero lost saves on race**: drain re-arming never reads-and-rewrites stale entries into the map.
 * 3. **Zero silent write failure**: if disk persistence throws (lock/IO/OOM), the entry stays queued
 *    (unless superseded by a newer commit), retries with exponential backoff, and notifies [onPersistFailure].
 * 4. **Read-your-writes consistency**: [peekLatestSession] returns any queued, in-flight, or retry-pending
 *    snapshot in O(1), and [runDbRead] / [runDbMutation] serialize cleanly onto the single writer dispatcher.
 * 5. **Guaranteed WAL checkpointing**: tracks [walDirty] across completed writes so background flushes
 *    always checkpoint dirty WAL frames into the main `.db` file even when the queue already drained.
 */
class SessionPersistenceCoordinator(
    private val writerDispatcher: CoroutineDispatcher,
    private val saveSession: (session: ChatSession, updateSearchIndex: Boolean) -> Unit,
    private val checkpointWal: (truncate: Boolean) -> Unit,
    private val onPersistError: (sessionId: String, err: Throwable, consecutiveFailures: Int) -> Unit = { _, _, _ -> },
    private val onPersistRecovered: () -> Unit = {},
    private val retryDelaysMs: LongArray = DEFAULT_RETRY_DELAYS_MS,
) {
    private data class QueuedSave(
        val session: ChatSession,
        val commitSeq: Long,
        val checkpointSeq: Long,
        val isCheckpoint: Boolean,
    ) {
        fun isNewerThan(other: QueuedSave): Boolean {
            if (commitSeq != other.commitSeq) return commitSeq > other.commitSeq
            // At the same commitSeq, `checkpointSeq == 0` is the initial PENDING turn commit,
            // and mid-stream checkpoints (1, 2, ...) strictly supersede it and older checkpoints
            // with additional streamed text. Any finalized turn commit bumps `commitSeq` higher.
            return checkpointSeq > other.checkpointSeq
        }

        fun isAtLeastAsNewAs(other: QueuedSave): Boolean =
            commitSeq > other.commitSeq || (commitSeq == other.commitSeq && checkpointSeq >= other.checkpointSeq)
    }

    private val scope = CoroutineScope(SupervisorJob() + writerDispatcher)
    private val globalSeq = AtomicLong(0L)
    private val checkpointCounter = AtomicLong(0L)

    /** Latest finalized commit (or deletion tombstone) sequence per session ID. */
    private val latestCommitSeq = ConcurrentHashMap<String, Long>()
    private val deletedTombstoneSeq = ConcurrentHashMap<String, Long>()

    /** Pending writes waiting for the single writer thread. */
    private val pending = ConcurrentHashMap<String, QueuedSave>()

    /** Currently executing write on the writer thread (exposed for O(1) read-your-writes). */
    private val inFlight = ConcurrentHashMap<String, QueuedSave>()

    /** Latest snapshot whose write failed and is awaiting automatic retry. */
    private val retryBuffer = ConcurrentHashMap<String, QueuedSave>()

    private val drainScheduled = AtomicBoolean(false)
    private val retryScheduled = AtomicBoolean(false)
    private val walDirty = AtomicBoolean(false)
    private val consecutiveFailures = AtomicLong(0L)

    fun currentCommitSeq(sessionId: String): Long = latestCommitSeq[sessionId] ?: 0L

    /** Enqueues a finalized, authoritative session state (e.g. send, reply done/stopped/error, edit, branch). */
    fun enqueueCommit(session: ChatSession): Long {
        val seq = globalSeq.incrementAndGet()
        deletedTombstoneSeq.remove(session.id)
        latestCommitSeq.compute(session.id) { _, prev ->
            if (prev == null || seq > prev) seq else prev
        }
        val item = QueuedSave(
            session = session,
            commitSeq = seq,
            checkpointSeq = 0L,
            isCheckpoint = false,
        )
        pending.compute(session.id) { _, existing ->
            if (existing == null || item.isNewerThan(existing)) item else existing
        }
        // Supersede any stale retry entry for the same session.
        retryBuffer.computeIfPresent(session.id) { _, prev ->
            if (item.isNewerThan(prev)) null else prev
        }
        triggerDrain()
        return seq
    }

    /**
     * Enqueues a best-effort mid-stream crash-recovery checkpoint (marked STOPPED on disk).
     * Atomically rejected if any newer commit or deletion occurred since [expectedCommitSeq].
     */
    fun enqueueCheckpoint(session: ChatSession, expectedCommitSeq: Long): Boolean {
        val deletedAt = deletedTombstoneSeq[session.id]
        if (deletedAt != null && deletedAt >= expectedCommitSeq) return false
        val currentSeq = latestCommitSeq[session.id] ?: 0L
        if (currentSeq > expectedCommitSeq) return false

        val ckptSeq = checkpointCounter.incrementAndGet()
        val item = QueuedSave(
            session = session,
            commitSeq = expectedCommitSeq,
            checkpointSeq = ckptSeq,
            isCheckpoint = true,
        )
        var accepted = false
        pending.compute(session.id) { _, existing ->
            val liveSeq = latestCommitSeq[session.id] ?: 0L
            val delAt = deletedTombstoneSeq[session.id]
            if (liveSeq > expectedCommitSeq || (delAt != null && delAt >= expectedCommitSeq)) {
                existing
            } else if (existing == null || item.isNewerThan(existing)) {
                accepted = true
                item
            } else {
                existing
            }
        }
        if (accepted) {
            triggerDrain()
        }
        return accepted
    }

    /** Marks sessions as deleted so no queued or racing checkpoint/commit can resurrect them. */
    fun markDeleted(ids: Collection<String>) {
        if (ids.isEmpty()) return
        val seq = globalSeq.incrementAndGet()
        for (id in ids) {
            deletedTombstoneSeq[id] = seq
            latestCommitSeq[id] = seq
            pending.remove(id)
            retryBuffer.remove(id)
        }
    }

    fun markAllDeleted() {
        val seq = globalSeq.incrementAndGet()
        val allIds = HashSet<String>().apply {
            addAll(latestCommitSeq.keys)
            addAll(pending.keys)
            addAll(inFlight.keys)
            addAll(retryBuffer.keys)
        }
        for (id in allIds) {
            deletedTombstoneSeq[id] = seq
            latestCommitSeq[id] = seq
        }
        pending.clear()
        retryBuffer.clear()
    }

    /**
     * Read-your-writes O(1) lookup of any full session snapshot still queued, writing, or awaiting retry.
     * Prevents `selectSession` / `loadFullSession` from ever loading stale SQLite data!
     */
    fun peekLatestSession(sessionId: String): ChatSession? {
        val delAt = deletedTombstoneSeq[sessionId]
        val candidates = listOfNotNull(pending[sessionId], inFlight[sessionId], retryBuffer[sessionId])
            .filter { it.session.hasLoadedMessages && (delAt == null || it.commitSeq > delAt) }
        if (candidates.isEmpty()) return null
        var best = candidates[0]
        for (i in 1 until candidates.size) {
            if (candidates[i].isNewerThan(best)) {
                best = candidates[i]
            }
        }
        return best.session
    }

    fun hasPendingOrFailedWrites(): Boolean =
        pending.isNotEmpty() || inFlight.isNotEmpty() || retryBuffer.isNotEmpty()

    fun retryFailedNow() {
        requeueRetriesIntoPending()
        if (pending.isNotEmpty()) {
            triggerDrain()
        }
    }

    /** Executes a DB read serialized after any queued writes on the single writer dispatcher. */
    suspend fun <T> runSerializedRead(block: () -> T): T = withContext(writerDispatcher) {
        requeueRetriesIntoPending()
        drainPendingNow()
        block()
    }

    /** Executes a DB mutation (batch import, pin batch, delete, clearAll) serialized on the writer dispatcher. */
    fun launchSerializedMutation(markWalDirty: Boolean = true, block: () -> Unit) {
        scope.launch {
            requeueRetriesIntoPending()
            drainPendingNow()
            runCatching {
                block()
                if (markWalDirty) walDirty.set(true)
            }.onFailure { err ->
                onPersistError("__mutation__", err, consecutiveFailures.incrementAndGet().toInt())
            }
        }
    }

    /** Suspends until a DB mutation completes on the writer dispatcher (used by bulk import). */
    suspend fun <T> runSerializedMutation(markWalDirty: Boolean = true, block: () -> T): T = withContext(writerDispatcher) {
        requeueRetriesIntoPending()
        drainPendingNow()
        val result = block()
        if (markWalDirty) walDirty.set(true)
        result
    }

    /**
     * Flushes all pending/failed writes and checkpoints dirty WAL frames into the main database file.
     * - `blocking = false`: used in `Activity.onPause()` to start disk commit immediately with zero UI stall.
     * - `blocking = true`: used in `Activity.onStop()` & `ViewModel.onCleared()` to wait for commit + WAL checkpoint.
     */
    fun flush(blocking: Boolean, truncateWal: Boolean = false, timeoutMs: Long = 4500L) {
        requeueRetriesIntoPending()
        val needsWork = pending.isNotEmpty() ||
            inFlight.isNotEmpty() ||
            drainScheduled.get() ||
            walDirty.get()
        if (!needsWork) return

        if (blocking) {
            runBlocking {
                withTimeoutOrNull(timeoutMs) {
                    withContext(writerDispatcher) {
                        requeueRetriesIntoPending()
                        drainPendingNow()
                        if (walDirty.compareAndSet(true, false)) {
                            runCatching { checkpointWal(truncateWal) }.onFailure {
                                walDirty.set(true)
                            }
                        }
                    }
                }
            }
        } else {
            scope.launch {
                requeueRetriesIntoPending()
                drainPendingNow()
                if (walDirty.compareAndSet(true, false)) {
                    runCatching { checkpointWal(truncateWal) }.onFailure {
                        walDirty.set(true)
                    }
                }
            }
        }
    }

    private fun triggerDrain() {
        if (drainScheduled.compareAndSet(false, true)) {
            scope.launch {
                try {
                    drainPendingNow()
                } finally {
                    drainScheduled.set(false)
                    // Safe re-arm without reading/rewriting any stale snapshot back into `pending`!
                    if (pending.isNotEmpty()) {
                        triggerDrain()
                    }
                }
            }
        }
    }

    private fun requeueRetriesIntoPending() {
        if (retryBuffer.isEmpty()) return
        val keys = retryBuffer.keys.toList()
        for (k in keys) {
            val failed = retryBuffer.remove(k) ?: continue
            val delAt = deletedTombstoneSeq[k]
            if (delAt != null && delAt >= failed.commitSeq) continue
            val liveSeq = latestCommitSeq[k] ?: 0L
            if (failed.isCheckpoint && liveSeq > failed.commitSeq) continue
            pending.compute(k) { _, existing ->
                if (existing == null || failed.isNewerThan(existing)) failed else existing
            }
        }
    }

    private fun drainPendingNow() {
        while (true) {
            val keys = pending.keys.toList()
            if (keys.isEmpty()) break
            for (k in keys) {
                val entry = pending.remove(k) ?: continue
                val delAt = deletedTombstoneSeq[k]
                if (delAt != null && delAt >= entry.commitSeq) continue
                val liveSeq = latestCommitSeq[k] ?: 0L
                if (entry.isCheckpoint && liveSeq > entry.commitSeq) {
                    // A newer finalized commit superseded this mid-stream checkpoint before we wrote it.
                    continue
                }

                inFlight[k] = entry
                try {
                    saveSession(entry.session, !entry.isCheckpoint)
                    walDirty.set(true)
                    retryBuffer.computeIfPresent(k) { _, prev ->
                        if (entry.isAtLeastAsNewAs(prev)) null else prev
                    }
                    val prevFails = consecutiveFailures.getAndSet(0L)
                    if (prevFails > 0L) {
                        onPersistRecovered()
                    }
                } catch (err: Throwable) {
                    val failCount = consecutiveFailures.incrementAndGet().toInt()
                    // Keep the unsaved session alive in `retryBuffer` (unless superseded by a newer snapshot)
                    // so data is NEVER silently discarded on transient lock/IO/OOM failures!
                    val stillRelevant = (deletedTombstoneSeq[k]?.let { it < entry.commitSeq } ?: true) &&
                        (!entry.isCheckpoint || (latestCommitSeq[k] ?: 0L) <= entry.commitSeq)
                    if (stillRelevant) {
                        retryBuffer.compute(k) { _, existing ->
                            if (existing == null || entry.isNewerThan(existing)) entry else existing
                        }
                    }
                    onPersistError(k, err, failCount)
                    scheduleBackoffRetry(failCount)
                } finally {
                    inFlight.remove(k, entry)
                }
            }
        }
    }

    private fun scheduleBackoffRetry(failCount: Int) {
        if (retryBuffer.isEmpty()) return
        if (!retryScheduled.compareAndSet(false, true)) return
        val idx = (failCount - 1).coerceIn(0, retryDelaysMs.lastIndex)
        val waitMs = retryDelaysMs[idx]
        scope.launch {
            try {
                delay(waitMs)
                requeueRetriesIntoPending()
                if (pending.isNotEmpty()) {
                    drainPendingNow()
                }
            } finally {
                retryScheduled.set(false)
                if (retryBuffer.isNotEmpty() && consecutiveFailures.get() < MAX_AUTO_RETRIES) {
                    scheduleBackoffRetry(consecutiveFailures.get().toInt() + 1)
                }
            }
        }
    }

    companion object {
        private val DEFAULT_RETRY_DELAYS_MS = longArrayOf(400L, 1200L, 3000L, 6000L)
        private const val MAX_AUTO_RETRIES = 6L
    }
}
