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
 *    (unless superseded by a newer commit), retries with exponential backoff, and notifies [onPersistError].
 * 4. **Read-your-writes consistency**: [peekLatestSession] returns any queued, in-flight, or retry-pending
 *    snapshot in O(1), and [runSerializedRead] / [runSerializedMutation] serialize cleanly onto the single writer dispatcher.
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
    private var clearedThrough = -1L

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

    // Queue transfers and metadata merges share the same monitor. Never hold it during SQLite I/O.
    @Synchronized
    fun enqueueCommit(session: ChatSession): Long {
        val resolved = if (session.hasLoadedMessages) session else {
            // A catalog update only owns metadata. Preserve a pending, in-flight or failed body
            // even if its writer subsequently fails and this commit supersedes the retry.
            peekLatestSession(session.id)?.applyMetadataFrom(session) ?: session
        }
        val seq = globalSeq.incrementAndGet()
        deletedTombstoneSeq.remove(session.id)
        latestCommitSeq.compute(session.id) { _, prev ->
            if (prev == null || seq > prev) seq else prev
        }
        val item = QueuedSave(
            session = resolved,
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
    @Synchronized
    fun enqueueCheckpoint(session: ChatSession, expectedCommitSeq: Long): Boolean {
        if (deletedThrough(session.id) >= expectedCommitSeq) return false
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
            if (liveSeq > expectedCommitSeq || deletedThrough(session.id) >= expectedCommitSeq) {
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
    @Synchronized
    fun markDeleted(ids: Collection<String>, discardedFiles: MutableSet<String>? = null) {
        if (ids.isEmpty()) return
        val seq = globalSeq.incrementAndGet()
        for (id in ids) {
            deletedTombstoneSeq[id] = seq
            latestCommitSeq[id] = seq
            val snapshots = listOfNotNull(pending.remove(id), retryBuffer.remove(id), inFlight[id])
            if (discardedFiles != null) {
                for (snapshot in snapshots) for (message in snapshot.session.messages) {
                    message.files.mapNotNullTo(discardedFiles) { it.localFileName }
                }
            }
        }
        clearFailureIfIdle()
    }

    @Synchronized
    fun markAllDeleted() {
        // One sequence fences every older write without copying the entire lifetime ID set.
        clearedThrough = globalSeq.incrementAndGet()
        latestCommitSeq.clear()
        deletedTombstoneSeq.clear()
        pending.clear()
        retryBuffer.clear()
        clearFailureIfIdle()
    }

    /** A deletion may resolve the last failed write without another successful save. */
    @Synchronized
    private fun clearFailureIfIdle() {
        if (!hasPendingOrFailedWrites() && consecutiveFailures.getAndSet(0L) > 0L) {
            onPersistRecovered()
        }
    }

    private fun deletedThrough(id: String) = deletedTombstoneSeq[id] ?: clearedThrough

    /** Snapshot only live owners for an intersection with the character's durable history. */
    @Synchronized
    internal fun pendingSessionIds(): Set<String> = buildSet {
        addAll(pending.keys)
        addAll(inFlight.keys)
        addAll(retryBuffer.keys)
    }

    /**
     * Read-your-writes O(1) lookup of any full session snapshot still queued, writing, or awaiting retry.
     * Prevents `selectSession` / `loadFullSession` from ever loading stale SQLite data!
     */
    @Synchronized
    fun peekLatestSession(sessionId: String): ChatSession? {
        val delAt = deletedThrough(sessionId)
        val candidates = listOfNotNull(pending[sessionId], inFlight[sessionId], retryBuffer[sessionId])
            .filter { it.session.hasLoadedMessages && it.commitSeq > delAt }
        if (candidates.isEmpty()) return null
        var best = candidates[0]
        for (i in 1 until candidates.size) {
            if (candidates[i].isNewerThan(best)) {
                best = candidates[i]
            }
        }
        return best.session
    }

    /** A success notification must be about the target session, not another queued write. */
    suspend fun confirmStored(id: String): Boolean = runSerializedRead {
        synchronized(this@SessionPersistenceCoordinator) {
            !deletedTombstoneSeq.containsKey(id) && latestCommitSeq.containsKey(id) &&
                !pending.containsKey(id) && !inFlight.containsKey(id) && !retryBuffer.containsKey(id)
        }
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

        // Queue the work in the writer's scope. A timeout around withContext(writerDispatcher)
        // still waits for that child to leave a stalled disk call or a long import transaction.
        // Only the caller's wait is bounded here. Its deadline never cancels queued writes.
        val checkpoint = scope.launch {
            requeueRetriesIntoPending()
            drainPendingNow()
            if (walDirty.compareAndSet(true, false)) {
                runCatching { checkpointWal(truncateWal) }.onFailure { walDirty.set(true) }
            }
        }
        if (blocking && timeoutMs > 0) {
            runBlocking { withTimeoutOrNull(timeoutMs) { checkpoint.join() } }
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

    @Synchronized
    private fun requeueRetriesIntoPending() {
        if (retryBuffer.isEmpty()) return
        val keys = retryBuffer.keys.toList()
        for (k in keys) {
            val failed = retryBuffer.remove(k) ?: continue
            if (deletedThrough(k) >= failed.commitSeq) continue
            val liveSeq = latestCommitSeq[k] ?: 0L
            if (failed.isCheckpoint && liveSeq > failed.commitSeq) continue
            pending.compute(k) { _, existing ->
                if (existing == null || failed.isNewerThan(existing)) failed else existing
            }
        }
    }

    @Synchronized
    private fun takeForWrite(id: String): QueuedSave? {
        val entry = pending.remove(id) ?: return null
        if (deletedThrough(id) >= entry.commitSeq) return null
        if ((latestCommitSeq[id] ?: 0L) > entry.commitSeq) return null
        // While this write is in SQLite, a foreground retry or a background flush can
        // requeue a failed checkpoint from the same turn. Transfer retry ownership
        // under the queue lock. On failure retainFailed keeps the replacement itself.
        retryBuffer.computeIfPresent(id) { _, failed ->
            if (entry.isAtLeastAsNewAs(failed)) null else failed
        }
        inFlight[id] = entry
        return entry
    }

    @Synchronized
    private fun retainFailed(id: String, entry: QueuedSave) {
        if (deletedThrough(id) >= entry.commitSeq) return
        if ((latestCommitSeq[id] ?: 0L) > entry.commitSeq) return
        retryBuffer.compute(id) { _, existing ->
            if (existing == null || entry.isNewerThan(existing)) entry else existing
        }
    }

    private fun drainPendingNow() {
        while (true) {
            val keys = pending.keys.toList()
            if (keys.isEmpty()) break
            for (k in keys) {
                val entry = takeForWrite(k) ?: continue
                try {
                    saveSession(entry.session, !entry.isCheckpoint)
                    walDirty.set(true)
                    retryBuffer.computeIfPresent(k) { _, prev ->
                        if (entry.isAtLeastAsNewAs(prev)) null else prev
                    }
                } catch (err: Throwable) {
                    val failCount = consecutiveFailures.incrementAndGet().toInt()
                    // Keep the unsaved session alive in `retryBuffer` (unless superseded by a newer snapshot)
                    // so data is NEVER silently discarded on transient lock/IO/OOM failures!
                    retainFailed(k, entry)
                    onPersistError(k, err, failCount)
                    scheduleBackoffRetry(failCount)
                } finally {
                    inFlight.remove(k, entry)
                    if (consecutiveFailures.get() > 0) clearFailureIfIdle()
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
