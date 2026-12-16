package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase

/**
 * A legacy crash can leave a role or call with no matching chat. A genuinely new
 * import reusing that UUID must never inherit it. Existing chats keep their roles.
 * Journal only exact collisions inside the import transaction, before publishing
 * the first page. Never write the second WAL until the import has committed.
 */
internal class ImportOwnership(private val chat: ChatDatabase, private val studio: KnowledgeDatabase) {
    private val checkStudio by lazy {
        studio.readableDatabase.rawQuery(
            "SELECT EXISTS(SELECT 1 FROM session_creation_bindings) OR EXISTS(SELECT 1 FROM message_character_calls)",
            null,
        ).use { it.moveToFirst() && it.getInt(0) != 0 }
    }
    private val checkStaged by lazy { hasRows(chat.readableDatabase, SessionBindingJournal.TABLE) }

    fun reserve(newIds: Set<String>) {
        if (newIds.isEmpty()) return
        val db = chat.writableDatabase
        check(db.inTransaction())
        for (ids in newIds.asSequence().chunked(400)) {
            val marks = ids.joinToString(",") { "?" }
            if (checkStaged) db.delete(SessionBindingJournal.TABLE, "session_id IN ($marks)", ids.toTypedArray())
            if (!checkStudio) continue
            val sql = "SELECT session_id FROM session_creation_bindings WHERE session_id IN ($marks) " +
                "UNION SELECT session_id FROM message_character_calls WHERE session_id IN ($marks)"
            studio.readableDatabase.rawQuery(sql, (ids + ids).toTypedArray()).use { rows ->
                val orphaned = buildList { while (rows.moveToNext()) add(rows.getString(0)) }
                if (orphaned.isNotEmpty()) HistoryCleanup.enqueue(db, orphaned)
            }
        }
    }

    private fun hasRows(db: SQLiteDatabase, table: String): Boolean =
        db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(table))
            .use { it.moveToFirst() } && db.rawQuery("SELECT 1 FROM $table LIMIT 1", null).use { it.moveToFirst() }
}
