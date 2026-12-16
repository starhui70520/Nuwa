package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import java.io.File

/** Page rows and the roles that gave them access are published together. */
internal data class BoundHistoryPage(
    val page: CatalogPage,
    val bindings: Map<String, SessionCreationBinding>,
)

/**
 * Cross-store reads only. Never ATTACH a second file to either live connection pool:
 * Android would disable WAL there. Both paths come from the application's open helpers.
 * No user-supplied identifiers, restore paths, or SQL fragments are accepted.
 */
internal class StudioHistory(
    private val chat: ChatDatabase,
    private val studio: KnowledgeDatabase,
    private val unsaved: Map<String, SessionCreationBinding>,
) {
    /** Ordinary chat installations retain the original single-store fast path. */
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

    /** Resolve only search results, currently open chats and staged import targets. */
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

    /** Create a reader with no path of its own and never unlink attached files on a read error. */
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
