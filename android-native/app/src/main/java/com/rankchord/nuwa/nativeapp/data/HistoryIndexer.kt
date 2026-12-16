package com.rankchord.nuwa.nativeapp.data

import android.os.SystemClock
import com.rankchord.nuwa.nativeapp.model.ChatSession
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.yield

/** Called from the serial search writer. The chat writer never waits for this database. */
internal class HistoryIndexer(
    private val store: ChatDatabase,
    private val index: SearchIndexDatabase,
    private val onFailure: (Exception) -> Unit,
) {
    private val journal get() = store.searchJournal

    fun indexCommitted(sessions: List<ChatSession>, tickets: Map<String, Long>, generation: Long): Int {
        if (generation != index.writeGeneration || tickets.isEmpty()) return 0
        val current = journal.tickets(tickets.keys)
        val eligible = sessions.filter { session ->
            val ticket = tickets[session.id]
            ticket != null && current[session.id] == ticket &&
                session.hasLoadedMessages && session.messages.none { it.isStreaming }
        }
        if (eligible.isEmpty()) return 0
        val inserted = index.indexSessionsIncremental(eligible, generation)
        if (generation == index.writeGeneration) {
            // An interrupted acknowledgement only causes an idempotent replay.
            journal.acknowledge(eligible.map { tickets.getValue(it.id) })
        }
        return inserted
    }

    /**
     * Before this schema existed a session could be absent from both the queue and FTS.
     * Once each legacy row is either indexed or durably queued, all future primary writes
     * create a ticket themselves. The completion row belongs to this pair of databases.
     */
    private suspend fun coverLegacyRows(generation: Long, busy: () -> Boolean): Boolean {
        val uid = journal.identity
        if (index.covers(uid)) return false
        var after: String? = null
        while (generation == index.writeGeneration) {
            currentCoroutineContext().ensureActive()
            while (busy()) delay(500)
            val page = store.catalog.timestamps(after)
            if (page.isEmpty()) {
                index.markCovered(uid, generation)
                return true
            }
            val indexed = index.getIndexedSessionTimestamps(page.map { it.first })
            journal.enqueueMissing(page.mapNotNull { (id, time) -> id.takeIf { indexed[it] != time } })
            after = page.last().first
            yield()
        }
        return false
    }

    /** Bounded by text, messages and sessions. One damaged row never blocks a later page. */
    suspend fun backfill(
        generation: Long,
        busy: () -> Boolean,
        onProgress: (Boolean) -> Unit,
    ) {
        val newlyCovered = coverLegacyRows(generation, busy)
        var after = 0L
        var failed = false
        var processed = false
        var lastRefresh = SystemClock.elapsedRealtime()
        val batch = ArrayList<ChatSession>(24)
        var characters = 0L
        var messages = 0
        fun report(error: Exception) {
            if (error is CancellationException) throw error
            if (!failed) onFailure(error)
            failed = true
        }
        suspend fun flush(page: Map<String, Long>) {
            currentCoroutineContext().ensureActive()
            if (batch.isEmpty()) return
            if (generation != index.writeGeneration) throw CancellationException("Search index changed")
            try {
                indexCommitted(batch, batch.associate { it.id to page.getValue(it.id) }, generation)
            } catch (error: Exception) {
                report(error)
                for (session in batch) {
                    currentCoroutineContext().ensureActive()
                    try {
                        indexCommitted(listOf(session), mapOf(session.id to page.getValue(session.id)), generation)
                    } catch (rowError: Exception) {
                        report(rowError)
                    }
                }
            }
            processed = true
            batch.clear()
            characters = 0
            messages = 0
            val now = SystemClock.elapsedRealtime()
            if (now - lastRefresh > 3_000) {
                onProgress(false)
                lastRefresh = now
            }
            yield()
        }
        while (generation == index.writeGeneration) {
            currentCoroutineContext().ensureActive()
            val page = journal.page(after)
            if (page.isEmpty()) break
            for ((id, seq) in page) {
                currentCoroutineContext().ensureActive()
                while (busy()) delay(500)
                if (generation != index.writeGeneration) return
                after = seq
                val full = try {
                    store.loadSession(id)
                } catch (error: Exception) {
                    report(error)
                    null
                } ?: continue
                val length = full.messages.sumOf { it.content.length.toLong() + it.reasoning.length } + full.title.length
                if (characters + length > 256 * 1024 || messages + full.messages.size > 512) flush(page)
                batch.add(full)
                characters += length
                messages += full.messages.size
                if (batch.size == 24 || characters >= 256 * 1024 || messages >= 512) flush(page)
            }
            flush(page)
            yield()
        }
        if (generation == index.writeGeneration && (newlyCovered || processed || failed)) onProgress(true)
    }
}
