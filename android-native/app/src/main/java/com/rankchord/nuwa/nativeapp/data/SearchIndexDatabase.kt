package com.rankchord.nuwa.nativeapp.data

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.database.sqlite.SQLiteException
import android.database.sqlite.SQLiteStatement
import android.os.CancellationSignal
import android.os.OperationCanceledException
import com.rankchord.nuwa.nativeapp.model.ChatSession

/**
 * 模块职责：与主聊天库物理隔离的无内容（`content=""`）FTS4 全文检索数据库（`nuwa_search_index.db`），
 * 维护会话索引进度元数据（`indexed_sessions`）、单消息/标题哈希文档表（`search_docs`）及 FTS4 倒排表（`search_fts`）。
 * 调用链与依赖：由 [HistoryStorage] 持有，由 [HistoryIndexer] 在单线程后台写入增量倒排项，由 [HistorySearch] 在搜索线程执行分页召回与原文二次核验，依赖 [SearchTokenizer] 完成双脚本分词与 JSON 原文片段抽取。
 * 核心约束：
 * 1. 使用独立对象锁 `writeLock` 保护索引写入事务，避免在长文本分词期间占用 `SQLiteOpenHelper` 内置监视器阻塞并发 WAL 搜索读连接。
 * 2. 通过 `@Volatile var writeGeneration` 代际栅栏隔离删除/清空/覆盖导入：一旦 `writeGeneration` 自增，任何持旧代际的在途建索引批次或进行中搜索立即中止作废，杜绝已删数据复活。
 * 3. `search()` 按递减 `docid` 动态倍增分页（128 -> 1024）并排除已命中 `session_id`，配合单槽 `LastSessionJson` 缓存，既防止单个超长对话淹没其他会话结果，又杜绝多会话大 JSON 驻留撑爆堆内存。
 */
