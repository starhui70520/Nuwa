package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDoneException

/**
 * Borrow the current handle from the history helper for each operation. Closing or
 * reopening it belongs to the owner. A transaction passes its handle to SQL helpers.
 */
internal interface HistoryReader {
    fun getReadableDatabase(): SQLiteDatabase
}

internal interface HistoryWriter : HistoryReader {
    fun getWritableDatabase(): SQLiteDatabase
}

/** Older histories may not have created the binding or cleanup journal yet. */
internal fun SQLiteDatabase.hasHistoryTable(name: String): Boolean =
    rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(name))
        .use { it.moveToFirst() }

/**
 * Read one committed revision in one SQL statement. Separate substr queries can
 * splice successive WAL snapshots when an edit or streaming save interleaves.
 * A scalar query returns the string directly without a CursorWindow row limit.
 */
internal fun SQLiteDatabase.readSessionPayload(id: String, maxChars: Int? = null): String? {
    // A pending-search probe requests one bounded prefix with a sentinel. Never
    // decode a truncated record, and never concatenate pieces across snapshots.
    val sql = if (maxChars == null) "SELECT payload_json FROM sessions WHERE id = ?"
        else "SELECT substr(payload_json, 1, ?) FROM sessions WHERE id = ?"
    return compileStatement(sql).use { statement ->
        if (maxChars == null) {
            statement.bindString(1, id)
        } else {
            statement.bindLong(1, maxChars + 1L)
            statement.bindString(2, id)
        }
        try {
            statement.simpleQueryForString()?.takeIf {
                it.isNotEmpty() && (maxChars == null || it.length <= maxChars)
            }
        } catch (_: SQLiteDoneException) {
            null // Missing row. Preserve actual I/O and database errors for the caller.
        }
    }
}

internal const val CLEANUP_PAGE_SIZE = 384

/** All callers supply fixed SQL with a WHERE clause and one indexed, non-null text key. */
internal fun SQLiteDatabase.cleanupPages(
    select: String, key: String, args: List<String> = emptyList(),
): Sequence<List<String>> = sequence {
    var after: String? = null
    while (true) {
        val last = after
        val seek = if (last == null) "" else " AND $key > ?"
        val bindings = if (last == null) args else args + last
        val page = rawQuery("$select$seek ORDER BY $key LIMIT $CLEANUP_PAGE_SIZE", bindings.toTypedArray()).use { c ->
            buildList { while (c.moveToNext()) add(c.getString(0)) }
        }
        if (page.isEmpty()) break
        yield(page)
        if (page.size < CLEANUP_PAGE_SIZE) break
        after = page.last()
    }
}

internal fun SQLiteDatabase.existingChatIds(ids: List<String>): Set<String> {
    if (ids.isEmpty()) return emptySet()
    val placeholders = ids.joinToString(",") { "?" }
    return rawQuery("SELECT id FROM sessions WHERE id IN ($placeholders)", ids.toTypedArray()).use { c ->
        buildSet { while (c.moveToNext()) add(c.getString(0)) }
    }
}
