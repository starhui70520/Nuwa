package com.rankchord.nuwa.nativeapp.data

import android.os.CancellationSignal
import android.os.OperationCanceledException
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import kotlinx.coroutines.CancellationException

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
    fun find(
        query: String,
        signal: CancellationSignal,
        active: ChatSession?,
        resident: Map<String, SessionSummary>,
        onIndexed: ((HistoryMatches) -> Unit)? = null,
    ): HistoryMatches {
        val parsed = SearchTokenizer.parseQuery(query) ?: return HistoryMatches()
        val hits = linkedMapOf<String, SearchHit>()
        val limit = SearchIndexDatabase.DEFAULT_SEARCH_LIMIT
        val live = active?.takeIf { it.hasLoadedMessages }
        if (live != null) findLive(live, parsed, signal)?.let { hits[live.id] = it }
        var covered = false
        try {
            val hasCoverage = parsed.ftsMatchExpr.isNotEmpty() && index.covers(store.searchJournal.identity)
            val indexed = index.search(
                rawQuery = query,
                loadRawSessionJson = { id ->
                    val session = pending(id)?.takeIf { it.hasLoadedMessages }
                    if (session == null) store.readRawSessionJson(id)
                    else ChatDatabase.encodeSession(session.copy(messages = session.visibleMessages()))
                },
                loadSessionTitle = { id -> resident[id]?.title ?: store.catalog.find(listOf(id)).firstOrNull()?.title },
                limit = limit,
                cancellationSignal = signal,
                allowLegacySymbols = !hasCoverage ||
                    (SearchTokenizer.withoutSymbolTerms(parsed) != null && store.searchJournal.hasPending()),
            )
            covered = hasCoverage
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
        // A just-renamed row can precede a committed FTS update. Check the resident page first.
        for (row in resident.values) {
            if (signal.isCanceled) return HistoryMatches()
            title(row)
            if (hits.size >= limit) break
        }
        if (hits.size < limit) {
            val fast = covered && !store.searchJournal.hasBacklog()
            // While a legacy database is being checked, publish already verified hits.
            // Copy both maps before the ongoing fallback can mutate the results.
            if (!fast && hits.isNotEmpty()) {
                onIndexed?.invoke(HistoryMatches(hits.toMap(), hits.keys.mapNotNull { rows[it] }))
            }
            val candidates = store.catalog.matchingTitles(
                parsed.clauses, hits.keys, limit - hits.size, signal, pendingOnly = fast,
            )
            for (row in candidates) title(resident[row.id] ?: row)
        }
        return HistoryMatches(hits, hits.keys.mapNotNull { rows[it] })
    }

    private fun findLive(session: ChatSession, parsed: ParsedSearchQuery, signal: CancellationSignal): SearchHit? {
        signal.throwIfCanceled()
        val visible = session.visibleMessages()
        var round = visible.count { it.role == "user" }
        for (i in visible.indices.reversed()) {
            signal.throwIfCanceled()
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
}
