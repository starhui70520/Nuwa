package com.rankchord.nuwa.nativeapp.data

import android.os.CancellationSignal
import android.os.OperationCanceledException
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.yield

/** A verified hit and its drawer metadata must be published together, even outside the current page. */
internal data class HistoryMatches(
    val hits: Map<String, SearchHit> = emptyMap(),
    val rows: List<SessionSummary> = emptyList(),
)

/** Runs only on a search dispatcher. SQLite remains the source of truth for unloaded sessions. */
internal class HistorySearch(
    private val store: ChatDatabase,
    private val index: SearchIndexDatabase,
    private val pending: (String) -> ChatSession?,
    private val onFailure: (Exception) -> Unit,
) {
    @Volatile
    private var backfillComplete = false

    fun invalidate() {
        backfillComplete = false
    }

    fun find(
        query: String,
        signal: CancellationSignal,
        active: ChatSession?,
        resident: Map<String, SessionSummary>,
    ): HistoryMatches {
        val parsed = SearchTokenizer.parseQuery(query) ?: return HistoryMatches()
        val hits = linkedMapOf<String, SearchHit>()
        val limit = SearchIndexDatabase.DEFAULT_SEARCH_LIMIT
        val live = active?.takeIf { it.hasLoadedMessages }
        if (live != null) findLive(live, parsed)?.let { hits[live.id] = it }
        var failed = false
        try {
            val indexed = index.search(
                rawQuery = query,
                loadRawSessionJson = { id ->
                    pending(id)?.takeIf { it.hasLoadedMessages }?.let { ChatDatabase.encodeSession(it) }
                        ?: store.readRawSessionJson(id)
                },
                loadSessionTitle = { id -> resident[id]?.title ?: store.catalog.find(listOf(id)).firstOrNull()?.title },
                limit = limit,
                cancellationSignal = signal,
            )
            for (hit in indexed) {
                if (signal.isCanceled) return HistoryMatches()
                if (hit.sessionId != live?.id) hits.putIfAbsent(hit.sessionId, hit)
                if (hits.size == limit) break
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (cancel: OperationCanceledException) {
            return HistoryMatches()
        } catch (failure: Exception) {
            failed = true
            onFailure(failure)
        }
        if (signal.isCanceled) return HistoryMatches()

        // Do not leave a result pointing at a stale, already removed row in the secondary DB.
        val rows = store.catalog.find(hits.keys).associateByTo(linkedMapOf()) { it.id }
        for (id in hits.keys) resident[id]?.let { rows[id] = it }
        live?.let { if (it.id in hits) rows[it.id] = it.toSummary() }
        hits.keys.retainAll(rows.keys)
        fun title(row: SessionSummary) {
            if (row.id in hits || hits.size >= limit) return
            val snippet = SearchTokenizer.extractSnippet(row.title, parsed.clauses, radiusBefore = 24, radiusAfter = 40)
                ?: return
            hits[row.id] = SearchHit(
                row.id, null, 0, SearchIndexDatabase.ROLE_TITLE, row.updatedAt,
                snippet.text, snippet.highlightStart, snippet.highlightEnd, true,
            )
            rows[row.id] = row
        }
        // A just-renamed row can precede a committed FTS update. The resident set is a page, not the catalog.
        for (row in resident.values) {
            if (signal.isCanceled) return HistoryMatches()
            title(row)
            if (hits.size >= limit) break
        }
        if (hits.size < limit && (!backfillComplete || failed || parsed.ftsMatchExpr.isEmpty())) {
            val candidates = store.catalog.matchingTitles(parsed.clauses, hits.keys, limit - hits.size, signal)
            for (row in candidates) title(resident[row.id] ?: row)
        }
        return HistoryMatches(hits, hits.keys.mapNotNull { rows[it] })
    }

    private fun findLive(session: ChatSession, parsed: ParsedSearchQuery): SearchHit? {
        val visible = session.visibleMessages()
        var round = visible.count { it.role == "user" }
        for (i in visible.indices.reversed()) {
            val m = visible[i]
            val body = m.fullTextContent
            val thinking = m.fullThinkingContent
            val text = if (thinking.isBlank()) body else "$body\n$thinking"
            val snippet = SearchTokenizer.extractSnippet(text, parsed.clauses)
            if (snippet != null) return SearchHit(
                session.id, m.id, round.coerceAtLeast(1), m.role,
                if (m.createdAt > 0L) m.createdAt else session.updatedAt,
                snippet.text, snippet.highlightStart, snippet.highlightEnd, false,
            )
            if (m.role == "user") round--
        }
        val title = SearchTokenizer.extractSnippet(session.title, parsed.clauses, radiusBefore = 24, radiusAfter = 40)
            ?: return null
        return SearchHit(
            session.id, null, 0, SearchIndexDatabase.ROLE_TITLE, session.updatedAt,
            title.text, title.highlightStart, title.highlightEnd, true,
        )
    }

    /**
     * Never hold every timestamp, payload or hit in memory. Advance by immutable ID even when
     * clocks tie. Failed rows remain eligible for a later pass. Only committed data enters FTS.
     */
    suspend fun backfill(
        generation: Long,
        busy: () -> Boolean,
        onProgress: (Boolean) -> Unit,
    ) {
        var after: String? = null
        var failed = false
        var wrote = false
        var lastRefresh = android.os.SystemClock.elapsedRealtime()
        val batch = ArrayList<ChatSession>(24)
        var characters = 0L
        var messages = 0
        suspend fun flush() {
            currentCoroutineContext().ensureActive()
            if (batch.isEmpty()) return
            if (generation != index.writeGeneration) throw CancellationException("Search index changed")
            try {
                index.indexSessionsIncremental(batch, generation)
                wrote = true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // Isolate a failing record. Never turn an aborted transaction into a completed watermark.
                if (!failed) onFailure(e)
                failed = true
                for (session in batch) {
                    currentCoroutineContext().ensureActive()
                    try {
                        index.indexSessionIncremental(session, generation)
                        wrote = true
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (_: Exception) {
                        // Leave its watermark untouched for the next startup.
                    }
                }
            }
            batch.clear()
            characters = 0
            messages = 0
            val now = android.os.SystemClock.elapsedRealtime()
            if (wrote && now - lastRefresh > 3_000) {
                onProgress(false)
                lastRefresh = now
            }
            yield()
        }
        while (true) {
            currentCoroutineContext().ensureActive()
            if (index.writeGeneration != generation) return
            val page = store.catalog.timestamps(after)
            if (page.isEmpty()) break
            val indexed = index.getIndexedSessionTimestamps(page.map { it.first })
            for ((id, timestamp) in page) {
                if (indexed[id] == timestamp) continue
                currentCoroutineContext().ensureActive()
                while (busy()) delay(500)
                val full = try {
                    store.loadSession(id)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (!failed) onFailure(e)
                    null
                }
                if (full == null) {
                    failed = true
                    continue
                }
                val length = full.messages.sumOf { it.content.length.toLong() + it.reasoning.length } + full.title.length
                if (characters + length > 256 * 1024 || messages + full.messages.size > 512) flush()
                batch.add(full)
                characters += length
                messages += full.messages.size
                if (batch.size == 24 || characters >= 256 * 1024 || messages >= 512) flush()
            }
            flush()
            after = page.last().first
            yield()
        }
        if (generation == index.writeGeneration) {
            backfillComplete = !failed
            if (wrote || failed) onProgress(true)
        }
    }
}
