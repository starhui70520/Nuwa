package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import java.io.File

/**
 * 模块职责：跨主聊天数据库（[ChatDatabase]）与创作工坊数据库（[KnowledgeDatabase]）的无损只读联合分页查询器。
 * 调用链与依赖：被 `ChatViewModel` 与侧边栏目录刷新逻辑调用，关联 `session_catalog`、`session_creation_bindings`、
 * [SessionBindingJournal] 与 [HistoryCleanup]，分别输出普通无绑定对话分页（[ordinary]）、项目历史窗口（[project]）及单角色专属私聊（[dedicated]）。
 * 核心约束：
 * 1. **严禁在任一常驻 `SQLiteOpenHelper` 连接池上直接执行 `ATTACH DATABASE`**：Android SQLite 一旦对连接执行 `ATTACH` 会禁用 WAL 并发特性！本类每次跨库联合查询均打开一个独立的 `:memory:` 临时内存连接，将两个物理库 `ATTACH` 至该临时连接并开启 `PRAGMA query_only=ON`，用完即关。
 * 2. 临时视图 `visible_bindings` 自动合并主库尚未投递的 `pending_session_bindings` 并剔除 `pending_history_cleanup` 中的待删会话/角色，确保跨 WAL 崩溃恢复窗口期内的视图严格单调一致。
 */

/** 项目或专属角色会话分页结果及其对应的权威角色绑定映射。 */
internal data class BoundHistoryPage(
    val page: CatalogPage,
    val bindings: Map<String, SessionCreationBinding>,
)

/**
 * 基于独立 `:memory:` 只读连接与 `ATTACH DATABASE` 临时视图的跨库历史目录查询引擎。
 */
