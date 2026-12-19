package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.AttachmentStore

/**
 * 模块职责：跨独立 SQLite WAL 数据库（主聊天库、工坊知识库、全文索引库）与本地附件文件仓的崩溃安全级联删除日志（`pending_history_cleanup`）。
 * 调用链与依赖：在 [ChatDatabase] 删除会话/角色历史/清空全库的同一主库事务中调用 [enqueue] 记录清理意图；
 * 在启动恢复、导入前及删除提交后由 [recover] 跨库幂等重放，同步清理 [KnowledgeDatabase]、[SearchIndexDatabase] 与 [AttachmentStore]。
 * 核心约束：
 * 1. 由于三大 SQLite 库拥有各自独立的 WAL 文件，无法跨文件原子提交；所有外部副作用必须先随主库删除在同一事务中写入 `pending_history_cleanup`，全部外部库与文件核销成功后再删除日志行。
 * 2. 所有清理步骤必须严格幂等——重放 `clearAll` 日志时须核对主库此后是否又新写入/重导入了同 ID 会话（通过 `ids - db.existingChatIds(ids)` 保护新记录不被误删）。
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

        internal fun hidesSession(chat: HistoryReader, sessionId: String): Boolean {
            val db = chat.getReadableDatabase()
            return db.hasHistoryTable(TABLE) && db.rawQuery(
                "SELECT 1 FROM $TABLE WHERE kind='session' AND target=?", arrayOf(sessionId),
            ).use { it.moveToFirst() }
        }

        internal fun pendingCharacters(chat: HistoryReader): Set<String> {
            val db = chat.getReadableDatabase()
            if (!db.hasHistoryTable(TABLE)) return emptySet()
            return db.rawQuery("SELECT target FROM $TABLE WHERE kind='character'", null).use { cursor ->
                buildSet { while (cursor.moveToNext()) add(cursor.getString(0)) }
            }
        }

        /** Filter a bounded set without decoding the full attachment cleanup backlog. */
        internal fun filterBindings(
            chat: HistoryReader,
            bindings: Map<String, SessionCreationBinding>,
        ): Map<String, SessionCreationBinding> {
            if (bindings.isEmpty()) return bindings
            val db = chat.getReadableDatabase()
            if (!db.hasHistoryTable(TABLE) ||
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

        /** 在当前主库写事务内登记待跨库级联清理的会话 ID、附件文件名、角色 ID 或全文索引重置意图。 */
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
        fun pending(chat: HistoryReader): HistoryCleanup? {
            val db = chat.getReadableDatabase()
            if (!db.hasHistoryTable(TABLE)) return null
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

        /** 在单线程会话写入器上幂等重放所有未决的跨库角色绑定清理、退役附件回收与 FTS 墓碑标记，完成后清空日志表。 */
        fun recover(chat: HistoryWriter, knowledge: KnowledgeDatabase, store: AttachmentStore, index: SearchIndexDatabase) {
            val reader = chat.getReadableDatabase()
            if (!reader.hasHistoryTable(TABLE) ||
                !reader.rawQuery("SELECT 1 FROM $TABLE LIMIT 1", null).use { it.moveToFirst() }
            ) return
            // Keep the acknowledged set stable across pages. A failed step leaves every intent
            // available for idempotent replay, including journals created by older app versions.
            val db = chat.getWritableDatabase()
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
