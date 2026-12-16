package com.rankchord.nuwa.nativeapp.data

import android.content.ContentValues
import android.database.sqlite.SQLiteDatabase
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode

/**
 * The role database has a separate WAL. Record a new binding with the first chat save and
 * replay it after a crash. This table carries IDs only. Deleting a session cancels its intent.
 * Calls are serialized on the session writer.
 */
internal object SessionBindingJournal {
    private const val TABLE = "pending_session_bindings"

    private fun exists(db: SQLiteDatabase): Boolean =
        db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", arrayOf(TABLE))
            .use { it.moveToFirst() }

    fun enqueue(db: SQLiteDatabase, binding: SessionCreationBinding) {
        check(db.inTransaction())
        db.execSQL("CREATE TABLE IF NOT EXISTS $TABLE (session_id TEXT PRIMARY KEY NOT NULL," +
            "mode TEXT NOT NULL, group_id TEXT, character_id TEXT, created_at INTEGER NOT NULL)")
        val values = ContentValues().apply {
            put("session_id", binding.sessionId)
            put("mode", binding.mode.key)
            put("group_id", binding.groupId)
            put("character_id", binding.characterId)
            put("created_at", binding.createdAt)
        }
        check(db.insertWithOnConflict(TABLE, null, values, SQLiteDatabase.CONFLICT_REPLACE) != -1L)
    }

    fun discard(db: SQLiteDatabase, ids: Collection<String>, all: Boolean) {
        check(db.inTransaction())
        if (!exists(db)) return
        if (all) db.delete(TABLE, null, null)
        else for (id in ids) db.delete(TABLE, "session_id = ?", arrayOf(id))
    }

    fun pending(chat: ChatDatabase): Map<String, SessionCreationBinding> {
        val db = chat.readableDatabase
        if (!exists(db)) return emptyMap()
        return buildMap {
            db.rawQuery(
                "SELECT b.session_id, b.mode, b.group_id, b.character_id, b.created_at FROM $TABLE b " +
                    "JOIN sessions s ON s.id = b.session_id", null,
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val id = cursor.getString(0)
                    val mode = SessionRoleMode.entries.single { it.key == cursor.getString(1) }
                    put(id, SessionCreationBinding(id, mode, cursor.getString(2), cursor.getString(3), cursor.getLong(4)))
                }
            }
        }
    }

    fun deliver(chat: ChatDatabase, studio: KnowledgeDatabase, binding: SessionCreationBinding) {
        studio.saveSessionBinding(binding)
        chat.writableDatabase.delete(TABLE, "session_id = ? AND created_at = ?",
            arrayOf(binding.sessionId, binding.createdAt.toString()))
    }

    fun recover(chat: ChatDatabase, studio: KnowledgeDatabase) {
        for (binding in pending(chat).values) deliver(chat, studio, binding)
    }
}
