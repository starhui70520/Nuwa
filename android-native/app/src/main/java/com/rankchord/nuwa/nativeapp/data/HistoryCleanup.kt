package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.AttachmentStore

/**
 * The chat, character and search databases are independent WAL files. Persist cleanup
 * intent in the same transaction as deletion. Retry exact targets only, even after restart.
 * All operations run on the session writer, including recovery before an archive merge.
 */
internal data class HistoryCleanup(
    val sessions: Set<String>,
    val attachments: Set<String>,
    val resetIndex: Boolean,
    val characters: Set<String> = emptySet(),
) {
    fun apply(
        deleteBindings: (Set<String>) -> Unit,
        deleteFiles: (Set<String>) -> Unit,
        updateIndex: (Set<String>, Boolean) -> Unit,
        acknowledge: () -> Unit,
    ) {
        if (sessions.isNotEmpty() || characters.isNotEmpty()) deleteBindings(sessions)
        if (attachments.isNotEmpty()) deleteFiles(attachments)
        if (sessions.isNotEmpty() || resetIndex) updateIndex(sessions, resetIndex)
        acknowledge()
    }

    companion object {
        internal const val TABLE = "pending_history_cleanup"

        internal fun hidesSession(chat: ChatDatabase, sessionId: String): Boolean {
            val db = chat.readableDatabase
            return db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(TABLE))
                .use { it.moveToFirst() } && db.rawQuery(
                "SELECT 1 FROM $TABLE WHERE kind='session' AND target=?", arrayOf(sessionId),
            ).use { it.moveToFirst() }
        }

        internal fun pendingCharacters(chat: ChatDatabase): Set<String> {
            val db = chat.readableDatabase
            if (!db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(TABLE))
                    .use { it.moveToFirst() }) return emptySet()
            return db.rawQuery("SELECT target FROM $TABLE WHERE kind='character'", null).use { cursor ->
                buildSet { while (cursor.moveToNext()) add(cursor.getString(0)) }
            }
        }

        /** Filter a bounded set without decoding the full attachment cleanup backlog. */
        internal fun filterBindings(
            chat: ChatDatabase,
            bindings: Map<String, SessionCreationBinding>,
        ): Map<String, SessionCreationBinding> {
            if (bindings.isEmpty()) return bindings
            val db = chat.readableDatabase
            if (!db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(TABLE))
                    .use { it.moveToFirst() } ||
                !db.rawQuery("SELECT 1 FROM $TABLE LIMIT 1", null).use { it.moveToFirst() }
            ) return bindings
            val keep = bindings.toMutableMap()
            val characters = bindings.values.mapNotNull { it.characterId }.toSet()
            for ((kind, keys) in listOf("session" to bindings.keys, "character" to characters)) {
                for (ids in keys.asSequence().chunked(400)) {
                    val args = ids.joinToString(",") { "?" }
                    db.rawQuery("SELECT target FROM $TABLE WHERE kind=? AND target IN ($args)",
                        (listOf(kind) + ids).toTypedArray()).use { c ->
                        while (c.moveToNext()) {
                            val id = c.getString(0)
                            if (kind == "session") keep.remove(id)
                            else keep.entries.removeAll {
                                it.value.mode == SessionRoleMode.CHARACTER_CHAT && it.value.characterId == id
                            }
                        }
                    }
                }
            }
            return keep
        }

        fun enqueue(
            db: SQLiteDatabase, ids: Collection<String>, files: Collection<String> = emptyList(),
            clear: Boolean = false, characterId: String? = null, includeAllChatIds: Boolean = false,
        ) {
            check(db.inTransaction())
            db.execSQL("CREATE TABLE IF NOT EXISTS $TABLE (kind TEXT NOT NULL, target TEXT NOT NULL, PRIMARY KEY(kind,target))")
            if (clear) {
                // Studio IDs already include bindings and character calls. Avoid creating
                // hundreds of thousands of redundant tasks for ordinary chats.
                if (includeAllChatIds) db.execSQL("INSERT OR IGNORE INTO $TABLE SELECT 'session',id FROM sessions")
                db.execSQL("INSERT OR IGNORE INTO $TABLE VALUES('index','reset')")
            }
            db.compileStatement("INSERT OR IGNORE INTO $TABLE(kind,target) VALUES(?,?)").use { insert ->
                for ((kind, targets) in listOf("session" to ids, "file" to files, "character" to listOfNotNull(characterId))) {
                    insert.bindString(1, kind)
                    for (target in targets) {
                        insert.bindString(2, target)
                        insert.execute()
                    }
                }
            }
        }

        /** The outer enqueue already created the journal in this transaction. */
        internal fun enqueueSessionPage(db: SQLiteDatabase, ids: List<String>) {
            check(db.inTransaction() && ids.size in 1..CLEANUP_PAGE_SIZE)
            val values = ids.joinToString(",") { "('session',?)" }
            db.execSQL("INSERT OR IGNORE INTO $TABLE(kind,target) VALUES $values", ids.toTypedArray())
        }

        /** Explicit small snapshots for diagnostics. Production recovery always streams from the WAL. */
        fun pending(chat: ChatDatabase): HistoryCleanup? {
            val db = chat.readableDatabase
            if (!db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(TABLE))
                    .use { it.moveToFirst() }) return null
            val sessions = mutableSetOf<String>()
            val files = mutableSetOf<String>()
            val characters = mutableSetOf<String>()
            var reset = false
            db.rawQuery("SELECT kind,target FROM $TABLE", null).use { cursor ->
                if (cursor.count == 0) return null
                while (cursor.moveToNext()) {
                    when (cursor.getString(0)) {
                        "session" -> sessions.add(cursor.getString(1))
                        "file" -> files.add(cursor.getString(1))
                        "index" -> reset = true
                        "character" -> characters.add(cursor.getString(1))
                        else -> error("未知的历史清理记录")
                    }
                }
            }
            return HistoryCleanup(sessions, files, reset, characters)
        }

        fun recover(chat: ChatDatabase, knowledge: KnowledgeDatabase, store: AttachmentStore, index: SearchIndexDatabase) {
            val reader = chat.readableDatabase
            if (!reader.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(TABLE))
                    .use { it.moveToFirst() } ||
                !reader.rawQuery("SELECT 1 FROM $TABLE LIMIT 1", null).use { it.moveToFirst() }
            ) return
            // Keep the acknowledged set stable across pages. A failed step leaves every intent
            // available for idempotent replay, including journals created by older app versions.
            val db = chat.writableDatabase
            db.transaction(exclusive = false) {
                val kinds = db.rawQuery("SELECT DISTINCT kind FROM $TABLE", null).use { c ->
                    buildSet {
                        while (c.moveToNext()) {
                            val kind = c.getString(0)
                            check(kind == "session" || kind == "file" || kind == "character" || kind == "index") {
                                "未知的历史清理记录"
                            }
                            add(kind)
                        }
                    }
                }
                fun pages(kind: String) = db.cleanupPages("SELECT target FROM $TABLE WHERE kind=?", "target", listOf(kind))
                if ("session" in kinds || "character" in kinds) {
                    knowledge.writeTransaction {
                        pages("session").forEach { deleteSessionBindings(it) }
                        pages("character").forEach { ids -> ids.forEach(::deleteCharacter) }
                    }
                }
                if ("file" in kinds) pages("file").forEach { HistoryMediaIndex.clearRetired(db, store, it.toSet()) }
                if ("index" in kinds) {
                    if (!db.rawQuery("SELECT 1 FROM sessions LIMIT 1", null).use { it.moveToFirst() }) {
                        index.clearAll()
                    } else {
                        // Recovery can follow a successful new save. Keep its postings and tickets.
                        index.fenceImportWriters()
                        val indexed = index.readableDatabase.cleanupPages(
                            "SELECT session_id FROM indexed_sessions WHERE session_id IS NOT NULL", "session_id",
                        )
                        for (ids in indexed) index.markSessionsDeleted(ids - db.existingChatIds(ids))
                    }
                } else if ("session" in kinds) {
                    for (ids in pages("session")) index.markSessionsDeleted(ids - db.existingChatIds(ids))
                }
                db.delete(TABLE, null, null)
            }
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