class SearchIndexDatabase(
    context: Context,
    dbName: String = DB_NAME,
) : SQLiteOpenHelper(context.applicationContext, dbName, null, DB_VERSION), java.io.Closeable {
    // SQLiteOpenHelper itself only implements AutoCloseable from API 29.
    // Declare our own closeable contract for use{} on API 26–28.

    // SQLiteOpenHelper guards connection access with its own monitor. Holding that
    // monitor while tokenizing a large batch would block independent WAL readers.
    private val writeLock = Any()

    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        runCatching { db.enableWriteAheadLogging() }
        runCatching {
            db.rawQuery("PRAGMA busy_timeout = 5000", null).close()
            db.rawQuery("PRAGMA synchronous = NORMAL", null).close()
            db.rawQuery("PRAGMA temp_store = MEMORY", null).close()
            db.rawQuery("PRAGMA cache_size = -8000", null).close()
        }
    }

    override fun onOpen(db: SQLiteDatabase) {
        super.onOpen(db)
        if (!db.isReadOnly) db.execSQL(
            "CREATE TABLE IF NOT EXISTS history_coverage(" +
                "singleton INTEGER PRIMARY KEY CHECK(singleton=1), uid TEXT NOT NULL)",
        )
    }

    /** A rebuilt FTS file must never inherit a completion flag from the primary file. */
    internal fun covers(uid: String): Boolean = readableDatabase.rawQuery(
        "SELECT 1 FROM history_coverage WHERE singleton=1 AND uid=?", arrayOf(uid),
    ).use { it.moveToFirst() }

    internal fun markCovered(uid: String, expectedGeneration: Long): Unit = synchronized(writeLock) {
        if (expectedGeneration == writeGeneration) {
            writableDatabase.execSQL("INSERT OR REPLACE INTO history_coverage VALUES(1, ?)", arrayOf(uid))
        }
    }

    override fun onCreate(db: SQLiteDatabase) {
        createSchema(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) {
            // v1 used updated_at for both title-only and full writes. Retain all
            // searchable postings while the background reader verifies each body.
            db.execSQL("ALTER TABLE indexed_sessions ADD COLUMN body_updated_at INTEGER")
        } else if (oldVersion < 4) {
            // Only pre-release v2/v3 already certified bodies. Keep existing
            // postings usable while their cross-script terms are rebuilt.
            db.execSQL("UPDATE indexed_sessions SET body_updated_at = NULL WHERE body_updated_at IS NOT NULL")
            db.execSQL("DROP TABLE IF EXISTS history_coverage")
        }
    }

    private fun createSchema(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS indexed_sessions (
                session_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                updated_at INTEGER NOT NULL,
                title_hash INTEGER NOT NULL DEFAULT 0,
                active_doc_count INTEGER NOT NULL DEFAULT 0,
                body_updated_at INTEGER
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_indexed_sessions_updated ON indexed_sessions(updated_at DESC)")

        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS search_docs (
                doc_id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                message_id TEXT NOT NULL,
                round_num INTEGER NOT NULL,
                role TEXT NOT NULL,
                updated_at INTEGER NOT NULL,
                content_hash INTEGER NOT NULL,
                active INTEGER NOT NULL DEFAULT 1
            )
            """.trimIndent()
        )
        db.execSQL(
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_search_docs_active_key ON search_docs(session_id, message_id) WHERE active = 1"
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_search_docs_session_active ON search_docs(session_id) WHERE active = 1"
        )

        db.execSQL(
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts4(
                tokens,
                content="",
                tokenize=simple,
                order=desc
            )
            """.trimIndent()
        )
    }

    /** A snapshot queued before a deletion must never repopulate a committed cleanup. */
    @Volatile
    var writeGeneration = 0L
        private set

    private data class ActiveDoc(
        val id: Long,
        val hash: Long,
        val round: Int,
        val role: String,
    )

    fun indexSessionIncremental(session: ChatSession, expectedGeneration: Long = writeGeneration): Int =
        indexSessionsIncremental(listOf(session), expectedGeneration)

    fun indexSessionTitleOnly(sessionId: String, title: String, updatedAt: Long): Int =
        indexSessionIncremental(ChatSession(id = sessionId, title = title, updatedAt = updatedAt, hasLoadedMessages = false))

    /**
     * 在 `writeLock` 与单事务保护下增量更新一批会话的标题与非流式消息倒排索引；
     * 通过比对 `content_hash` 跳过未变更消息（分支切换仅原地更新轮次号），已修改或移除的消息将旧 `doc_id` 置为 `active = 0`。
     */
    fun indexSessionsIncremental(
        sessions: Collection<ChatSession>,
        expectedGeneration: Long = writeGeneration,
    ): Int = synchronized(writeLock) {
        if (sessions.isEmpty() || expectedGeneration != writeGeneration) return 0
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            var inserted = 0
            db.compileStatement(INSERT_DOC).use { doc ->
                db.compileStatement(INSERT_FTS).use { fts ->
                    db.compileStatement("UPDATE search_docs SET active = 0 WHERE doc_id = ?").use { retire ->
                        db.compileStatement(REPLACE_METADATA).use { meta ->
                            val writer = PostingWriter(db, doc, fts, retire, meta)
                            for (session in sessions) inserted += writer.write(session)
                        }
                    }
                }
            }
            db.setTransactionSuccessful()
            return inserted
        } finally {
            db.endTransaction()
        }
    }

    private inner class PostingWriter(
        private val db: SQLiteDatabase,
        private val doc: SQLiteStatement,
        private val fts: SQLiteStatement,
        private val retire: SQLiteStatement,
        private val meta: SQLiteStatement,
    ) {
        private fun retire(old: ActiveDoc) {
            retire.bindLong(1, old.id)
            retire.executeUpdateDelete()
        }

        fun write(session: ChatSession): Int {
            val previous = HashMap<String, ActiveDoc>()
            val full = session.hasLoadedMessages
            val predicate = if (full) "" else " AND message_id = ?"
            val args = if (full) arrayOf(session.id) else arrayOf(session.id, TITLE_MESSAGE_ID)
            db.rawQuery(
                "SELECT message_id, doc_id, content_hash, round_num, role FROM search_docs " +
                    "WHERE session_id = ? AND active = 1$predicate",
                args,
            ).use { c ->
                while (c.moveToNext()) previous[c.getString(0)] = ActiveDoc(
                    c.getLong(1), c.getLong(2), c.getInt(3), c.getString(4)
                )
            }

            var activeCount = 0
            var insertedCount = 0
            var bodyUpdatedAt: Long? = null
            if (!full) {
                // A rename cannot certify that any body was indexed, especially
                // while a v1 catalog is being backfilled for the first time.
                db.rawQuery(
                    "SELECT active_doc_count, body_updated_at FROM indexed_sessions WHERE session_id = ?",
                    arrayOf(session.id),
                ).use { c ->
                    if (c.moveToFirst()) {
                        activeCount = (c.getInt(0) - previous.size).coerceAtLeast(0)
                        if (!c.isNull(1)) bodyUpdatedAt = c.getLong(1)
                    }
                }
            }

            fun upsert(mid: String, round: Int, role: String, timestamp: Long, text: String, hash: Long) {
                if (text.isEmpty()) return
                val old = previous.remove(mid)
                if (old != null && old.hash == hash) {
                    // A branch switch changes positions without changing text.
                    if (old.round != round || old.role != role) {
                        db.execSQL(
                            "UPDATE search_docs SET round_num = ?, role = ?, updated_at = ? WHERE doc_id = ?",
                            arrayOf<Any>(round, role, timestamp, old.id),
                        )
                    }
                    activeCount++
                    return
                }
                if (old != null) retire(old)
                val tokens = SearchTokenizer.tokenizeForHistory(text)
                if (tokens.isEmpty()) return
                doc.bindString(1, session.id)
                doc.bindString(2, mid)
                doc.bindLong(3, round.toLong())
                doc.bindString(4, role)
                doc.bindLong(5, timestamp)
                doc.bindLong(6, hash)
                val id = doc.executeInsert()
                check(id > 0)
                fts.bindLong(1, id)
                fts.bindString(2, tokens)
                fts.execute()
                activeCount++
                insertedCount++
            }

            val title = session.title.trim()
            val titleHash = SearchTokenizer.historyHash(title)
            upsert(TITLE_MESSAGE_ID, 0, ROLE_TITLE, session.updatedAt, title, titleHash)
            if (full) {
                val visible = session.visibleMessages()
                val rounds = HashMap<String, Int>(visible.size * 2)
                var round = 0
                for (msg in visible) {
                    if (msg.role == "user") round++
                    rounds[msg.id] = round.coerceAtLeast(1)
                }
                var complete = true
                for (msg in session.messages) {
                    if (msg.isStreaming) {
                        complete = false
                        continue
                    }
                    val body = buildMessageIndexableText(msg.fullTextContent, msg.fullThinkingContent)
                    val time = if (msg.createdAt > 0L) msg.createdAt else session.updatedAt
                    upsert(msg.id, rounds[msg.id] ?: 0, msg.role, time, body, SearchTokenizer.historyHash(body))
                }
                if (complete) bodyUpdatedAt = session.updatedAt
            }
            for (obsolete in previous.values) retire(obsolete)

            meta.bindString(1, session.id)
            meta.bindString(2, session.title)
            meta.bindLong(3, session.updatedAt)
            meta.bindLong(4, titleHash)
            meta.bindLong(5, activeCount.toLong())
            bodyUpdatedAt?.let { meta.bindLong(6, it) } ?: meta.bindNull(6)
            meta.execute()
            return insertedCount
        }
    }

    /** 递增 `writeGeneration` 栅栏并在单一事务内移除已删会话元数据、停用其全部关联 `search_docs` 行。 */
    fun markSessionsDeleted(sessionIds: Collection<String>): Unit = synchronized(writeLock) {
        if (sessionIds.isEmpty()) return
        writeGeneration++
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            val delMeta = db.compileStatement("DELETE FROM indexed_sessions WHERE session_id = ?")
            val deactDocs = db.compileStatement("UPDATE search_docs SET active = 0 WHERE session_id = ? AND active = 1")
            try {
                for (id in sessionIds) {
                    delMeta.bindString(1, id)
                    delMeta.executeUpdateDelete()
                    deactDocs.bindString(1, id)
                    deactDocs.executeUpdateDelete()
                }
            } finally {
                delMeta.close()
                deactDocs.close()
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    /** 递增 `writeGeneration` 栅栏并清空重建全部 FTS4 索引表与覆盖标记。 */
    fun clearAll(): Unit = synchronized(writeLock) {
        writeGeneration++
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            db.execSQL("DELETE FROM history_coverage")
            db.execSQL("DELETE FROM indexed_sessions")
            db.execSQL("DELETE FROM search_docs")
            db.execSQL("DROP TABLE IF EXISTS search_fts")
            db.execSQL(
                """
                CREATE VIRTUAL TABLE search_fts USING fts4(
                    tokens,
                    content="",
                    tokenize=simple,
                    order=desc
                )
                """.trimIndent()
            )
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    /**
     * An import can change a body without increasing its timestamp. Reject
     * in-flight snapshots and force just those sessions through backfill.
     */
    fun invalidateSessionBodies(ids: Collection<String>): Unit = synchronized(writeLock) {
        if (ids.isEmpty()) return
        writeGeneration++
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            for (batch in ids.asSequence().chunked(TIMESTAMP_BATCH)) {
                val bindings = batch.joinToString(",") { "?" }
                db.execSQL(
                    "UPDATE indexed_sessions SET body_updated_at = NULL WHERE session_id IN ($bindings)",
                    batch.toTypedArray(),
                )
            }
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    /** Every imported body already has a durable, sequence-specific ticket in the primary DB. */
    internal fun fenceImportWriters() = synchronized(writeLock) {
        writeGeneration++
    }

    /** For diagnostics only. Cold-start backfill uses the page-scoped overload. */
    fun getIndexedSessionTimestamps(): Map<String, Long> =
        HashMap<String, Long>().also { readTimestamps(it, null) }

    fun getIndexedSessionTimestamps(ids: Collection<String>): Map<String, Long> {
        if (ids.isEmpty()) return emptyMap()
        val out = HashMap<String, Long>()
        for (batch in ids.asSequence().chunked(TIMESTAMP_BATCH)) readTimestamps(out, batch)
        return out
    }

    private fun readTimestamps(out: MutableMap<String, Long>, ids: List<String>?) {
        val bindings = ids?.joinToString(",") { "?" }
        val predicate = if (ids == null) "" else " AND session_id IN ($bindings)"
        readableDatabase.rawQuery(
            "SELECT session_id, body_updated_at FROM indexed_sessions WHERE body_updated_at IS NOT NULL$predicate",
            ids?.toTypedArray(),
        ).use { cursor ->
            while (cursor.moveToNext()) out[cursor.getString(0)] = cursor.getLong(1)
        }
    }

    fun getActiveDocCount(): Long {
        readableDatabase.rawQuery("SELECT COUNT(*) FROM search_docs WHERE active = 1", null).use { c ->
            return if (c.moveToFirst()) c.getLong(0) else 0L
        }
    }

    /** 统计 `search_docs` 中已停用墓碑行数（`active = 0`）与当前有效行数（`active = 1`）。 */
    fun tombstoneCounts(): Pair<Long, Long> {
        readableDatabase.rawQuery(
            "SELECT COALESCE(SUM(CASE WHEN active = 0 THEN 1 ELSE 0 END), 0), " +
                "COALESCE(SUM(CASE WHEN active = 1 THEN 1 ELSE 0 END), 0) FROM search_docs",
            null,
        ).use { c ->
            return if (c.moveToFirst()) c.getLong(0) to c.getLong(1) else 0L to 0L
        }
    }

    /** 判断墓碑行数是否已超出活跃行数且高于触发阈值 [minDeadDocs]（默认 2,000 行）。 */
    fun shouldRebuildTombstones(minDeadDocs: Long = DEFAULT_TOMBSTONE_THRESHOLD): Boolean {
        val (dead, live) = tombstoneCounts()
        return dead > minDeadDocs && dead > live
    }

    /**
     * 空闲期有界 FTS 墓碑重置：当 `active = 0` 墓碑数超过 `active = 1` 活跃数且大于 [minDeadDocs] 时，
     * 在保持当前 [expectedGeneration] 不中断后台协程的前提下清空倒排表与覆盖标记，交由 [HistoryIndexer] 分批平滑重建。
     */
    internal fun resetForTombstoneRebuildIfNeeded(
        expectedGeneration: Long,
        minDeadDocs: Long = DEFAULT_TOMBSTONE_THRESHOLD,
    ): Boolean = synchronized(writeLock) {
        if (expectedGeneration != writeGeneration || !shouldRebuildTombstones(minDeadDocs)) return false
        val db = writableDatabase
        db.beginTransactionNonExclusive()
        try {
            db.execSQL("DELETE FROM history_coverage")
            db.execSQL("DELETE FROM indexed_sessions")
            db.execSQL("DELETE FROM search_docs")
            db.execSQL("DROP TABLE IF EXISTS search_fts")
            db.execSQL(
                """
                CREATE VIRTUAL TABLE search_fts USING fts4(
                    tokens,
                    content="",
                    tokenize=simple,
                    order=desc
                )
                """.trimIndent()
            )
            db.setTransactionSuccessful()
            return true
        } finally {
            db.endTransaction()
        }
    }

    /**
     * 执行多级 FTS4 表达式（精确跨脚本 -> ASCII 中缀对 -> 兼容旧版无符号 -> 超长文档溢出词）递减 `docid` 分页召回，
     * 并对每条候选按最新标题或原始会话 JSON 执行子句精确核验与高亮摘要截取。
     */
    fun search(
        rawQuery: String,
        loadRawSessionJson: (String) -> String?,
        loadSessionTitle: (String) -> String?,
        limit: Int = DEFAULT_SEARCH_LIMIT,
        cancellationSignal: CancellationSignal? = null,
        allowLegacySymbols: Boolean = false,
        verifiedIds: Set<String> = emptySet(),
        maxAttempts: Int = 3,
    ): List<SearchHit> {
        val attempts = maxAttempts.coerceAtLeast(1)
        for (attempt in 0 until attempts) {
            if (cancellationSignal?.isCanceled == true) return emptyList()
            try {
                return searchOnce(
                    rawQuery, loadRawSessionJson, loadSessionTitle, limit, cancellationSignal,
                    allowLegacySymbols, verifiedIds,
                )
            } catch (_: SearchIndexGenerationChanged) {
                // 并发导入/删除/重建使本次快照失效：绝不把作废快照当成“无结果”，在取消信号仍有效时重试。
                if (attempt == attempts - 1) throw IllegalStateException("搜索索引正在更新，请稍后重试")
            }
        }
        return emptyList()
    }

    /** 单次代际快照查询；若查询期间索引发生并发写代际变化，抛 [SearchIndexGenerationChanged] 由外层重试。 */
    private fun searchOnce(
        rawQuery: String,
        loadRawSessionJson: (String) -> String?,
        loadSessionTitle: (String) -> String?,
        limit: Int = DEFAULT_SEARCH_LIMIT,
        cancellationSignal: CancellationSignal? = null,
        allowLegacySymbols: Boolean = false,
        verifiedIds: Set<String> = emptySet(),
    ): List<SearchHit> {
        if (cancellationSignal?.isCanceled == true) return emptyList()
        val parsed = SearchTokenizer.parseQuery(rawQuery) ?: return emptyList()
        if (parsed.ftsMatchExpr.isEmpty()) return emptyList()
        val db = readableDatabase
        val generation = writeGeneration
        val safeLimit = limit.coerceIn(1, 200)
        val hits = ArrayList<SearchHit>(safeLimit)
        if (generation != writeGeneration) throw SearchIndexGenerationChanged()
        val seen = LinkedHashSet<String>(safeLimit)
        seen.addAll(verifiedIds)
        val source = LastSessionJson(loadRawSessionJson)

        val legacy = if (allowLegacySymbols) SearchTokenizer.withoutSymbolTerms(parsed) else null
        val expressions = listOfNotNull(
            SearchTokenizer.narrowHistoryExpression(parsed.ftsMatchExpr),
            SearchTokenizer.infixExpression(parsed)?.let(SearchTokenizer::narrowHistoryExpression),
            legacy?.ftsMatchExpr,
            legacy?.let(SearchTokenizer::infixExpression),
            SearchTokenizer.OVERFLOW_TERM,
        )
        try {
            for (expr in expressions) {
                var before = Long.MAX_VALUE
                var pageSize = FIRST_CANDIDATE_PAGE
                while (hits.size < safeLimit) {
                    if (cancellationSignal?.isCanceled == true) return emptyList()
                    if (generation != writeGeneration) throw SearchIndexGenerationChanged()
                    val bindings = seen.joinToString(",") { "?" }
                    val skip = if (seen.isEmpty()) "" else " AND d.session_id NOT IN ($bindings)"
                    val args = ArrayList<String>(seen.size + 3).apply {
                        add(expr)
                        add(before.toString())
                        addAll(seen)
                        add(pageSize.toString())
                    }
                    var scanned = 0
                    db.rawQuery(
                        """
                        SELECT f.docid, d.session_id, d.message_id, d.round_num, d.role, d.updated_at
                        FROM search_fts f
                        INNER JOIN search_docs d ON d.doc_id = f.docid
                        WHERE search_fts MATCH ? AND f.docid < ? AND d.active = 1
                            AND (d.round_num > 0 OR d.role = '$ROLE_TITLE') $skip
                        ORDER BY f.docid DESC LIMIT ?
                        """.trimIndent(),
                        args.toTypedArray(),
                        cancellationSignal,
                    ).use { cursor ->
                        while (cursor.moveToNext()) {
                            if (cancellationSignal?.isCanceled == true) return emptyList()
                            if (generation != writeGeneration) throw SearchIndexGenerationChanged()
                            scanned++
                            before = cursor.getLong(0)
                            val sid = cursor.getString(1)
                            if (sid in seen) continue
                            val mid = cursor.getString(2)
                            val role = cursor.getString(4)
                            val titleHit = role == ROLE_TITLE
                            val snippet = if (titleHit) {
                                val title = loadSessionTitle(sid) ?: readIndexedTitle(db, sid) ?: continue
                                SearchTokenizer.extractSnippet(title, parsed.clauses, radiusBefore = 24, radiusAfter = 40)
                            } else {
                                val json = source.get(sid) ?: continue
                                cancellationSignal?.throwIfCanceled()
                                val text = SearchTokenizer.extractMessageTextFromSessionJson(json, mid) ?: continue
                                SearchTokenizer.extractSnippet(text, parsed.clauses)
                            } ?: continue
                            seen.add(sid)
                            hits.add(
                                SearchHit(
                                    sessionId = sid,
                                    messageId = if (titleHit) null else mid,
                                    roundNumber = cursor.getInt(3),
                                    role = role,
                                    updatedAt = cursor.getLong(5),
                                    snippetText = snippet.text,
                                    highlightStart = snippet.highlightStart,
                                    highlightEnd = snippet.highlightEnd,
                                    matchedTitle = titleHit,
                                )
                            )
                            if (hits.size == safeLimit) break
                        }
                    }
                    if (scanned < pageSize) break
                    pageSize = (pageSize * 2).coerceAtMost(MAX_CANDIDATE_PAGE)
                }
                if (hits.size == safeLimit) break
            }
        } catch (_: OperationCanceledException) {
            return emptyList()
        } catch (failure: SQLiteException) {
            // A concurrent clear may drop and recreate the FTS virtual table.
            if (cancellationSignal?.isCanceled == true) return emptyList()
            if (generation != writeGeneration) throw SearchIndexGenerationChanged()
            throw failure
        }
        if (cancellationSignal?.isCanceled == true) return emptyList()
        if (generation != writeGeneration) throw SearchIndexGenerationChanged()
        return hits
    }

    /** 搜索期间索引被并发写入/清空/重建时使用的内部控制信号，禁止伪装成合法空结果向上返回。 */
    private class SearchIndexGenerationChanged : RuntimeException()

    /** Never retain dozens of multi-megabyte conversations during a broad search. */
    private class LastSessionJson(private val load: (String) -> String?) {
        private var cachedId: String? = null
        private var cachedJson: String? = null

        fun get(id: String): String? {
            if (id != cachedId) {
                cachedJson = null
                cachedJson = load(id)
                cachedId = id
            }
            return cachedJson
        }
    }

    /**
     * Direct pure-FTS4 inverted lookup returning candidate `(session_id, message_id, round_num)` pairs
     * (useful for benchmarks and unit/emulator EXPLAIN QUERY PLAN verification).
     */
    internal fun queryRawCandidates(
        rawQuery: String,
        limit: Int = 60,
        cancellationSignal: CancellationSignal? = null,
    ): List<Triple<String, String, Int>> {
        val parsed = SearchTokenizer.parseQuery(rawQuery) ?: return emptyList()
        if (parsed.ftsMatchExpr.isEmpty()) return emptyList()
        val out = ArrayList<Triple<String, String, Int>>(limit)
        readableDatabase.rawQuery(
            """
            SELECT d.session_id, d.message_id, d.round_num
            FROM search_fts f
            INNER JOIN search_docs d ON d.doc_id = f.docid
            WHERE search_fts MATCH ? AND d.active = 1
            LIMIT ?
            """.trimIndent(),
            arrayOf(SearchTokenizer.narrowHistoryExpression(parsed.ftsMatchExpr), limit.toString()),
            cancellationSignal,
        ).use { c ->
            while (c.moveToNext()) {
                out.add(Triple(c.getString(0), c.getString(1), c.getInt(2)))
            }
        }
        return out
    }

    /**
     * Batch-inserts pre-built documents inside a single transaction (used by initial backfill & scale tests).
     */
    internal fun bulkInsertDocuments(
        docs: Sequence<BulkIndexDoc>,
        batchSize: Int = 1_000,
    ): Int = synchronized(writeLock) {
        val db = writableDatabase
        var total = 0
        var inBatch = 0
        db.beginTransactionNonExclusive()
        var insertDocStmt = db.compileStatement(
            INSERT_DOC
        )
        var insertFtsStmt = db.compileStatement(
            INSERT_FTS
        )
        try {
            for (doc in docs) {
                val tokens = SearchTokenizer.tokenizeForHistory(doc.text)
                if (tokens.isEmpty()) continue
                insertDocStmt.bindString(1, doc.sessionId)
                insertDocStmt.bindString(2, doc.messageId)
                insertDocStmt.bindLong(3, doc.roundNum.toLong())
                insertDocStmt.bindString(4, doc.role)
                insertDocStmt.bindLong(5, doc.updatedAt)
                insertDocStmt.bindLong(6, doc.contentHash)
                val docId = insertDocStmt.executeInsert()
                if (docId > 0L) {
                    insertFtsStmt.bindLong(1, docId)
                    insertFtsStmt.bindString(2, tokens)
                    insertFtsStmt.executeInsert()
                    total += 1
                    inBatch += 1
                    if (inBatch >= batchSize) {
                        db.setTransactionSuccessful()
                        db.endTransaction()
                        db.beginTransactionNonExclusive()
                        inBatch = 0
                    }
                }
            }
            db.setTransactionSuccessful()
        } finally {
            insertDocStmt.close()
            insertFtsStmt.close()
            if (db.inTransaction()) db.endTransaction()
        }
        return total
    }

    private fun readIndexedTitle(db: SQLiteDatabase, sessionId: String): String? {
        db.rawQuery(
            "SELECT title FROM indexed_sessions WHERE session_id = ?",
            arrayOf(sessionId),
        ).use { c ->
            return if (c.moveToFirst()) c.getString(0) else null
        }
    }

    private fun buildMessageIndexableText(content: String, reasoning: String): String {
        val c = content.trim()
        val r = reasoning.trim()
        return when {
            c.isEmpty() && r.isEmpty() -> ""
            r.isEmpty() -> c
            c.isEmpty() -> r
            else -> "$c\n$r"
        }
    }

    internal data class BulkIndexDoc(
        val sessionId: String,
        val messageId: String,
        val roundNum: Int,
        val role: String,
        val updatedAt: Long,
        val contentHash: Long,
        val text: String,
    )

    /** 主动执行 `nuwa_search_index.db` 的 WAL 检查点冲刷。 */
    fun checkpointWal(truncate: Boolean = false) {
        runCatching {
            val mode = if (truncate) "TRUNCATE" else "PASSIVE"
            writableDatabase.rawQuery("PRAGMA wal_checkpoint($mode)", null).use { it.moveToFirst() }
        }
    }

    companion object {
        const val DB_NAME = "nuwa_search_index.db"
        private const val DB_VERSION = 4
        private const val INSERT_DOC =
            "INSERT INTO search_docs(session_id, message_id, round_num, role, updated_at, content_hash, active) " +
                "VALUES (?, ?, ?, ?, ?, ?, 1)"
        private const val INSERT_FTS = "INSERT INTO search_fts(rowid, tokens) VALUES (?, ?)"
        private const val REPLACE_METADATA =
            "INSERT OR REPLACE INTO indexed_sessions " +
                "(session_id, title, updated_at, title_hash, active_doc_count, body_updated_at) VALUES (?, ?, ?, ?, ?, ?)"
        private const val TIMESTAMP_BATCH = 400
        private const val FIRST_CANDIDATE_PAGE = 128
        private const val MAX_CANDIDATE_PAGE = 1_024
        const val TITLE_MESSAGE_ID = "__title__"
        const val ROLE_TITLE = "title"
        const val DEFAULT_SEARCH_LIMIT = 60
        const val DEFAULT_TOMBSTONE_THRESHOLD = 2_000L
    }
}
