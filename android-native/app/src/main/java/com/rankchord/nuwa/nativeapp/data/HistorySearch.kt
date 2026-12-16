package com.rankchord.nuwa.nativeapp.data

import android.os.CancellationSignal
import android.os.OperationCanceledException
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import kotlinx.coroutines.CancellationException

enum class HistorySearchNotice { INDEX_PENDING, INDEX_UNAVAILABLE, RESULT_LIMIT }

/** A verified hit and its drawer metadata must be published together, even outside the current page. */
internal data class HistoryMatches(
    val hits: Map<String, SearchHit> = emptyMap(),
    val rows: List<SessionSummary> = emptyList(),
    val notice: HistorySearchNotice? = null,
    val bindings: Map<String, SessionCreationBinding> = emptyMap(),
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
        val verified = mutableSetOf<String>()
        val latestRows = mutableMapOf<String, SessionSummary>()
        var covered = false
        var partial = false
        var unavailable = false
        fun verify(session: ChatSession) {
            verified.add(session.id)
            findLive(session, parsed, signal)?.let {
                hits[session.id] = it
                latestRows[session.id] = session.toSummary()
            }
        }
        fun current(id: String): ChatSession? =
            pending(id)?.takeIf { it.hasLoadedMessages } ?: store.pendingSearchSession(id)
        try {
            if (live != null) verify(live)
            // A commit and its postings are separate transactions. Search recent
            // writes directly and suppress their outdated branch/round postings.
            val recent = store.searchJournal.recent(DIRECT_LIMIT + 1)
            partial = recent.size > DIRECT_LIMIT
            for (id in recent.take(DIRECT_LIMIT)) {
                signal.throwIfCanceled()
                if (id in verified) continue
                val session = current(id)
                if (session == null) partial = true else verify(session)
            }
            val hasCoverage = parsed.ftsMatchExpr.isNotEmpty() && index.covers(store.searchJournal.identity)
            val indexed = index.search(
                rawQuery = query,
                loadRawSessionJson = { id ->
                    val session = pending(id)?.takeIf { it.hasLoadedMessages }
                    if (session == null) store.readRawSessionJson(id)
                    else ChatDatabase.encodeSession(session.copy(messages = session.visibleMessages()))
                },
                loadSessionTitle = { id -> resident[id]?.title ?: store.catalog.find(listOf(id)).firstOrNull()?.title },
                limit = limit - hits.size,
                verifiedIds = verified,
                cancellationSignal = signal,
                allowLegacySymbols = !hasCoverage || (partial && SearchTokenizer.withoutSymbolTerms(parsed) != null),
            )
            covered = hasCoverage
            // A saved payload contains hidden versions too. A posting from before
            // a branch switch cannot by itself prove that a message is visible.
            val queued = if (partial) store.searchJournal.tickets(indexed.map { it.sessionId }) else emptyMap()
            for (hit in indexed) {
                if (signal.isCanceled) return HistoryMatches()
                if (!hit.matchedTitle && hit.sessionId in queued) {
                    current(hit.sessionId)?.let(::verify)
                } else {
                    hits.putIfAbsent(hit.sessionId, hit)
                }
                if (hits.size == limit) break
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (cancel: OperationCanceledException) {
            return HistoryMatches()
        } catch (failure: Exception) {
            unavailable = true
            onFailure(failure)
        }
        if (signal.isCanceled) return HistoryMatches()

        // Do not leave a result pointing at a stale, already removed row in the secondary DB.
        val rows = store.catalog.find(hits.keys).associateByTo(linkedMapOf()) { it.id }
        for (id in hits.keys) resident[id]?.let { rows[id] = it }
        for ((id, row) in latestRows) {
            if (id in rows || id == live?.id) rows[id] = row
        }
        hits.keys.retainAll(rows.keys)
        fun title(row: SessionSummary) {
            if (row.id in verified || row.id in hits || hits.size >= limit) return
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
                val notice = if (unavailable) HistorySearchNotice.INDEX_UNAVAILABLE else HistorySearchNotice.INDEX_PENDING
                onIndexed?.invoke(HistoryMatches(hits.toMap(), hits.keys.mapNotNull { rows[it] }, notice))
            }
            val candidates = store.catalog.matchingTitles(
                parsed.clauses, hits.keys, limit - hits.size, signal, pendingOnly = fast,
            )
            for (row in candidates) title(resident[row.id] ?: row)
        }
        val notice = when {
            unavailable -> HistorySearchNotice.INDEX_UNAVAILABLE
            !covered || partial -> HistorySearchNotice.INDEX_PENDING
            hits.size >= limit -> HistorySearchNotice.RESULT_LIMIT
            else -> null
        }
        return HistoryMatches(hits, hits.keys.mapNotNull { rows[it] }, notice)
    }

    private companion object {
        const val DIRECT_LIMIT = 8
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
