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
internal class HistoryCatalog(
    private val store: HistoryReader,
    private val ordinaryReader: SQLiteDatabase? = null,
) {
    private val db get() = ordinaryReader ?: store.getReadableDatabase()

    fun count(): Int = CatalogCounts.read(db).catalog

    /**
     * Seek the two pinned_at ranges separately. A comparison on (is_pinned, COALESCE(...), ...)
     * only seeks the first column on some Android SQLite versions. A previous-page query would
     * then read every other unpinned row before returning a single result.
     */
    fun page(
        anchor: SessionSummary? = null,
        direction: CatalogDirection = CatalogDirection.FIRST,
        size: Int = PAGE_SIZE,
    ): CatalogPage {
        require(size in 1..1024)
        require((anchor == null) == (direction == CatalogDirection.FIRST))
        val newer = direction == CatalogDirection.NEWER
        val rows = ArrayList<SessionSummary>(size + 1)
        val firstPinned = anchor?.isPinned ?: true
        val groups = if (firstPinned == newer) listOf(firstPinned) else listOf(firstPinned, !firstPinned)
        val order = if (newer) ORDER.reversed() else ORDER
        for (pinned in groups) {
            val remaining = size + 1 - rows.size
            if (remaining == 0) break
            val key = anchor?.takeIf { it.isPinned == pinned }
            val matches = ArrayList<SessionSummary>(remaining)
            seek(matches, pinned, hasPinTime = false, key, newer, remaining)
            val before = matches.size
            seek(matches, pinned, hasPinTime = true, key, newer, remaining)
            if (before > 0 && matches.size > before) matches.sortWith(order)
            rows.addAll(matches.subList(0, minOf(matches.size, remaining)))
        }
        val more = rows.size > size
        if (more) rows.removeAt(rows.lastIndex)
        if (newer) rows.reverse()
        return CatalogPage(
            rows = rows,
            hasNewer = if (newer) more else anchor != null,
            hasOlder = if (newer) anchor != null else more,
        )
    }

    private fun seek(
        rows: MutableList<SessionSummary>,
        pinned: Boolean,
        hasPinTime: Boolean,
        anchor: SessionSummary?,
        newer: Boolean,
        limit: Int,
    ) {
        val order = if (newer) "ASC" else "DESC"
        val cmp = if (newer) ">" else "<"
        val args = ArrayList<String>(5)
        val sql = buildString {
            append("SELECT $COLUMNS FROM session_catalog INDEXED BY ")
            // Some imported rows retain a timestamp after being unpinned. SQLite 3.19
            // otherwise scans the entire unpinned range and sorts it on every page.
            // A literal predicate lets the planner prove the partial index applies.
            if (!pinned && hasPinTime && !db.isReadOnly) {
                append("idx_catalog_unpinned_time WHERE is_pinned = 0 AND pinned_at IS NOT NULL")
            } else {
                append("idx_catalog_sort WHERE is_pinned = ?")
                args.add(if (pinned) "1" else "0")
                append(if (hasPinTime) " AND pinned_at IS NOT NULL" else " AND pinned_at IS NULL")
            }
            if (ordinaryReader != null) {
                append(" AND NOT EXISTS (SELECT 1 FROM visible_bindings b WHERE b.session_id=session_catalog.id)")
            }
            if (anchor != null) {
                if (pinned) {
                    // Both pin groups compare against the same logical tuple, even when the
                    // anchor has an explicit pin time and a legacy neighbor has only updated_at.
                    val key = if (hasPinTime) "pinned_at" else "updated_at"
                    append(" AND ($key, updated_at, id) $cmp (CAST(? AS INTEGER), CAST(? AS INTEGER), ?)")
                    args.add((anchor.pinnedAt ?: anchor.updatedAt).toString())
                } else {
                    append(" AND (updated_at, id) $cmp (CAST(? AS INTEGER), ?)")
                }
                args.add(anchor.updatedAt.toString())
                args.add(anchor.id)
            }
            append(" ORDER BY ")
            if (pinned && hasPinTime) append("pinned_at $order, ")
            append("updated_at $order, id $order LIMIT ?")
            args.add(limit.toString())
        }
        db.rawQuery(sql, args.toTypedArray()).use { cursor ->
            while (cursor.moveToNext()) rows.add(cursor.catalogSummary())
        }
    }

    fun find(ids: Collection<String>): List<SessionSummary> {
        if (ids.isEmpty()) return emptyList()
        val output = ArrayList<SessionSummary>(ids.size)
        ids.asSequence().chunked(400).forEach { slice ->
            val binds = slice.joinToString(",") { "?" }
            db.rawQuery("SELECT $COLUMNS FROM session_catalog WHERE id IN ($binds)", slice.toTypedArray()).use { c ->
                while (c.moveToNext()) output.add(c.catalogSummary())
            }
        }
        return output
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
            ).use { c -> buildList { while (c.moveToNext()) add(c.catalogSummary()) } }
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
        pendingOnly: Boolean = false,
    ): List<SessionSummary> {
        if (clauses.isEmpty() || limit <= 0) return emptyList()
        val found = ArrayList<SessionSummary>(limit)
        val columnFilter = clauses.take(8).joinToString(" AND ") { term ->
            if (term.any { it in 'a'..'z' }) "instr(lower(title), ?) > 0" else "instr(title, ?) > 0"
        }
        val folded = clauses.any { clause -> clause.any { it in '!'..'~' } }
        val match = if (folded) "($columnFilter) OR title GLOB '*[！-～]*'" else columnFilter
        // This is a fallback for missing postings, not an ordered index lookup.
        // A sequential scan avoids one random table read per title on slow flash.
        val sql = if (pendingOnly) {
            // Drive lookups from the usually empty queue, even before SQLite has statistics.
            "SELECT $COLUMNS FROM ${SearchJournal.TABLE} p CROSS JOIN session_catalog c " +
                "WHERE c.id=p.session_id AND ($match) ORDER BY p.seq DESC"
        } else {
            "SELECT $COLUMNS FROM session_catalog NOT INDEXED WHERE $match ORDER BY rowid DESC"
        }
        db.rawQuery(sql, clauses.take(8).toTypedArray(), signal).use { c ->
            while (found.size < limit && c.moveToNext()) {
                signal.throwIfCanceled()
                if (c.getString(0) in excluded) continue
                if (SearchTokenizer.extractSnippet(c.getString(1), clauses) != null) found.add(c.catalogSummary())
            }
        }
        return found
    }

    companion object {
        const val PAGE_SIZE = 256
        private const val COLUMNS = "id, title, is_pinned, pinned_at, created_at, updated_at, auto_compact"

        val ORDER = Comparator<SessionSummary> { a, b ->
            val pinned = b.isPinned.compareTo(a.isPinned)
            if (pinned != 0) return@Comparator pinned
            if (a.isPinned) {
                val pinTime = (b.pinnedAt ?: b.updatedAt).compareTo(a.pinnedAt ?: a.updatedAt)
                if (pinTime != 0) return@Comparator pinTime
            }
            val time = b.updatedAt.compareTo(a.updatedAt)
            if (time != 0) time else b.id.compareTo(a.id)
        }
    }
}

internal fun Cursor.catalogSummary() = SessionSummary(
    id = getString(0), title = getString(1),
    isPinned = getInt(2) != 0, pinnedAt = if (isNull(3)) null else getLong(3),
    createdAt = getLong(4), updatedAt = getLong(5),
    autoCompact = if (isNull(6)) null else getInt(6) != 0,
)
