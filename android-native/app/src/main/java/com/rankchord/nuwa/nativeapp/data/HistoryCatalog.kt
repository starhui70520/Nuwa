package com.rankchord.nuwa.nativeapp.data

import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.os.CancellationSignal
import com.rankchord.nuwa.nativeapp.model.SessionSummary

/** The page lives in the drawer. The total and all data operations refer to the database. */
internal data class CatalogPage(
    val rows: List<SessionSummary>,
    val hasNewer: Boolean,
    val hasOlder: Boolean,
) {
    companion object {
        val EMPTY = CatalogPage(emptyList(), false, false)
    }
}

internal enum class CatalogDirection { FIRST, NEWER, OLDER }

/**
 * Every operation except the explicit all-record iterator has a fixed memory bound or is
 * proportional to a caller-selected set. Timestamps are not unique. The ID is part of
 * both the sort order and the cursor, including for pinned legacy rows without pinned_at.
 */
internal class HistoryCatalog(private val store: ChatDatabase) {
    private val db get() = store.readableDatabase

    fun count(): Int = db.compileStatement("SELECT COUNT(*) FROM session_catalog").use {
        it.simpleQueryForLong().toInt()
    }

    fun page(
        anchor: SessionSummary? = null,
        direction: CatalogDirection = CatalogDirection.FIRST,
        size: Int = PAGE_SIZE,
    ): CatalogPage {
        require(size in 1..1024)
        require((anchor == null) == (direction == CatalogDirection.FIRST))
        val newer = direction == CatalogDirection.NEWER
        val order = if (newer) "ASC" else "DESC"
        val cmp = if (newer) ">" else "<"
        val args = ArrayList<String>(5)
        val where = if (anchor == null) "" else {
            args.add(if (anchor.isPinned) "1" else "0")
            args.add((anchor.pinnedAt ?: anchor.updatedAt).toString())
            args.add(anchor.updatedAt.toString())
            args.add(anchor.id)
            // rawQuery binds strings. COALESCE has no affinity and needs explicit numeric parameters.
            "WHERE (is_pinned, COALESCE(pinned_at, updated_at), updated_at, id) $cmp " +
                "(CAST(? AS INTEGER), CAST(? AS INTEGER), CAST(? AS INTEGER), ?)"
        }
        args.add((size + 1).toString())
        val rows = ArrayList<SessionSummary>(size)
        val more = db.rawQuery(
            "SELECT $COLUMNS FROM session_catalog $where ORDER BY is_pinned $order, " +
                "COALESCE(pinned_at, updated_at) $order, updated_at $order, id $order LIMIT ?",
            args.toTypedArray(),
        ).use { cursor ->
            while (rows.size < size && cursor.moveToNext()) rows.add(cursor.summary())
            cursor.moveToNext()
        }
        if (newer) rows.reverse()
        return CatalogPage(
            rows = rows,
            hasNewer = if (newer) more else anchor != null,
            hasOlder = if (newer) anchor != null else more,
        )
    }

    fun find(ids: Collection<String>): List<SessionSummary> {
        if (ids.isEmpty()) return emptyList()
        val output = ArrayList<SessionSummary>(ids.size)
        ids.asSequence().chunked(400).forEach { slice ->
            val binds = slice.joinToString(",") { "?" }
            db.rawQuery("SELECT $COLUMNS FROM session_catalog WHERE id IN ($binds)", slice.toTypedArray()).use { c ->
                while (c.moveToNext()) output.add(c.summary())
            }
        }
        return output
    }

    /** Used during import only. Existing divergent branches participate in deduplication. */
    fun branchRecords(): List<SessionSummary> =
        db.rawQuery("SELECT $COLUMNS FROM session_catalog WHERE title GLOB 'D分支·*'", null).use { c ->
            buildList { while (c.moveToNext()) add(c.summary()) }
        }

    fun branchTitles(prefix: String): Set<String> =
        db.rawQuery("SELECT title FROM session_catalog WHERE instr(title, ?) = 1", arrayOf(prefix)).use { c ->
            buildSet { while (c.moveToNext()) add(c.getString(0)) }
        }

    /** Stable ID scan for backfill and exports; sorting by updated_at can skip a row when edited. */
    fun timestamps(after: String?, size: Int = 256): List<Pair<String, Long>> {
        require(size in 1..1024)
        val sql = "SELECT id, updated_at FROM session_catalog " + if (after == null) {
            "ORDER BY id LIMIT ?"
        } else {
            "WHERE id > ? ORDER BY id LIMIT ?"
        }
        val args = if (after == null) arrayOf(size.toString()) else arrayOf(after, size.toString())
        return db.rawQuery(sql, args).use { c ->
            buildList(size) { while (c.moveToNext()) add(c.getString(0) to c.getLong(1)) }
        }
    }

    fun allById(): Sequence<SessionSummary> = sequence {
        var last: String? = null
        while (true) {
            val cursorId = last
            val where = if (cursorId == null) "" else "WHERE id > ?"
            val args = cursorId?.let { arrayOf(it) }
            val rows = db.rawQuery(
                "SELECT $COLUMNS FROM session_catalog $where ORDER BY id LIMIT $PAGE_SIZE", args,
            ).use { c -> buildList { while (c.moveToNext()) add(c.summary()) } }
            yieldAll(rows)
            if (rows.size < PAGE_SIZE) break
            last = rows.last().id
        }
    }

    /**
     * Fallback for titles that haven't reached the secondary index. Stream bounded batches
     * and use the same full-width folding and exact clauses as snippet verification.
     */
    fun matchingTitles(
        clauses: List<String>,
        excluded: Set<String>,
        limit: Int,
        signal: CancellationSignal,
    ): List<SessionSummary> {
        if (clauses.isEmpty() || limit <= 0) return emptyList()
        val found = ArrayList<SessionSummary>(limit)
        val columnFilter = clauses.take(8).joinToString(" AND ") { "instr(lower(title), ?) > 0" }
        val folded = clauses.any { clause -> clause.any { it in '!'..'~' } }
        val match = if (folded) "($columnFilter) OR title GLOB '*[！-～]*'" else columnFilter
        val sql = "SELECT $COLUMNS FROM session_catalog WHERE $match " +
            "ORDER BY is_pinned DESC, COALESCE(pinned_at, updated_at) DESC, updated_at DESC, id DESC"
        db.rawQuery(sql, clauses.take(8).toTypedArray(), signal).use { c ->
            while (found.size < limit && c.moveToNext()) {
                signal.throwIfCanceled()
                if (c.getString(0) in excluded) continue
                if (SearchTokenizer.extractSnippet(c.getString(1), clauses) != null) found.add(c.summary())
            }
        }
        return found
    }

    private fun Cursor.summary() = SessionSummary(
        id = getString(0), title = getString(1),
        isPinned = getInt(2) != 0, pinnedAt = if (isNull(3)) null else getLong(3),
        createdAt = getLong(4), updatedAt = getLong(5),
        autoCompact = if (isNull(6)) null else getInt(6) != 0,
    )

    companion object {
        const val PAGE_SIZE = 256
        private const val COLUMNS = "id, title, is_pinned, pinned_at, created_at, updated_at, auto_compact"

        fun ensurePageIndex(db: SQLiteDatabase) {
            // Additive index only. Existing v3 databases can still be opened by an older app.
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_catalog_window ON session_catalog " +
                    "(is_pinned DESC, COALESCE(pinned_at, updated_at) DESC, updated_at DESC, id DESC)",
            )
        }
    }
}
