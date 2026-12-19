package com.rankchord.nuwa.nativeapp.data

import android.content.ContentValues
import android.database.sqlite.SQLiteDatabase
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode

/**
 * 模块职责：跨双 WAL 数据库（[ChatDatabase] 与 [KnowledgeDatabase]）的新建会话创作角色绑定预写日志（`pending_session_bindings`）。
 * 调用链与依赖：在首轮对话落盘事务中由 [ChatDatabase.commitSession] 调用 [enqueue]，随后由 [HistoryStorage] 调用 [deliver] 投递至 [KnowledgeDatabase]，崩溃重启后由 [recover] 重放。
 * 核心约束：
 * 1. 所有写操作必须在单线程会话写入器（Session Writer）上串行执行；`enqueue` 与 `discard` 调用前必须已开启主库 SQLite 事务。
 * 2. 若在投递至工坊库前进程崩溃，[StudioHistory] 仍可通过该日志与 `sessions` 内连接读到权威绑定状态；若会话在投递前被删除，删除事务同步抹除该绑定意图。
 */
internal object SessionBindingJournal {
    internal const val TABLE = "pending_session_bindings"

    /** 在当前主库事务中持久化待投递的会话角色绑定意图。 */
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

    /** 在删除会话或清空全库的主库事务内撤销尚未投递的绑定意图。 */
    fun discard(db: SQLiteDatabase, ids: Collection<String>, all: Boolean) {
        check(db.inTransaction())
        if (!db.hasHistoryTable(TABLE)) return
        if (all) db.delete(TABLE, null, null)
        else for (id in ids) db.delete(TABLE, "session_id = ?", arrayOf(id))
    }

    /** 查询当前仍存活于 `sessions` 主表中但尚未确认投递到工坊库的待决绑定映射。 */
    fun pending(chat: HistoryReader, requested: Set<String>? = null): Map<String, SessionCreationBinding> {
        val db = chat.getReadableDatabase()
        if (requested?.isEmpty() == true || !db.hasHistoryTable(TABLE)) return emptyMap()
        if (requested != null && requested.size > 400) {
            return buildMap { requested.chunked(400).forEach { putAll(pending(chat, it.toSet())) } }
        }
        val filter = if (requested == null) "" else " WHERE b.session_id IN (${requested.joinToString(",") { "?" }})"
        return buildMap {
            db.rawQuery(
                "SELECT b.session_id, b.mode, b.group_id, b.character_id, b.created_at FROM $TABLE b " +
                    "JOIN sessions s ON s.id = b.session_id$filter", requested?.toTypedArray(),
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val id = cursor.getString(0)
                    val mode = SessionRoleMode.entries.single { it.key == cursor.getString(1) }
                    put(id, SessionCreationBinding(id, mode, cursor.getString(2), cursor.getString(3), cursor.getLong(4)))
                }
            }
        }
    }

    /** 将单条绑定写入 [KnowledgeDatabase] 并在主库按 `(session_id, created_at)` 核销对应日志行。 */
    fun deliver(chat: HistoryWriter, studio: KnowledgeDatabase, binding: SessionCreationBinding) {
        studio.saveSessionBinding(binding)
        chat.getWritableDatabase().delete(TABLE, "session_id = ? AND created_at = ?",
            arrayOf(binding.sessionId, binding.createdAt.toString()))
    }

    /** 启动或同步前重放所有因上次崩溃滞留的会话绑定日志。 */
    fun recover(chat: HistoryWriter, studio: KnowledgeDatabase) {
        for (binding in pending(chat).values) deliver(chat, studio, binding)
    }
}
