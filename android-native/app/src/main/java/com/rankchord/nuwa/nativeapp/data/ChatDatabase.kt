package com.rankchord.nuwa.nativeapp.data

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.FixedMemoryJson
import com.rankchord.nuwa.nativeapp.model.ReplyEdit
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.RecalledMemory
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * 模块职责：聊天会话主 SQLite WAL 数据库（`nuwa_native_preview.db`），承载会话完整 JSON 正文表（`sessions`）、
 * 轻量侧边栏元数据目录表（`session_catalog`）、旧版子串搜索缓存表（`session_search`）以及零 DOM 流式 JSON 序列化器（`FastJsonWriter`）。
 * 调用链与依赖：继承 [DurableDatabase] 以防止坏文件头被 Android 默认机制静默删库；由 [HistoryStorage] 持有单例，
 * 在 [SessionPersistenceCoordinator] 单线程写入器上执行增删改，并内嵌挂载 [HistoryCatalog]、[SearchJournal]、[HistoryMediaIndex]、[CatalogCounts]、[SessionBindingJournal] 与 [HistoryCleanup]。
 * 核心约束：
 * 1. 开启 WAL 模式、`synchronous = NORMAL` 与 `busy_timeout = 8000ms`；侧边栏冷启动仅分页读取 `session_catalog`，会话正文通过 [readSessionPayload] 单快照按需延迟解码。
 * 2. 严禁用 `hasLoadedMessages == false` 的仅元数据壳覆盖 `sessions.payload_json`（即使已有行 JSON 损坏不可读，也只允许 `UPDATE` 元数据列以保护原始正文等待恢复）。
 * 3. 序列化超长会话（千轮小说 + 数百张附图）时使用预分配 `StringBuilder` 的 `FastJsonWriter` 并剥离已被 `blocks` 承载的冗余顶层 `content`/`reasoning`，峰值堆内存降低约 3 倍。
 */
