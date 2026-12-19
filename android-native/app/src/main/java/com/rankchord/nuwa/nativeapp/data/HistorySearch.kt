package com.rankchord.nuwa.nativeapp.data

import android.os.CancellationSignal
import android.os.OperationCanceledException
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import kotlinx.coroutines.CancellationException

/**
 * 模块职责：跨内存活跃会话、未入索引最新提交队列（[SearchJournal]）、独立 FTS4 倒排索引（[SearchIndexDatabase]）与目录标题兜底的统一历史会话搜索引擎。
 * 调用链与依赖：由 `ChatViewModel` 在专用搜索调度器上调用 [find]，支持通过 `CancellationSignal` 在用户继续输入时毫秒级中断进行中的 SQLite 查询与 JSON 校验。
 * 核心约束：
 * 1. FTS4 二级索引仅作为候选召回器，所有命中必须在当前可见分支（或原始会话 JSON / 最新标题）上经 [SearchTokenizer.extractSnippet] 二次精确核验，彻底消除 CJK 二元分词假阳性与已切换隐藏分支误命中。
 * 2. 主库落盘与 FTS 建索引分属独立事务，搜索时必须优先直接核验当前打开会话与 [SearchJournal] 中最近 8 条待索引会话，并剔除已在主库删除的幽灵命中。
 */

/** 搜索结果完整性状态提示（索引后台构建中、索引暂不可用、已达单次结果条数上限）。 */
enum class HistorySearchNotice { INDEX_PENDING, INDEX_UNAVAILABLE, RESULT_LIMIT }

/** 历史搜索原子发布包：同时携带已核验的摘要片段命中、对应侧边栏目录行、完整性提示及工坊角色绑定。 */
internal data class HistoryMatches(
    val hits: Map<String, SearchHit> = emptyMap(),
    val rows: List<SessionSummary> = emptyList(),
    val notice: HistorySearchNotice? = null,
    val bindings: Map<String, SessionCreationBinding> = emptyMap(),
)

/**
 * 保证“写后立即可搜”与零假阳性的多源融合历史搜索引擎。
 */
internal class HistorySearch(
    private val store: ChatDatabase,
    private val index: SearchIndexDatabase,
    private val pending: (String) -> ChatSession?,
    private val onFailure: (Exception) -> Unit,
) {
    /**
     * 执行一次可随时通过 [signal] 中断的全文与标题融合检索；在旧库尚未完成覆盖认证时可先通过 [onIndexed] 提前推送首批已核验命中。
     */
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
                    val resolved = resolveQueuedIndexedHit(
                        hit = hit,
                        parsed = parsed,
                        currentSession = current(hit.sessionId),
                        loadRawJson = store::readRawSessionJson,
                    ) { signal.throwIfCanceled() }
                    if (resolved.verified) verified.add(hit.sessionId)
                    resolved.hit?.let { hits.putIfAbsent(hit.sessionId, it) }
                    resolved.summary?.let { latestRows[hit.sessionId] = it }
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

    internal data class QueuedHitResolution(
        val verified: Boolean,
        val hit: SearchHit?,
        val summary: SessionSummary?,
    )

    internal companion object {
        const val DIRECT_LIMIT = 8
        const val MAX_QUEUED_DECODE_CHARS = 1_048_576

        /**
         * 核验仍处于 `SearchJournal` 待同步队列中的 FTS 命中项：
         * 当会话超过 `pendingSearchSession` 的 64 KiB 快捷上限导致 [currentSession] 为空时，
         * 回退读取原始会话 JSON（1M 字符以内按完整可见分支核验，超大小说长卷按 `extractMessageTextFromSessionJson` 零 DOM 核验），杜绝静默丢弃有效命中。
         */
        internal fun resolveQueuedIndexedHit(
            hit: SearchHit,
            parsed: ParsedSearchQuery,
            currentSession: ChatSession?,
            loadRawJson: (String) -> String?,
            checkActive: () -> Unit = {},
        ): QueuedHitResolution {
            if (currentSession != null) {
                val liveHit = findLiveWithCheck(currentSession, parsed, checkActive)
                return QueuedHitResolution(
                    verified = true,
                    hit = liveHit,
                    summary = if (liveHit != null) currentSession.toSummary() else null,
                )
            }
            checkActive()
            val rawJson = loadRawJson(hit.sessionId) ?: return QueuedHitResolution(false, null, null)
            if (rawJson.length <= MAX_QUEUED_DECODE_CHARS) {
                val decoded = runCatching { ChatDatabase.decodeSession(rawJson, strict = true) }
                    .getOrNull()?.takeIf { it.id == hit.sessionId }
                if (decoded != null) {
                    val liveHit = findLiveWithCheck(decoded, parsed, checkActive)
                    return QueuedHitResolution(
                        verified = true,
                        hit = liveHit,
                        summary = if (liveHit != null) decoded.toSummary() else null,
                    )
                }
            }
            val mid = hit.messageId ?: return QueuedHitResolution(false, null, null)
            checkActive()
            // 超过 1MiB 无法整树解码时仍必须核验命中消息位于当前可见分支：切换分支后旧 FTS 投递的隐藏消息
            // 不可作为结果返回（点击目标不在 visibleMessages 中会静默无反应，FL-09）。
            val visibleIds = SearchTokenizer.visibleMessageIdsFromSessionJson(rawJson)
            if (visibleIds == null || mid !in visibleIds) {
                return QueuedHitResolution(true, null, null)
            }
            val text = SearchTokenizer.extractMessageTextFromSessionJson(rawJson, mid)
                ?: return QueuedHitResolution(false, null, null)
            val snippet = SearchTokenizer.extractSnippet(text, parsed.clauses)
                ?: return QueuedHitResolution(false, null, null)
            return QueuedHitResolution(
                verified = true,
                hit = hit.copy(
                    snippetText = snippet.text,
                    highlightStart = snippet.highlightStart,
                    highlightEnd = snippet.highlightEnd,
                ),
                summary = null,
            )
        }

        internal fun findLiveWithCheck(
            session: ChatSession,
            parsed: ParsedSearchQuery,
            checkActive: () -> Unit,
        ): SearchHit? {
            checkActive()
            val visible = session.visibleMessages()
            var round = visible.count { it.role == "user" }
            for (i in visible.indices.reversed()) {
                checkActive()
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

    /** 在已解码的完整会话 [session] 当前可见消息链上倒序检索最新一条匹配消息或标题片段。 */
    private fun findLive(session: ChatSession, parsed: ParsedSearchQuery, signal: CancellationSignal): SearchHit? =
        findLiveWithCheck(session, parsed) { signal.throwIfCanceled() }
}
