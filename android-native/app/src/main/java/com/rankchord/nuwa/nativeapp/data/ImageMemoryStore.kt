package com.rankchord.nuwa.nativeapp.data

import android.content.ContentValues
import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ImageMemoryRow
import com.rankchord.nuwa.nativeapp.model.ImageVisibility

/** Source identifiers are local. A provider file_id is disposable and is never a memory key. */
internal data class ImageKey(val session: String, val message: String, val file: String)
internal data class ImageNote(
    val key: ImageKey,
    val localName: String,
    val alias: String,
    val description: String,
    val visibility: ImageVisibility,
    val character: String?,
)

/**
 * Local overlay, not exported with a conversation. New photos need no duplicate index rows
 * until they acquire an alias, description, sharing permission or an explicit opt-out.
 * The sessions table remains the sole owner of the underlying bytes.
 */
internal class ImageMemoryStore(private val chats: ChatDatabase) {
    companion object {
        internal const val TABLE = "image_memory_notes"
        fun install(db: SQLiteDatabase) {
            db.execSQL(
                """CREATE TABLE IF NOT EXISTS $TABLE (
                    session_id TEXT NOT NULL, message_id TEXT NOT NULL, attachment_id TEXT NOT NULL,
                    local_name TEXT NOT NULL, owner TEXT NOT NULL, alias TEXT NOT NULL,
                    description TEXT NOT NULL, visibility TEXT NOT NULL, character_id TEXT,
                    active INTEGER NOT NULL, changed INTEGER NOT NULL,
                    PRIMARY KEY(session_id,message_id,attachment_id))""",
            )
            db.execSQL("CREATE INDEX IF NOT EXISTS image_memory_scope ON $TABLE(owner,visibility,character_id,active)")
        }

        /** Runs in the same transaction as a session rewrite. Branch switches hide, deletion forgets. */
        fun reconcile(db: SQLiteDatabase, session: ChatSession) {
            val saved = db.rawQuery(
                "SELECT message_id,attachment_id,local_name,active FROM $TABLE WHERE session_id=?",
                arrayOf(session.id),
            ).use { c ->
                if (!c.moveToFirst()) return
                buildList {
                    do {
                        add(Triple(c.getString(0) to c.getString(1), c.getString(2), c.getInt(3)==1))
                    } while (c.moveToNext())
                }
            }
            val sources = session.messages.asSequence().filter { it.role == "user" && it.files.isNotEmpty() }
                .associateBy { it.id }
            val visible = session.visibleMessages().mapTo(hashSetOf()) { it.id }
            for ((ids, localName, active) in saved) {
                val (messageId, fileId) = ids
                val file = sources[messageId]?.files?.firstOrNull {
                    it.isImage && it.id == fileId && it.localFileName.orEmpty() == localName
                }
                val args = arrayOf(session.id, messageId, fileId)
                if (file == null) {
                    db.delete(TABLE, KEY, args)
                    continue
                }
                val next = messageId in visible && !file.excludeFromMemory
                if (active != next) db.update(TABLE, ContentValues().apply { put("active", if (next) 1 else 0) }, KEY, args)
            }
        }

        private const val KEY = "session_id=? AND message_id=? AND attachment_id=?"
    }

    fun notes(session: String, owner: String, character: String?): List<ImageNote> {
        val args = arrayOf(session, owner, owner, character.orEmpty())
        return chats.readableDatabase.rawQuery(
            """SELECT session_id,message_id,attachment_id,local_name,alias,description,visibility,character_id
               FROM $TABLE WHERE (session_id=? AND (owner=? OR visibility='OFF'))
               OR (owner=? AND owner<>'' AND active=1 AND
                   (visibility='USER' OR (visibility='CHARACTER' AND character_id=? AND character_id<>'')))
               ORDER BY changed DESC""", args,
        ).use { c ->
            buildList {
                while (c.moveToNext()) {
                    val visibility = ImageVisibility.entries.find { it.name == c.getString(6) } ?: continue
                    add(ImageNote(ImageKey(c.getString(0),c.getString(1),c.getString(2)), c.getString(3),
                        c.getString(4), c.getString(5), visibility, c.getString(7)))
                }
            }
        }
    }

    /** An asynchronous description must never resurrect a deleted, disabled or replaced image. */
    fun save(
        row: ImageMemoryRow,
        owner: String,
        character: String?,
        alias: String,
        visibility: ImageVisibility,
        generated: String? = null,
    ): Boolean {
        if (owner.isBlank()) return false
        val db = chats.writableDatabase
        return db.transaction(exclusive = false) {
            val source = chats.loadSession(row.sessionId)?.visibleMessages()
                ?.firstOrNull { it.id == row.messageId && it.role == "user" }
                ?.files?.firstOrNull { it.id == row.file.id && it.isImage && !it.excludeFromMemory }
                ?: return@transaction false
            if (source.localFileName != row.file.localFileName) return@transaction false
            val args = arrayOf(row.sessionId,row.messageId,source.id)
            val existing = db.rawQuery(
                "SELECT owner,alias,description,visibility,character_id,local_name FROM $TABLE WHERE $KEY", args,
            ).use { c ->
                if (c.moveToFirst()) List(6) { c.getString(it).orEmpty() } else null
            }
            val prior = existing?.takeIf { it[0] == owner && it[5] == source.localFileName.orEmpty() }
            if (generated != null && (existing != prior || prior?.get(3) == "OFF" || generated.isBlank())) {
                return@transaction false
            }
            val mode = if (generated != null) prior?.get(3)?.let { ImageVisibility.valueOf(it) }
                ?: ImageVisibility.SESSION else visibility
            val label = if (mode == ImageVisibility.OFF) "" else if (generated != null) prior?.get(1).orEmpty()
                else alias.lineSequence().firstOrNull().orEmpty().trim().take(64)
            val target = if (generated != null) prior?.get(4) else character
            if (mode == ImageVisibility.CHARACTER && target.isNullOrBlank()) return@transaction false
            if ((mode == ImageVisibility.CHARACTER || mode == ImageVisibility.USER) && label.isBlank()) {
                return@transaction false
            }
            if (row.external && (prior == null || mode !in setOf(ImageVisibility.SESSION, ImageVisibility.OFF))) {
                return@transaction false
            }
            val text = if (mode == ImageVisibility.OFF) "" else (generated ?: prior?.get(2).orEmpty()).take(1200)
            val values = ContentValues().apply {
                put("session_id",row.sessionId)
                put("message_id",row.messageId)
                put("attachment_id",source.id)
                put("local_name",source.localFileName.orEmpty())
                put("owner",owner)
                put("visibility",mode.name)
                put("alias",label)
                put("description",text)
                put("character_id",target.takeIf { mode == ImageVisibility.CHARACTER })
                put("active",1)
                put("changed",System.currentTimeMillis())
            }
            db.insertWithOnConflict(TABLE, null, values, SQLiteDatabase.CONFLICT_REPLACE) != -1L
        }
    }
}