internal class StudioHistory(
    private val chat: ChatDatabase,
    private val studio: KnowledgeDatabase,
    private val unsaved: Map<String, SessionCreationBinding>,
) {
    /** 分页读取普通对话目录（自动排除已关联创作项目或角色私聊的会话；若无任何工坊绑定则直接走单库零开销快路径）。 */
    fun ordinary(
        anchor: SessionSummary? = null,
        direction: CatalogDirection = CatalogDirection.FIRST,
        size: Int = HistoryCatalog.PAGE_SIZE,
    ): CatalogPage {
        if (!hasLinks()) return chat.catalog.page(anchor, direction, size)
        return withDirectory { reader ->
            HistoryCatalog(chat, reader).page(anchor, direction, size)
        }
    }

    /**
     * Only the primary connection can see a still-uncommitted import. Filter each
     * page before counting it, even when every recent session belongs to a project.
     * Retain at most one batch plus the first visible page and its lookahead.
     */
    fun importPreview(checkCurrent: () -> Unit): CatalogPage {
        check(chat.readableDatabase.inTransaction())
        if (!hasLinks()) return chat.catalog.page()
        val limit = HistoryCatalog.PAGE_SIZE
        val visible = ArrayList<SessionSummary>(limit)
        var cursor: SessionSummary? = null
        do {
            checkCurrent()
            val direction = if (cursor == null) CatalogDirection.FIRST else CatalogDirection.OLDER
            val source = chat.catalog.page(cursor, direction, size = 400)
            val bound = links(source.rows.map { it.id })
            for (row in source.rows) {
                if (row.id in bound) continue
                if (visible.size == limit) return CatalogPage(visible, false, true)
                visible.add(row)
            }
            cursor = if (source.hasOlder) source.rows.last() else null
        } while (cursor != null)
        return CatalogPage(visible, false, false)
    }

    private fun hasLinks(): Boolean {
        val main = chat.readableDatabase
        return (main.hasTable(SessionBindingJournal.TABLE) &&
            main.hasRow("SELECT 1 FROM ${SessionBindingJournal.TABLE} LIMIT 1")) ||
            studio.readableDatabase.hasRow("SELECT 1 FROM session_creation_bindings LIMIT 1")
    }

    /** 按“内存未落盘 -> 主库预写绑定日志 -> 工坊持久化表 -> 主库清理墓碑过滤”优先级解析给定 [ids] 的最新角色绑定。 */
    fun links(ids: Collection<String>): Map<String, SessionCreationBinding> {
        if (ids.isEmpty()) return emptyMap()
        if (unsaved.isEmpty() && !hasLinks()) return emptyMap()
        val requested = ids.toHashSet()
        // Search may race delivery. Read in the order in which ownership moves:
        // memory -> main WAL -> studio WAL. Delivery publishes before removing each copy.
        val staged = requested.mapNotNull { id -> unsaved[id]?.let { id to it } }
        val pending = SessionBindingJournal.pending(chat, requested)
        val out = studio.loadSessionBindings(requested).toMutableMap()
        out.putAll(pending)
        out.putAll(staged)
        return HistoryCleanup.filterBindings(chat, out)
    }

    /** 分页读取指定创作项目 [id] 下关联的历史会话窗口。 */
    fun project(
        id: String,
        anchor: SessionSummary? = null,
        direction: CatalogDirection = CatalogDirection.FIRST,
        size: Int = PROJECT_SIZE,
    ): BoundHistoryPage {
        require(id.isNotBlank() && size in 1..HistoryCatalog.PAGE_SIZE)
        require((anchor == null) == (direction == CatalogDirection.FIRST))
        return readBound(id, false, anchor, direction, size)
    }

    /** 读取指定角色卡 [characterId] 的最新一条非项目专属私聊摘要。 */
    fun dedicated(characterId: String): BoundHistoryPage {
        require(characterId.isNotBlank())
        return readBound(characterId, true, null, CatalogDirection.FIRST, 1)
    }

    /** For sparse projects, fetch members first. For a large project seek by (time, id). */
    private fun readBound(
        id: String,
        dedicated: Boolean,
        anchor: SessionSummary?,
        direction: CatalogDirection,
        size: Int,
    ): BoundHistoryPage {
        val args = if (dedicated) arrayOf(id, SessionRoleMode.CHARACTER_CHAT.key) else arrayOf(id)
        val where = if (dedicated) {
            "b.character_id = ? AND b.mode = ? AND (b.group_id IS NULL OR trim(b.group_id) = '')"
        } else "b.group_id = ?"
        val recent = studio.readableDatabase.hasRow(
            "SELECT 1 FROM session_creation_bindings b WHERE $where LIMIT 1 OFFSET 1024", args,
        ) && !chat.readableDatabase.isReadOnly
        if (recent) {
            // Avoid adding this index to ordinary archives and small projects. This method
            // runs on the serialized writer, outside any multi-file transaction.
            chat.writableDatabase.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_catalog_project_time ON session_catalog(updated_at DESC, id DESC)",
            )
        }
        val newer = direction == CatalogDirection.NEWER
        val op = if (newer) ">" else "<"
        val order = if (newer) "ASC" else "DESC"
        val values = args.toMutableList()
        val sql = buildString {
            append("SELECT c.id, c.title, c.is_pinned, c.pinned_at, c.created_at, c.updated_at, c.auto_compact ")
            if (recent) {
                append("FROM history.session_catalog c INDEXED BY idx_catalog_project_time ")
                append("WHERE EXISTS (SELECT 1 FROM visible_bindings b WHERE b.session_id = c.id AND $where)")
            } else {
                append("FROM visible_bindings b CROSS JOIN history.session_catalog c ON c.id = b.session_id ")
                append("WHERE $where")
            }
            if (anchor != null) {
                append(" AND (c.updated_at,c.id) $op (CAST(? AS INTEGER),?)")
                values.add(anchor.updatedAt.toString())
                values.add(anchor.id)
            }
            append(" ORDER BY c.updated_at $order, c.id $order LIMIT ?")
            values.add((size + 1).toString())
        }
        val rows = ArrayList<SessionSummary>(size + 1)
        withDirectory { reader ->
            reader.rawQuery(sql, values.toTypedArray()).use { cursor ->
                while (cursor.moveToNext()) rows.add(cursor.catalogSummary())
            }
        }
        val more = rows.size > size
        if (more) rows.removeAt(rows.lastIndex)
        if (newer) rows.reverse()
        val page = CatalogPage(rows, if (newer) more else anchor != null, if (newer) anchor != null else more)
        val bindings = links(rows.map { it.id })
        // A stale result must never convert a character conversation to a regular one.
        check(rows.all { row ->
            val b = bindings[row.id]
            if (dedicated) b?.characterId == id && b.mode == SessionRoleMode.CHARACTER_CHAT && b.groupId.isNullOrBlank()
            else b?.groupId == id
        }) { "对话关联已改变，请重试" }
        return BoundHistoryPage(page, bindings)
    }

    /** 打开独立 `:memory:` SQLite 连接，挂载主历史库与工坊库文件，构建崩溃一致性 `visible_bindings` 临时视图并在 `query_only=ON` 下执行查询。 */
    private fun <T> withDirectory(block: (SQLiteDatabase) -> T): T {
        val source = chat.readableDatabase
        check(!source.inTransaction()) { "未提交的目录必须从主连接读取" }
        val historyPath = source.path
        val studioPath = studio.readableDatabase.path
        check(File(historyPath).isFile && File(studioPath).isFile)
        return SQLiteDatabase.openDatabase(
            ":memory:", null, SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            { throw SQLiteDatabaseCorruptException("无法读取会话关联索引") },
        ).use { reader ->
            reader.execSQL("ATTACH DATABASE ? AS history", arrayOf(historyPath))
            reader.execSQL("ATTACH DATABASE ? AS studio", arrayOf(studioPath))
            val pending = SessionBindingJournal.TABLE
            val cleanup = HistoryCleanup.TABLE
            val hasPending = source.hasTable(pending) && source.hasRow("SELECT 1 FROM $pending LIMIT 1")
            val hasCleanup = source.hasTable(cleanup) && source.hasRow("SELECT 1 FROM $cleanup LIMIT 1")
            // A crash may leave a primary commit waiting for the knowledge store. The primary
            // binding wins, and a committed deletion must not be exposed by a stale second WAL.
            val visible = buildString {
                append("CREATE TEMP VIEW visible_bindings AS SELECT * FROM (")
                append("SELECT session_id, mode, group_id, character_id FROM studio.session_creation_bindings stored")
                if (hasPending) {
                    append(" WHERE NOT EXISTS (SELECT 1 FROM history.$pending p WHERE p.session_id = stored.session_id)")
                    append(" UNION ALL SELECT session_id, mode, group_id, character_id FROM history.$pending")
                }
                append(") visible")
                if (hasCleanup) {
                    append(" WHERE NOT EXISTS (SELECT 1 FROM history.$cleanup h WHERE h.kind='session' AND h.target=visible.session_id)")
                    append(" AND NOT EXISTS (SELECT 1 FROM history.$cleanup h WHERE h.kind='character'")
                    append(" AND visible.mode='${SessionRoleMode.CHARACTER_CHAT.key}' AND h.target=visible.character_id)")
                }
            }
            reader.execSQL(visible)
            reader.execSQL("PRAGMA query_only=ON")
            block(reader)
        }
    }

    private fun SQLiteDatabase.hasTable(name: String): Boolean =
        hasRow("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(name))

    private fun SQLiteDatabase.hasRow(sql: String, args: Array<String>? = null): Boolean =
        rawQuery(sql, args).use { it.moveToFirst() }

    companion object {
        const val PROJECT_SIZE = 48
    }
}