class ChatDatabase(
    context: Context,
    dbName: String = "nuwa_native_preview.db",
) : DurableDatabase(context, dbName, 3), HistoryWriter {
    init {
        setWriteAheadLoggingEnabled(true)
    }

    override fun onConfigure(db: SQLiteDatabase) {
        super.onConfigure(db)
        runCatching { db.enableWriteAheadLogging() }
        // Wait up to 8s on transient lock contention (e.g. concurrent search/checkpoint) instead of throwing SQLiteDatabaseLockedException.
        runCatching { db.rawQuery("PRAGMA busy_timeout = 8000", null).use { it.moveToFirst() } }
        runCatching { db.rawQuery("PRAGMA synchronous = NORMAL", null).use { it.moveToFirst() } }
    }

    internal val catalog = HistoryCatalog(this)
    internal val searchJournal = SearchJournal(this)
    internal val media = HistoryMediaIndex(this)
    internal val imageMemories = ImageMemoryStore(this)

    override fun onOpen(db: SQLiteDatabase) {
        super.onOpen(db)
        if (!db.isReadOnly) {
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_catalog_unpinned_time ON session_catalog(updated_at DESC, id DESC) " +
                    "WHERE is_pinned = 0 AND pinned_at IS NOT NULL",
            )
            CatalogCounts.install(db)
            SearchJournal.install(db)
            HistoryMediaIndex.install(db)
            ImageMemoryStore.install(db)
        }
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sessions (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                pinned_at INTEGER,
                updated_at INTEGER NOT NULL,
                payload_json TEXT NOT NULL
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_sessions_sort ON sessions (pinned_at DESC, updated_at DESC)")
        createCatalogSchema(db)
        createSearchSchema(db)
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) {
            createCatalogSchema(db)
            rebuildCatalog(db)
        }
        if (oldVersion < 3) {
            // Create empty index schema without blocking cold launch; `searchSessionIds` backfills lazily.
            createSearchSchema(db)
        }
    }

    private fun createSearchSchema(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS session_search (
                id TEXT PRIMARY KEY NOT NULL,
                body_lower TEXT NOT NULL
            )
            """.trimIndent()
        )
    }

    private fun createCatalogSchema(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS session_catalog (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                is_pinned INTEGER NOT NULL DEFAULT 0,
                pinned_at INTEGER,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL,
                auto_compact INTEGER
            )
            """.trimIndent()
        )
        db.execSQL("CREATE INDEX IF NOT EXISTS idx_catalog_sort ON session_catalog (is_pinned DESC, pinned_at DESC, updated_at DESC, id DESC)")
    }

    /** Rebuild only missing rows. An unreadable payload remains visible for recovery or deletion. */
    private fun rebuildCatalog(db: SQLiteDatabase) {
        var after: String? = null
        while (true) {
            val last = after
            val page = ArrayList<ChatSession>(128)
            val condition = if (last == null) "" else "AND s.id > ?"
            db.rawQuery(
                "SELECT s.id, s.title, s.pinned_at, s.updated_at FROM sessions s " +
                    "LEFT JOIN session_catalog c ON c.id = s.id WHERE c.id IS NULL $condition " +
                    "ORDER BY s.id LIMIT 128", last?.let { arrayOf(it) },
            ).use { rows ->
                while (rows.moveToNext()) {
                    val pinned = if (rows.isNull(2)) null else rows.getLong(2)
                    page.add(ChatSession(
                        id = rows.getString(0), title = rows.getString(1), isPinned = pinned != null,
                        pinnedAt = pinned, createdAt = rows.getLong(3), updatedAt = rows.getLong(3),
                        hasLoadedMessages = false,
                    ))
                }
            }
            for (metadata in page) {
                val raw = db.readSessionPayload(metadata.id)
                val parsed = raw?.let { runCatching { decodeSession(it, strict = true) }.getOrNull() }
                upsertCatalogRow(db, parsed?.takeIf { it.id == metadata.id } ?: metadata)
            }
            if (page.size < 128) return
            after = page.last().id
        }
    }

    internal fun pendingSearchSession(id: String): ChatSession? =
        readableDatabase.readSessionPayload(id, maxChars = 64 * 1024)?.let { decodeStoredSession(id, it) }

    private fun upsertCatalogRow(db: SQLiteDatabase, session: ChatSession) {
        val cv = ContentValues().apply {
            put("id", session.id)
            put("title", session.title)
            put("is_pinned", if (session.isPinned) 1 else 0)
            if (session.pinnedAt != null) put("pinned_at", session.pinnedAt) else putNull("pinned_at")
            put("created_at", session.createdAt)
            put("updated_at", session.updatedAt)
            if (session.autoCompact != null) put("auto_compact", if (session.autoCompact) 1 else 0) else putNull("auto_compact")
        }
        check(db.insertWithOnConflict("session_catalog", null, cv, SQLiteDatabase.CONFLICT_REPLACE) != -1L) {
            "Failed to write session catalog"
        }
    }

    private fun upsertSearchRow(db: SQLiteDatabase, session: ChatSession) {
        val cv = ContentValues().apply {
            put("id", session.id)
            put("body_lower", buildSearchBodyLower(session))
        }
        db.insertWithOnConflict("session_search", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    /** 校对主表与目录表行数并在发现差异时自动对账修复，返回修复后的权威目录总行数。 */
    internal fun prepareCatalog(): Int {
        val counts = CatalogCounts.read(readableDatabase)
        if (counts.sessions == counts.catalog) return counts.sessions
        reconcileCatalog()
        return catalog.count()
    }

    /** 检测并修复 `sessions` 与 `session_catalog` 之间的缺失行或孤儿派生行（兼容等行数双向失配场景）。 */
    internal fun reconcileCatalog(): Boolean {
        val db = readableDatabase
        val missing = db.rawQuery(
            "SELECT 1 FROM sessions s LEFT JOIN session_catalog c ON c.id = s.id WHERE c.id IS NULL LIMIT 1",
            null,
        ).use { it.moveToFirst() }
        val orphan = db.rawQuery(
            "SELECT 1 FROM session_catalog c LEFT JOIN sessions s ON s.id = c.id WHERE s.id IS NULL LIMIT 1",
            null,
        ).use { it.moveToFirst() }
        if (!missing && !orphan) return false
        val writer = writableDatabase
        writer.transaction(exclusive = false) {
            // Only remove stale derived rows, never session bodies.
            if (orphan) writer.execSQL(
                "DELETE FROM session_catalog WHERE NOT EXISTS (SELECT 1 FROM sessions WHERE id = session_catalog.id)",
            )
            if (missing) rebuildCatalog(writer)
        }
        return true
    }

    /** Compatibility API for callers explicitly requesting every row. Startup uses catalog.page(). */
    fun loadCatalog(): List<ChatSession> {
        reconcileCatalog()
        return buildList {
            var page = catalog.page()
            while (true) {
                for (row in page.rows) add(row.toMetadataSession())
                if (!page.hasOlder) break
                page = catalog.page(page.rows.last(), CatalogDirection.OLDER)
            }
        }
    }

    /** 按会话主键读取并严格校验解码完整 [ChatSession]（ID 不一致或 JSON 损坏时返回 `null`）。 */
    fun loadSession(id: String): ChatSession? {
        val raw = readableDatabase.readSessionPayload(id) ?: return null
        return decodeStoredSession(id, raw)
    }

    private fun decodeStoredSession(id: String, raw: String): ChatSession? =
        runCatching { decodeSession(raw, strict = true) }.getOrNull()?.takeIf { it.id == id }

    /**
     * Keep catalog order (including explicit selections) and decode one body at a time.
     * Close each cursor before yielding so a cancelled export never leaves an open reader.
     * An unreadable body stays metadata-only for the archive writer's skipped-row accounting.
     */
    internal fun exportSessions(
        records: Sequence<ChatSession>,
        pending: (String) -> ChatSession?,
    ): Sequence<ChatSession> = sequence {
        for (page in records.chunked(EXPORT_PAGE_ROWS)) {
            val bodies = smallPayloads(page)
            for (record in page) {
                if (record.hasLoadedMessages) {
                    yield(record)
                    continue
                }
                val id = record.id
                val latest = pending(id)
                val raw = bodies.remove(id)
                val session = when {
                    latest != null -> latest.takeIf { it.hasLoadedMessages && it.id == id }
                    raw != null -> decodeStoredSession(id, raw)
                    else -> loadSession(id)
                }
                yield(session?.applyMetadataFrom(record) ?: record)
            }
        }
    }

    /** Existing records are decoded only if needed. One 128-row import batch can cache at most 1 MiB. */
    internal fun importLoader(page: List<ChatSession>): (ChatSession) -> ChatSession {
        require(page.size <= 128)
        val bodies = smallPayloads(page)
        return { meta ->
            val raw = bodies.remove(meta.id)
            val session = if (raw != null) decodeStoredSession(meta.id, raw) else loadSession(meta.id)
            session?.applyMetadataFrom(meta) ?: error("本地对话正文读取失败，已取消合并，原记录未改动")
        }
    }

    /** At most 512 KiB of UTF-8 JSON per export page. Oversized rows use the original safe reader. */
    private fun smallPayloads(page: List<ChatSession>): MutableMap<String, String> {
        val ids = page.mapNotNull { if (it.hasLoadedMessages) null else it.id }
        val result = HashMap<String, String>(ids.size * 2)
        if (ids.isEmpty()) return result
        val binds = ids.joinToString(",") { "?" }
        readableDatabase.rawQuery(
            "SELECT id, payload_json FROM sessions WHERE id IN ($binds) " +
                "AND length(CAST(payload_json AS BLOB)) BETWEEN 1 AND $EXPORT_PAYLOAD_BYTES",
            ids.toTypedArray(),
        ).use { cursor ->
            while (cursor.moveToNext()) result[cursor.getString(0)] = cursor.getString(1)
        }
        return result
    }

    /** Primary-key lookup for verified search snippets without decoding the session graph. */
    fun readRawSessionJson(id: String): String? =
        readableDatabase.readSessionPayload(id)

    /** Ultra-fast indexed lookup of a session's `updated_at` timestamp without reading `payload_json`. */
    fun getSessionUpdatedAt(id: String): Long? {
        val fromCatalog = readableDatabase.rawQuery(
            "SELECT updated_at FROM session_catalog WHERE id = ? LIMIT 1",
            arrayOf(id)
        ).use { c ->
            if (c.moveToFirst() && !c.isNull(0)) c.getLong(0) else null
        }
        if (fromCatalog != null) return fromCatalog
        return readableDatabase.rawQuery(
            "SELECT updated_at FROM sessions WHERE id = ? LIMIT 1",
            arrayOf(id)
        ).use { c ->
            if (c.moveToFirst() && !c.isNull(0)) c.getLong(0) else null
        }
    }

    private fun hasSessionRow(db: SQLiteDatabase, id: String): Boolean =
        db.rawQuery("SELECT 1 FROM sessions WHERE id = ? LIMIT 1", arrayOf(id)).use { it.moveToFirst() }

    private fun saveSingleSessionInTx(
        db: SQLiteDatabase, session: ChatSession, mustBeNew: Boolean = false,
    ): ChatSession? {
        if (mustBeNew) require(session.hasLoadedMessages) { "导入记录缺少正文" }
        val resolved = if (session.hasLoadedMessages) {
            session
        } else {
            val existing = loadSession(session.id)
            if (existing != null) {
                existing.applyMetadataFrom(session)
            } else if (hasSessionRow(db, session.id)) {
                // CRITICAL SAFETY GUARD: never clobber an existing (potentially corrupted/unreadable) payload_json
                // with an empty messages=[] shell! Update only indexed metadata columns so original payload survives.
                val metaValues = ContentValues().apply {
                    put("title", session.title)
                    if (session.pinnedAt != null) put("pinned_at", session.pinnedAt) else putNull("pinned_at")
                    put("updated_at", session.updatedAt)
                }
                check(db.update("sessions", metaValues, "id = ?", arrayOf(session.id)) == 1)
                upsertCatalogRow(db, session)
                return null
            } else {
                // A delayed metadata update must never recreate a deleted conversation.
                return null
            }
        }
        val values = ContentValues().apply {
            put("id", resolved.id)
            put("title", resolved.title)
            if (resolved.pinnedAt != null) put("pinned_at", resolved.pinnedAt) else putNull("pinned_at")
            put("updated_at", resolved.updatedAt)
            put("payload_json", encodeSession(resolved))
        }
        if (mustBeNew) {
            // Let the primary key enforce insert-only semantics. No per-item SELECT or overwrite
            // of a payload whose catalog row is absent or corrupt.
            try {
                check(db.insertOrThrow("sessions", null, values) != -1L)
            } catch (conflict: android.database.sqlite.SQLiteConstraintException) {
                throw IllegalStateException("本地已有同 ID 对话，已取消导入，请重新加载后再合并", conflict)
            }
        } else {
            check(db.insertWithOnConflict("sessions", null, values, SQLiteDatabase.CONFLICT_REPLACE) != -1L) {
                "Failed to write session body"
            }
        }
        val durable = resolved.durableSnapshot()
        HistoryMediaIndex.recorded(db, durable)
        ImageMemoryStore.reconcile(db, durable)
        upsertCatalogRow(db, resolved)
        return resolved
    }

    fun saveSession(
        session: ChatSession, updateSearchIndex: Boolean = true, binding: SessionCreationBinding? = null,
    ) {
        val committed = commitSession(session, binding, forSearch = false) ?: return
        // The legacy cache is optional. Its failure must not roll back a committed chat.
        if (updateSearchIndex) runCatching { upsertSearchRow(writableDatabase, committed.session) }
    }

    internal data class CommittedSession(val session: ChatSession, val ticket: Long?)

    /**
     * 在单一主库事务内落盘会话正文、更新目录索引与媒体引用、可选入队新建会话的角色绑定，并原子捕获触发器生成的 [SearchJournal] 票据。
     */
    internal fun commitSession(
        session: ChatSession, binding: SessionCreationBinding?, forSearch: Boolean = true,
    ): CommittedSession? {
        val db = writableDatabase
        return db.transaction(exclusive = false) {
            val stored = saveSingleSessionInTx(db, session)
            if (binding != null) {
                check(binding.sessionId == stored?.id)
                SessionBindingJournal.enqueue(db, binding)
            }
            if (stored == null) return@transaction null
            val ticket = if (forSearch && stored.messages.none { it.isStreaming }) {
                searchJournal.tickets(listOf(stored.id))[stored.id]
            } else null
            CommittedSession(stored, ticket)
        }
    }

    /** 在单一事务内批量保存多个会话（支持 `mustBeNew` 主键唯一插入保护，防止导入意外覆盖未在目录出现的旧记录）。 */
    fun saveSessionsBatch(
        sessions: List<ChatSession>,
        updateLegacySearchIndex: Boolean = true,
        mustBeNew: Set<String> = emptySet(),
    ) {
        if (sessions.isEmpty()) return
        val db = writableDatabase
        val committed = if (updateLegacySearchIndex) ArrayList<ChatSession>(sessions.size) else null
        db.transaction(exclusive = false) {
            for (session in sessions) {
                if (!session.hasLoadedMessages) {
                    check(hasSessionRow(db, session.id)) { "对话已不存在，已取消批量操作" }
                }
                saveSingleSessionInTx(db, session, session.id in mustBeNew)?.let { committed?.add(it) }
            }
        }
        if (committed != null && committed.isNotEmpty()) {
            runCatching {
                db.transaction(exclusive = false) {
                    for (session in committed) {
                        upsertSearchRow(db, session)
                    }
                }
            }
        }
    }

    /** 主动将脏 WAL 帧检查点刷回主 `.db` 文件（`truncate = true` 时截断回收 `-wal` 体积）。 */
    fun checkpointWal(truncate: Boolean = false) {
        runCatching {
            val mode = if (truncate) "TRUNCATE" else "PASSIVE"
            writableDatabase.rawQuery("PRAGMA wal_checkpoint($mode)", null).use { it.moveToFirst() }
        }
    }

    fun checkpointWalPassive() = checkpointWal(truncate = false)

    fun deleteSession(id: String) = deleteSessions(setOf(id))

    /** 分页删除指定会话集合 [ids]（可选附带角色级删除意图），在同一事务内写入 [HistoryCleanup] 并精确扣减 [CatalogCounts]。 */
    fun deleteSessions(ids: Set<String>, characterId: String? = null): Int =
        if (ids.isEmpty() && characterId == null) 0 else
            deletePages(ids.asSequence().chunked(CLEANUP_PAGE_SIZE), characterId, emptySet(), emptySet()).deletedCount

    internal data class HistoryDeletion(val deletedCount: Int, val affectedIds: Set<String>)

    /**
     * Call on the session writer after binding recovery. The UI supplies the small set of
     * memory owners and any unsaved first turns for this character, including failed writes.
     */
    internal fun deleteCharacterHistory(
        studio: KnowledgeDatabase, characterId: String, stagedIds: Set<String>, watchedIds: Set<String>,
    ): HistoryDeletion {
        require(characterId.isNotBlank())
        val pages = studio.historyIdPages(characterId) + stagedIds.asSequence().chunked(CLEANUP_PAGE_SIZE)
        return deletePages(pages, characterId, stagedIds, watchedIds)
    }

    private fun deletePages(
        pages: Sequence<List<String>>, characterId: String?, stagedIds: Set<String>, watchedIds: Set<String>,
    ): HistoryDeletion {
        val db = writableDatabase
        return db.transaction(exclusive = false) {
            val before = CatalogCounts.cached(db)
            var deleted = 0
            var summaries = 0
            val affected = stagedIds.toMutableSet()
            val journal = SessionBindingJournal.TABLE
            val hasJournal = db.hasHistoryTable(journal)
            // A character without chats still needs a durable deletion intent.
            HistoryCleanup.enqueue(db, emptyList(), characterId = characterId)
            for (ids in pages) {
                if (watchedIds.isNotEmpty()) affected.addAll(db.existingChatIds(ids.filter { it in watchedIds }))
                val placeholders = ids.joinToString(",") { "?" }
                val where = "id IN ($placeholders)"
                val args = ids.toTypedArray()
                if (hasJournal) db.delete(journal, "session_id IN ($placeholders)", args)
                HistoryCleanup.enqueueSessionPage(db, ids)
                db.delete(ImageMemoryStore.TABLE, "session_id IN ($placeholders)", args)
                deleted += db.delete("sessions", where, args)
                summaries += db.delete("session_catalog", where, args)
                db.delete("session_search", where, args)
            }
            if (deleted > 0 || summaries > 0) before?.recordDelete(db, deleted, summaries)
            HistoryDeletion(deleted, affected)
        }
    }

    /** 在单一事务内清空全部历史对话并写入跨库级联清理与附件回收日志。 */
    fun clearAll(studioSessionIds: Set<String>? = null, storedFileNames: Set<String> = emptySet()) =
        clearHistory(studioSessionIds?.asSequence()?.chunked(CLEANUP_PAGE_SIZE), storedFileNames)

    internal fun clearAll(studio: KnowledgeDatabase, storedFileNames: Set<String> = emptySet()) =
        clearHistory(studio.historyIdPages(), storedFileNames)

    private fun clearHistory(links: Sequence<List<String>>?, storedFileNames: Set<String>) {
        val db = writableDatabase
        db.transaction(exclusive = false) {
            SessionBindingJournal.discard(db, emptyList(), all = true)
            HistoryCleanup.enqueue(
                db, emptyList(), storedFileNames, clear = true, includeAllChatIds = links == null,
            )
            links?.forEach { HistoryCleanup.enqueueSessionPage(db, it) }
            db.delete(ImageMemoryStore.TABLE, null, null)
            db.delete("sessions", null, null)
            db.delete("session_catalog", null, null)
            db.delete("session_search", null, null)
        }
    }

    fun searchSessionIds(query: String): Set<String> {
        val q = query.trim().lowercase()
        if (q.isEmpty()) return emptySet()
        val db = readableDatabase

        // Lazily backfill any sessions not yet indexed in `session_search` (e.g. post v2 -> v3 upgrade)
        val missingRows = mutableListOf<Pair<String, String>>()
        db.rawQuery(
            "SELECT s.id, s.title FROM sessions s LEFT JOIN session_search ss ON s.id = ss.id WHERE ss.id IS NULL LIMIT 500",
            null
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val id = cursor.getString(0) ?: continue
                val title = if (cursor.isNull(1)) "" else cursor.getString(1).orEmpty()
                missingRows.add(id to title)
            }
        }
        if (missingRows.isNotEmpty()) {
            val wdb = writableDatabase
            wdb.transaction(exclusive = false) {
                for ((id, fallbackTitle) in missingRows) {
                    val raw = wdb.readSessionPayload(id)
                    val sess = raw?.let { runCatching { decodeSession(it) }.getOrNull() }
                    if (sess != null) {
                        upsertSearchRow(wdb, sess)
                    } else if (hasSessionRow(wdb, id)) {
                        // Mark unreadable/corrupt rows so they never starve future LIMIT 500 backfill batches.
                        val cv = ContentValues().apply {
                            put("id", id)
                            put("body_lower", fallbackTitle.lowercase())
                        }
                        wdb.insertWithOnConflict("session_search", null, cv, SQLiteDatabase.CONFLICT_REPLACE)
                    }
                }
            }
        }

        val matches = LinkedHashSet<String>()
        // 1. Instant catalog title hits
        db.rawQuery(
            "SELECT id FROM session_catalog WHERE instr(lower(title), ?) > 0 LIMIT 250",
            arrayOf(q)
        ).use { cursor ->
            while (cursor.moveToNext()) {
                cursor.getString(0)?.let { matches.add(it) }
            }
        }
        // 2. Native SQLite C-layer substring search over stripped text — ZERO decodeSession() in JVM RAM!
        if (matches.size < 250) {
            db.rawQuery(
                "SELECT id FROM session_search WHERE instr(body_lower, ?) > 0 LIMIT 250",
                arrayOf(q)
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    cursor.getString(0)?.let { matches.add(it) }
                    if (matches.size >= 250) break
                }
            }
        }
        return matches
    }

    private fun sessionIdsByPage(db: SQLiteDatabase): Sequence<String> = sequence {
        var after: String? = null
        while (true) {
            val from = after
            val where = if (from == null) "" else "WHERE id > ?"
            val ids = db.rawQuery("SELECT id FROM sessions $where ORDER BY id LIMIT 256", from?.let { arrayOf(it) })
                .use { c -> buildList { while (c.moveToNext()) add(c.getString(0)) } }
            yieldAll(ids)
            if (ids.size < 256) break
            after = ids.last()
        }
    }

    /** 批量关闭全库（排除指定会话集合外）的自动压缩开关，并可选将已生效的压缩记忆区间全部标记为停用。 */
    fun disableAllCompactions(
        disableSpans: Boolean, excludeSessionIds: Set<String> = emptySet(), now: Long = System.currentTimeMillis(),
        pageExclusions: ((List<String>) -> Set<String>)? = null,
    ): Int {
        val db = writableDatabase
        var changed = 0
        db.transaction(exclusive = false) {
            // The payload table is authoritative, including rows with a damaged catalog.
            val included = sessionIdsByPage(db).chunked(256).flatMap { ids ->
                val excluded = pageExclusions?.invoke(ids).orEmpty()
                ids.filterNot { it in excludeSessionIds || it in excluded }
            }
            for (id in included) {
                val session = checkNotNull(loadSession(id)) { "有对话无法读取，本次批量操作已取消" }
                val updated = session.withCompactionOff(disableSpans, now)
                if (updated !== session) {
                    val values = ContentValues().apply {
                        put("payload_json", encodeSession(updated))
                    }
                    check(db.update("sessions", values, "id = ?", arrayOf(id)) == 1)
                    upsertCatalogRow(db, updated)
                    changed += 1
                }
            }
        }
        return changed
    }

    companion object {
        // JSON 键名、标点和元数据的近似字符开销，仅作 StringBuilder 初始容量提示。
        private const val SESSION_OVERHEAD_CHARS = 512
        private const val MESSAGE_OVERHEAD_CHARS = 256
        private const val ATTACHMENT_OVERHEAD_CHARS = 180
        private const val AUXILIARY_BLOCK_CHARS = 128
        private const val MAX_INITIAL_JSON_CHARS = 16 * 1024 * 1024

        private const val EXPORT_PAGE_ROWS = 64
        private const val EXPORT_PAYLOAD_BYTES = 8 * 1024
        private const val MAX_SEARCH_BODY_CHARS = 2_000_000

        private fun appendLowerBounded(sb: StringBuilder, text: String, maxChars: Int) {
            val remaining = maxChars - sb.length
            if (remaining <= 1 || text.isEmpty()) return
            val limit = minOf(text.length, remaining - 1)
            for (i in 0 until limit) {
                sb.append(text[i].lowercaseChar())
            }
            sb.append('\n')
        }

        internal fun buildSearchBodyLower(session: ChatSession): String {
            var estCap = session.title.length + 64
            for (m in session.messages) {
                estCap += m.fullTextContent.length + m.searchableThinking.length + 8
                if (estCap >= MAX_SEARCH_BODY_CHARS) break
            }
            val sb = StringBuilder(estCap.coerceAtMost(MAX_SEARCH_BODY_CHARS))
            appendLowerBounded(sb, session.title, MAX_SEARCH_BODY_CHARS)
            for (m in session.messages) {
                if (sb.length >= MAX_SEARCH_BODY_CHARS) break
                appendLowerBounded(sb, m.fullTextContent, MAX_SEARCH_BODY_CHARS)
                if (sb.length >= MAX_SEARCH_BODY_CHARS) break
                appendLowerBounded(sb, m.searchableThinking, MAX_SEARCH_BODY_CHARS)
                for (f in m.files) {
                    if (sb.length >= MAX_SEARCH_BODY_CHARS) break
                    appendLowerBounded(sb, f.name, MAX_SEARCH_BODY_CHARS)
                }
            }
            return sb.toString()
        }

        /**
         * Zero-DOM streaming JSON writer over a pre-sized [StringBuilder].
         * Eliminates ~15,000+ intermediate JSONObject/JSONArray allocations & cuts peak heap ~3x
         * when persisting 1,000-round (2,000-message) + 400-image novel sessions!
         */
        private class FastJsonWriter(initialCapacity: Int) {
            private val sb = StringBuilder(initialCapacity)
            private var needComma = false

            fun beginObject() {
                if (needComma) sb.append(',')
                sb.append('{')
                needComma = false
            }

            fun endObject() {
                sb.append('}')
                needComma = true
            }

            fun beginArray() {
                if (needComma) sb.append(',')
                sb.append('[')
                needComma = false
            }

            fun endArray() {
                sb.append(']')
                needComma = true
            }

            fun name(key: String) {
                if (needComma) sb.append(',')
                writeQuoted(key)
                sb.append(':')
                needComma = false
            }

            fun value(v: String) {
                if (needComma) sb.append(',')
                writeQuoted(v)
                needComma = true
            }

            fun value(v: Long) {
                if (needComma) sb.append(',')
                sb.append(v)
                needComma = true
            }

            fun value(v: Int) {
                if (needComma) sb.append(',')
                sb.append(v)
                needComma = true
            }

            fun value(v: Boolean) {
                if (needComma) sb.append(',')
                sb.append(v)
                needComma = true
            }

            fun value(v: Double) {
                if (needComma) sb.append(',')
                sb.append(v)
                needComma = true
            }

            fun prop(key: String, v: String) { name(key); value(v) }
            fun prop(key: String, v: Long) { name(key); value(v) }
            fun prop(key: String, v: Int) { name(key); value(v) }
            fun prop(key: String, v: Boolean) { name(key); value(v) }
            fun prop(key: String, v: Double) { name(key); value(v) }

            private fun writeQuoted(s: String) {
                sb.append('"')
                val len = s.length
                var spanStart = 0
                for (i in 0 until len) {
                    val ch = s[i]
                    if (ch >= ' ' && ch != '"' && ch != '\\') continue
                    if (i > spanStart) sb.append(s, spanStart, i)
                    when (ch) {
                        '"' -> sb.append("\\\"")
                        '\\' -> sb.append("\\\\")
                        '\b' -> sb.append("\\b")
                        '\u000C' -> sb.append("\\f")
                        '\n' -> sb.append("\\n")
                        '\r' -> sb.append("\\r")
                        '\t' -> sb.append("\\t")
                        else -> {
                            val code = ch.code
                            sb.append("\\u00")
                            sb.append(HEX_CHARS[(code ushr 4) and 0xF])
                            sb.append(HEX_CHARS[code and 0xF])
                        }
                    }
                    spanStart = i + 1
                }
                if (spanStart < len) sb.append(s, spanStart, len)
                sb.append('"')
            }

            override fun toString(): String = sb.toString()

            companion object {
                private const val HEX_CHARS = "0123456789abcdef"
            }
        }

        /** 使用零 DOM 树分配的 [FastJsonWriter] 将 [ChatSession] 序列化为紧凑持久化 JSON（自动对未决重试取 `durableSnapshot()`）。 */
        internal fun encodeSession(session: ChatSession): String {
            if (session.retryOriginal != null) return encodeSession(session.durableSnapshot())
            var estimatedChars = SESSION_OVERHEAD_CHARS + session.messages.size * MESSAGE_OVERHEAD_CHARS
            for (m in session.messages) {
                estimatedChars += m.content.length + m.reasoning.length + m.files.size * ATTACHMENT_OVERHEAD_CHARS
                for (b in m.blocks) {
                    when (b) {
                        is ReplyBlock.Text -> estimatedChars += b.text.length
                        is ReplyBlock.Thinking -> estimatedChars += b.text.length
                        else -> estimatedChars += AUXILIARY_BLOCK_CHARS
                    }
                }
            }
            val w = FastJsonWriter(estimatedChars.coerceIn(SESSION_OVERHEAD_CHARS, MAX_INITIAL_JSON_CHARS))
            w.beginObject()
            w.prop("id", session.id)
            w.prop("title", session.title)
            session.rootMessageId?.let { w.prop("rootMessageId", it) }
            w.prop("createdAt", session.createdAt)
            w.prop("updatedAt", session.updatedAt)
            w.prop("isPinned", session.isPinned)
            session.pinnedAt?.let { w.prop("pinnedAt", it) }
            session.autoCompact?.let { w.prop("autoCompact", it) }
            session.compactionsUpdatedAt?.let { w.prop("compactionsUpdatedAt", it) }
            session.fixedMemoriesUpdatedAt?.let { w.prop("fixedMemoriesUpdatedAt", it) }
            if (session.fixedMemories.isNotEmpty() || session.fixedMemoriesUpdatedAt != null) {
                w.name("fixedMemories")
                w.beginArray()
                for (item in session.fixedMemories) {
                    w.beginObject()
                    w.prop("id", item.id)
                    w.prop("kind", item.kind)
                    w.prop("text", item.text)
                    w.name("sourceMessageIds")
                    w.beginArray()
                    item.sourceMessageIds.forEach { w.value(it) }
                    w.endArray()
                    w.name("sourceFileIds")
                    w.beginArray()
                    item.sourceFileIds.forEach { w.value(it) }
                    w.endArray()
                    item.sourceSpanId?.let { w.prop("sourceSpanId", it) }
                    w.prop("enabled", item.enabled)
                    w.prop("edited", item.edited)
                    w.prop("updatedAt", item.updatedAt)
                    w.endObject()
                }
                w.endArray()
            }

            if (session.compactions != null) {
                w.name("compactions")
                w.beginArray()
                for (span in session.compactions) {
                    writeCompactionSpan(w, span)
                }
                w.endArray()
            }

            w.name("messages")
            w.beginArray()
            for (msg in session.messages) {
                writeMessage(w, msg)
            }
            w.endArray()
            w.endObject()
            return w.toString()
        }

        private fun writeCompactionSpan(w: FastJsonWriter, span: CompactionSpan) {
            w.beginObject()
            w.prop("id", span.id)
            w.prop("startMessageId", span.startMessageId)
            w.prop("endMessageId", span.endMessageId)
            w.prop("title", span.title)
            w.prop("summary", span.summary)
            if (span.keywords != null) {
                w.name("keywords")
                w.beginArray()
                for (kw in span.keywords) w.value(kw)
                w.endArray()
            }
            val cleanDocTypes = span.docTypes?.entries?.filter { it.key.isNotBlank() && it.value.isNotBlank() }
            if (!cleanDocTypes.isNullOrEmpty()) {
                w.name("docTypes")
                w.beginObject()
                for ((k, v) in cleanDocTypes) {
                    w.prop(k, v)
                }
                w.endObject()
            }
            span.editedByUser?.let { w.prop("editedByUser", it) }
            span.disabled?.let { w.prop("disabled", it) }
            w.prop("source", span.source.key)
            w.prop("coveredRounds", span.coveredRounds)
            w.prop("originalTokensEstimate", span.originalTokensEstimate)
            w.prop("summaryTokensEstimate", span.summaryTokensEstimate)
            span.model?.let { w.prop("model", it) }
            w.prop("createdAt", span.createdAt)
            w.prop("updatedAt", span.updatedAt)
            w.endObject()
        }

        private fun writeMessage(w: FastJsonWriter, msg: ChatMessage) {
            w.beginObject()
            w.prop("id", msg.id)
            msg.parentId?.let { w.prop("parentId", it) }
            msg.selectedChildId?.let { w.prop("selectedChildId", it) }
            w.prop("role", msg.role)
            // Deduplicate storage: when structured `blocks` already holds Text/Thinking content,
            // omit redundant top-level `content` / `reasoning` copies (cuts novel DB size & JSON RAM by ~50%!).
            var hasTextBlocks = false
            var hasThinkingBlocks = false
            for (b in msg.blocks) {
                if (b is ReplyBlock.Text) hasTextBlocks = true
                else if (b is ReplyBlock.Thinking) hasThinkingBlocks = true
            }
            if (!hasTextBlocks && msg.content.isNotEmpty()) w.prop("content", msg.content)
            if (!hasThinkingBlocks && msg.reasoning.isNotEmpty()) w.prop("reasoning", msg.reasoning)
            if (msg.thinkingSeconds != null && !msg.thinkingSeconds.isNaN() && !msg.thinkingSeconds.isInfinite()) {
                w.prop("thinkingSeconds", msg.thinkingSeconds)
            }
            val persistedStatus = if (msg.status.isLive) ReplyStatus.STOPPED else msg.status
            w.prop("status", persistedStatus.key)
            msg.stopReason?.let { w.prop("stopReason", it) }
            w.prop("thinkingEnabled", msg.thinkingEnabled)
            w.prop("searchEnabled", msg.searchEnabled)
            w.prop("prefixEnabled", msg.prefixEnabled)
            msg.latestReminder?.let { w.prop("latestReminder", it) }
            msg.model?.let { w.prop("model", it) }
            msg.billingSource?.let { w.prop("billingSource", it) }
            msg.replyEdit?.let { edit ->
                w.name(ReplyEdit.ARCHIVE_KEY)
                w.beginObject()
                w.prop("edited_at", edit.editedAt)
                edit.original?.let { w.prop("original", it) }
                w.endObject()
            }
            if (!msg.errorMessage.isNullOrEmpty()) w.prop("errorMessage", msg.errorMessage)
            w.prop("createdAt", msg.createdAt)

            if (msg.usage != null) {
                w.name("usage")
                w.beginObject()
                msg.usage.inputTokens?.let { w.prop("inputTokens", it) }
                msg.usage.outputTokens?.let { w.prop("outputTokens", it) }
                msg.usage.cachedInputTokens?.let { w.prop("cachedInputTokens", it) }
                msg.usage.contextInputTokens?.let { w.prop("contextInputTokens", it) }
                msg.usage.contextVersion?.let { w.prop("contextVersion", it) }
                w.endObject()
            }
            if (msg.recalledMemory != null) {
                w.name("recalledMemory")
                w.beginObject()
                w.name("roundNumbers")
                w.beginArray()
                for (r in msg.recalledMemory.roundNumbers) w.value(r)
                w.endArray()
                w.name("spanTitles")
                w.beginArray()
                for (t in msg.recalledMemory.spanTitles) w.value(t)
                w.endArray()
                msg.recalledMemory.blockText?.let { w.prop("blockText", it) }
                w.endObject()
            }
            if (msg.files.isNotEmpty()) {
                w.name("files")
                w.beginArray()
                for (f in msg.files) {
                    w.beginObject()
                    w.prop("id", f.id)
                    f.serverId?.let { w.prop("serverId", it) }
                    f.serverIdScope?.let { w.prop("serverIdScope", it) }
                    w.prop("name", f.name)
                    w.prop("size", f.size)
                    w.prop("isImage", f.isImage)
                    w.prop("mimeType", f.mimeType)
                    f.localFileName?.let { w.prop("localFileName", it) }
                    if (f.excludeFromMemory) w.prop("excludeFromMemory", true)
                    w.endObject()
                }
                w.endArray()
            }
            if (msg.blocks.isNotEmpty()) {
                w.name("blocks")
                w.beginArray()
                for (b in msg.blocks) {
                    writeReplyBlock(w, b)
                }
                w.endArray()
            }
            w.endObject()
        }

        private fun writeReplyBlock(w: FastJsonWriter, block: ReplyBlock) {
            w.beginObject()
            when (block) {
                is ReplyBlock.Thinking -> {
                    w.prop("type", "thinking")
                    w.prop("id", block.id)
                    w.prop("text", block.text)
                    block.signature?.let { w.prop("signature", it) }
                    block.startedAtMs?.let { w.prop("startedAtMs", it) }
                    block.endedAtMs?.let { w.prop("endedAtMs", it) }
                    if (block.elapsedSeconds != null && !block.elapsedSeconds.isNaN() && !block.elapsedSeconds.isInfinite()) {
                        w.prop("elapsedSeconds", block.elapsedSeconds)
                    }
                }
                is ReplyBlock.Text -> {
                    w.prop("type", "text")
                    w.prop("id", block.id)
                    w.prop("text", block.text)
                    w.prop("isTemplate", block.isTemplate)
                    if (block.citations.isNotEmpty()) {
                        w.name("citations")
                        w.beginArray()
                        for (c in block.citations) {
                            w.beginObject()
                            w.prop("url", c.url)
                            c.title?.let { w.prop("title", it) }
                            c.citedText?.let { w.prop("citedText", it) }
                            w.endObject()
                        }
                        w.endArray()
                    }
                }
                is ReplyBlock.ServerToolUse -> {
                    w.prop("type", "server_tool_use")
                    w.prop("id", block.id)
                    w.name("info")
                    w.beginObject()
                    w.prop("id", block.info.id)
                    w.prop("name", block.info.name)
                    w.prop("kind", block.info.kind)
                    w.prop("action", block.info.action)
                    w.name("queries")
                    w.beginArray()
                    for (q in block.info.queries) w.value(q)
                    w.endArray()
                    block.info.url?.let { w.prop("url", it) }
                    block.info.pattern?.let { w.prop("pattern", it) }
                    w.endObject()
                }
                is ReplyBlock.WebSearchResult -> {
                    w.prop("type", "web_search_result")
                    w.prop("id", block.id)
                    w.prop("toolUseId", block.toolUseId)
                    w.prop("kind", block.kind)
                    block.errorCode?.let { w.prop("errorCode", it) }
                    w.name("items")
                    w.beginArray()
                    for (it in block.items) {
                        w.beginObject()
                        w.prop("url", it.url)
                        w.prop("title", it.title)
                        it.snippet?.let { v -> w.prop("snippet", v) }
                        it.siteName?.let { v -> w.prop("siteName", v) }
                        it.siteIcon?.let { v -> w.prop("siteIcon", v) }
                        it.pageAge?.let { v -> w.prop("pageAge", v) }
                        w.endObject()
                    }
                    w.endArray()
                }
                is ReplyBlock.WebFetchResult -> {
                    w.prop("type", "web_fetch_result")
                    w.prop("id", block.id)
                    w.prop("toolUseId", block.toolUseId)
                    w.prop("kind", block.kind)
                    block.signature?.let { w.prop("signature", it) }
                    w.name("result")
                    w.beginObject()
                    block.result.url?.let { w.prop("url", it) }
                    block.result.title?.let { w.prop("title", it) }
                    block.result.publishedAt?.let { w.prop("publishedAt", it) }
                    block.result.errorCode?.let { w.prop("errorCode", it) }
                    block.result.documentText?.let { w.prop("documentText", it) }
                    w.endObject()
                }
            }
            w.endObject()
        }

        /**
         * 将持久化 JSON 字符串反序列化为归一化消息树的 [ChatSession]；
         * 当 `strict = true` 时拒绝任何存在单条损坏消息、重复消息 ID 或损坏压缩区间的残缺记录，防止编辑后覆盖原备份。
         */
        internal fun decodeSession(raw: String, strict: Boolean = false): ChatSession {
            val obj = JSONObject(raw)
            if (strict) require(obj.optJSONArray("messages") != null && !obj.optSafeString("id").isNullOrBlank())
            val mArr = obj.optJSONArray("messages") ?: JSONArray()
            val messages = ArrayList<ChatMessage>(mArr.length())
            for (i in 0 until mArr.length()) {
                val m = mArr.optJSONObject(i) ?: continue
                runCatching { decodeMessage(m) }.getOrNull()?.let { messages.add(it) }
            }
            val cArr = obj.optJSONArray("compactions")
            val pins = obj.optJSONArray("fixedMemories")?.let { FixedMemoryJson.decode(it, messages) }
            val pinRevision = FixedMemoryJson.timestamp(obj.opt("fixedMemoriesUpdatedAt"))
            val compactions = if (cArr != null) {
                List(cArr.length()) { idx ->
                    cArr.optJSONObject(idx)?.let { runCatching { decodeCompactionSpan(it) }.getOrNull() }
                }.filterNotNull()
            } else null

            if (strict) {
                // Recovery tooling may salvage individual entries. An editable database read
                // must never save that partial result over an unreadable original.
                require(messages.size == mArr.length() && messages.map { it.id }.toSet().size == messages.size)
                require(obj.isNull("compactions") || cArr != null && compactions?.size == cArr.length())
                require(obj.isNull("fixedMemories") || pins != null)
                require(obj.isNull("fixedMemoriesUpdatedAt") || pinRevision != null)
            }
            val pinnedAt = if (obj.has("pinnedAt") && !obj.isNull("pinnedAt")) obj.optLong("pinnedAt") else null
            val isPinned = if (obj.has("isPinned")) obj.optBoolean("isPinned", pinnedAt != null) else (pinnedAt != null)

            return ChatSession(
                id = obj.optSafeString("id")?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString(),
                title = obj.optSafeString("title") ?: "",
                rootMessageId = obj.optSafeString("rootMessageId"),
                messages = messages,
                compactions = compactions,
                fixedMemories = pins.orEmpty(),
                fixedMemoriesUpdatedAt = pinRevision,
                compactionsUpdatedAt = if (obj.has("compactionsUpdatedAt") && !obj.isNull("compactionsUpdatedAt")) obj.optLong("compactionsUpdatedAt") else null,
                autoCompact = if (obj.has("autoCompact") && !obj.isNull("autoCompact")) obj.optBoolean("autoCompact") else null,
                createdAt = obj.optLong("createdAt", System.currentTimeMillis()),
                updatedAt = obj.optLong("updatedAt", System.currentTimeMillis()),
                isPinned = isPinned,
                pinnedAt = pinnedAt,
                hasLoadedMessages = true,
            ).normalizedTree()
        }

        private fun decodeCompactionSpan(o: JSONObject): CompactionSpan {
            val kwArr = o.optJSONArray("keywords")
            val keywords = if (kwArr != null) List(kwArr.length()) { kwArr.optNullableString(it).orEmpty() }.filter { it.isNotBlank() } else null
            val dtObj = o.optJSONObject("docTypes")
            val docTypes = if (dtObj != null) {
                val map = LinkedHashMap<String, String>()
                val iter = dtObj.keys()
                while (iter.hasNext()) {
                    val k = (iter.next() as? String)?.takeIf { it.isNotBlank() } ?: continue
                    val v = (dtObj.opt(k) as? String)?.takeIf { it.isNotBlank() } ?: continue
                    map[k] = v
                }
                map.takeIf { it.isNotEmpty() }
            } else null
            return CompactionSpan(
                id = o.optSafeString("id") ?: UUID.randomUUID().toString(),
                startMessageId = o.optSafeString("startMessageId") ?: "",
                endMessageId = o.optSafeString("endMessageId") ?: "",
                title = o.optSafeString("title") ?: "",
                summary = o.optSafeString("summary") ?: "",
                keywords = keywords,
                editedByUser = if (o.has("editedByUser") && !o.isNull("editedByUser")) o.optBoolean("editedByUser") else null,
                disabled = if (o.has("disabled") && !o.isNull("disabled")) o.optBoolean("disabled") else null,
                source = CompactionSource.fromKey(o.optSafeString("source")),
                coveredRounds = o.optInt("coveredRounds", 0),
                originalTokensEstimate = o.optInt("originalTokensEstimate", 0),
                summaryTokensEstimate = o.optInt("summaryTokensEstimate", 0),
                model = o.optSafeString("model"),
                createdAt = o.optLong("createdAt", System.currentTimeMillis()),
                updatedAt = o.optLong("updatedAt", System.currentTimeMillis()),
                docTypes = docTypes,
            )
        }

        private fun decodeMessage(m: JSONObject): ChatMessage {
            val rawStatus = ReplyStatus.fromKey(m.optSafeString("status") ?: "done")
            val safeStatus = if (rawStatus.isLive) ReplyStatus.STOPPED else rawStatus
            val thinkingSec = if (m.has("thinkingSeconds") && !m.isNull("thinkingSeconds")) {
                m.optDouble("thinkingSeconds").takeIf { !it.isNaN() }
            } else null

            val usageObj = m.optJSONObject("usage")
            val usage = if (usageObj != null) {
                MessageTokenUsage(
                    inputTokens = if (usageObj.has("inputTokens") && !usageObj.isNull("inputTokens")) usageObj.optInt("inputTokens") else null,
                    outputTokens = if (usageObj.has("outputTokens") && !usageObj.isNull("outputTokens")) usageObj.optInt("outputTokens") else null,
                    cachedInputTokens = if (usageObj.has("cachedInputTokens") && !usageObj.isNull("cachedInputTokens")) usageObj.optInt("cachedInputTokens") else null,
                    contextInputTokens = if (!usageObj.isNull("contextInputTokens")) usageObj.optInt("contextInputTokens") else null,
                    contextVersion = if (!usageObj.isNull("contextVersion")) usageObj.optLong("contextVersion") else null,
                )
            } else if ((m.has("inputTokens") && !m.isNull("inputTokens")) || (m.has("outputTokens") && !m.isNull("outputTokens"))) {
                MessageTokenUsage(
                    inputTokens = if (m.has("inputTokens") && !m.isNull("inputTokens")) m.optInt("inputTokens") else null,
                    outputTokens = if (m.has("outputTokens") && !m.isNull("outputTokens")) m.optInt("outputTokens") else null,
                )
            } else null

            val recalledObj = m.optJSONObject("recalledMemory")
            val recalled = if (recalledObj != null) {
                val rArr = recalledObj.optJSONArray("roundNumbers") ?: JSONArray()
                val tArr = recalledObj.optJSONArray("spanTitles") ?: JSONArray()
                RecalledMemory(
                    roundNumbers = List(rArr.length()) { rArr.optInt(it) },
                    spanTitles = List(tArr.length()) { tArr.optNullableString(it).orEmpty() },
                    blockText = recalledObj.optSafeString("blockText"),
                )
            } else null

            val fArr = m.optJSONArray("files")
            val files = if (fArr != null) {
                List(fArr.length()) { i ->
                    fArr.optJSONObject(i)?.let { fo ->
                        FileAttachment(
                            id = fo.optSafeString("id") ?: UUID.randomUUID().toString(),
                            serverId = fo.optSafeString("serverId"),
                            serverIdScope = fo.optSafeString("serverIdScope"),
                            name = fo.optSafeString("name") ?: "file",
                            size = fo.optLong("size", 0L),
                            isImage = fo.optBoolean("isImage", false),
                            mimeType = fo.optSafeString("mimeType") ?: "application/octet-stream",
                            localFileName = fo.optSafeString("localFileName"),
                            excludeFromMemory = fo.optBoolean("excludeFromMemory", false),
                        )
                    }
                }.filterNotNull()
            } else emptyList()

            val bArr = m.optJSONArray("blocks")
            val blocks = if (bArr != null) {
                List(bArr.length()) { i -> bArr.optJSONObject(i)?.let { decodeReplyBlock(it) } }.filterNotNull()
            } else emptyList()

            val rawContent = m.optSafeString("content") ?: ""
            val rawReasoning = m.optSafeString("reasoning") ?: ""
            var textBlockCount = 0
            var singleTextRef: String? = null
            var thinkBlockCount = 0
            var singleThinkRef: String? = null
            for (b in blocks) {
                when (b) {
                    is ReplyBlock.Text -> {
                        textBlockCount += 1
                        if (textBlockCount == 1) singleTextRef = b.text
                    }
                    is ReplyBlock.Thinking -> if (b.text.isNotEmpty()) {
                        thinkBlockCount += 1
                        if (thinkBlockCount == 1) singleThinkRef = b.text
                    }
                    else -> Unit
                }
            }
            // Share immutable String reference in the 99% single-block case (cuts 1,000-round RAM ~45%!)
            val restoredContent = when {
                rawContent.isNotEmpty() || textBlockCount == 0 -> rawContent
                textBlockCount == 1 -> singleTextRef.orEmpty()
                else -> buildString {
                    for (b in blocks) if (b is ReplyBlock.Text) append(b.text)
                }
            }
            val restoredReasoning = when {
                rawReasoning.isNotEmpty() || thinkBlockCount == 0 -> rawReasoning
                thinkBlockCount == 1 -> singleThinkRef.orEmpty()
                else -> buildString {
                    var first = true
                    for (b in blocks) if (b is ReplyBlock.Thinking && b.text.isNotEmpty()) {
                        if (!first) append('\n')
                        append(b.text)
                        first = false
                    }
                }
            }

            return ChatMessage(
                id = m.optSafeString("id")?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString(),
                parentId = m.optSafeString("parentId"),
                selectedChildId = m.optSafeString("selectedChildId"),
                role = m.optSafeString("role") ?: "user",
                content = restoredContent,
                reasoning = restoredReasoning,
                thinkingSeconds = thinkingSec,
                files = files,
                blocks = blocks,
                status = safeStatus,
                stopReason = m.optSafeString("stopReason"),
                thinkingEnabled = m.optBoolean("thinkingEnabled", false),
                searchEnabled = m.optBoolean("searchEnabled", false),
                prefixEnabled = m.optBoolean("prefixEnabled", true),
                latestReminder = m.optSafeString("latestReminder"),
                recalledMemory = recalled,
                usage = usage,
                model = m.optSafeString("model"),
                billingSource = m.optSafeString("billingSource"),
                replyEdit = if (m.optSafeString("role") == "assistant")
                    ReplyEdit.parse(m.optJSONObject(ReplyEdit.ARCHIVE_KEY)) else null,
                createdAt = m.optLong("createdAt", System.currentTimeMillis()),
                errorMessage = m.optSafeString("errorMessage"),
            )
        }

        private fun decodeReplyBlock(o: JSONObject): ReplyBlock? {
            val id = o.optSafeString("id") ?: UUID.randomUUID().toString()
            return when (o.optSafeString("type")) {
                "thinking" -> ReplyBlock.Thinking(
                    id = id,
                    text = o.optSafeString("text") ?: "",
                    signature = o.optSafeString("signature"),
                    startedAtMs = if (o.has("startedAtMs") && !o.isNull("startedAtMs")) o.optLong("startedAtMs") else null,
                    endedAtMs = if (o.has("endedAtMs") && !o.isNull("endedAtMs")) o.optLong("endedAtMs") else null,
                    elapsedSeconds = if (o.has("elapsedSeconds") && !o.isNull("elapsedSeconds")) o.optDouble("elapsedSeconds").takeIf { !it.isNaN() } else null,
                )
                "text" -> {
                    val cArr = o.optJSONArray("citations")
                    val citations = if (cArr != null) {
                        List(cArr.length()) { i ->
                            cArr.optJSONObject(i)?.let { co ->
                                TextCitation(
                                    url = co.optSafeString("url") ?: "",
                                    title = co.optSafeString("title"),
                                    citedText = co.optSafeString("citedText"),
                                )
                            }
                        }.filterNotNull()
                    } else emptyList()
                    ReplyBlock.Text(
                        id = id,
                        text = o.optSafeString("text") ?: "",
                        citations = citations,
                        isTemplate = o.optBoolean("isTemplate", false),
                    )
                }
                "server_tool_use" -> {
                    val io = o.optJSONObject("info") ?: return null
                    val qArr = io.optJSONArray("queries") ?: JSONArray()
                    ReplyBlock.ServerToolUse(
                        id = id,
                        info = ServerToolUseInfo(
                            id = io.optSafeString("id") ?: "",
                            name = io.optSafeString("name") ?: "",
                            kind = io.optSafeString("kind") ?: "search",
                            action = io.optSafeString("action") ?: "search",
                            queries = List(qArr.length()) { qArr.optNullableString(it).orEmpty() }.filter { it.isNotBlank() },
                            url = io.optSafeString("url"),
                            pattern = io.optSafeString("pattern"),
                        ),
                    )
                }
                "web_search_result" -> {
                    val iArr = o.optJSONArray("items") ?: JSONArray()
                    val items = List(iArr.length()) { i ->
                        iArr.optJSONObject(i)?.let { item ->
                            WebSearchResultItem(
                                url = item.optSafeString("url") ?: "",
                                title = item.optSafeString("title") ?: "",
                                snippet = item.optSafeString("snippet"),
                                siteName = item.optSafeString("siteName"),
                                siteIcon = item.optSafeString("siteIcon"),
                                pageAge = item.optSafeString("pageAge"),
                            )
                        }
                    }.filterNotNull()
                    ReplyBlock.WebSearchResult(
                        id = id,
                        toolUseId = o.optSafeString("toolUseId") ?: "",
                        kind = o.optSafeString("kind") ?: "search",
                        items = items,
                        errorCode = o.optSafeString("errorCode"),
                    )
                }
                "web_fetch_result" -> {
                    val ro = o.optJSONObject("result")
                    ReplyBlock.WebFetchResult(
                        id = id,
                        toolUseId = o.optSafeString("toolUseId") ?: "",
                        kind = o.optSafeString("kind") ?: "open_page",
                        signature = o.optSafeString("signature"),
                        result = WebFetchResultInfo(
                            url = ro?.optSafeString("url"),
                            title = ro?.optSafeString("title"),
                            publishedAt = ro?.optSafeString("publishedAt"),
                            errorCode = ro?.optSafeString("errorCode"),
                            documentText = ro?.optSafeString("documentText"),
                        ),
                    )
                }
                else -> null
            }
        }

        private fun JSONObject.optSafeString(key: String): String? {
            if (!has(key) || isNull(key)) return null
            val raw = opt(key)
            if (raw is JSONObject || raw is JSONArray) return null
            return raw?.toString()
        }
    }
}

/** One definition for the durable edit and the active conversation published after commit. */
internal fun ChatSession.withCompactionOff(disableSpans: Boolean, now: Long): ChatSession {
    val restore = disableSpans && compactions?.any { it.disabled != true } == true
    if (!restore && autoCompact != true) return this
    return copy(
        autoCompact = if (autoCompact == true) false else autoCompact,
        compactions = if (restore) compactions?.map {
            if (it.disabled == true) it else it.copy(disabled = true, updatedAt = now)
        } else compactions,
        compactionsUpdatedAt = if (restore) now else compactionsUpdatedAt,
    )
}
