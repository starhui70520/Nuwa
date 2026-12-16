package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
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
        private const val TABLE = "pending_history_cleanup"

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
            val cleanup = pending(chat) ?: return
            cleanup.apply(
                deleteBindings = { ids ->
                    knowledge.writeTransaction {
                        deleteSessionBindings(ids)
                        cleanup.characters.forEach(::deleteCharacter)
                    }
                },
                deleteFiles = store::clearFiles,
                updateIndex = { ids, all -> if (all) index.clearAll() else index.markSessionsDeleted(ids) },
                acknowledge = { chat.writableDatabase.delete(TABLE, null, null) },
            )
        }
    }
}
