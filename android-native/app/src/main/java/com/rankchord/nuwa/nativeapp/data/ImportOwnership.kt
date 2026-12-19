package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase

/**
 * 模块职责：历史归档导入期间的跨库孤儿角色绑定隔离守卫，防止新导入的普通会话因 UUID 碰撞而错误继承旧崩溃残留的角色卡/项目身份。
 * 调用链与依赖：由 [HistoryImportWriter.write] 在主库导入事务内针对每批新增会话 ID 调用 [reserve]，读写 [ChatDatabase] 并只读探测 [KnowledgeDatabase]。
 * 核心约束：
 * 1. 严禁在主库导入事务尚未提交前直接改写第二个 WAL 数据库（[KnowledgeDatabase]），否则导入回滚会破坏第二个库的状态。
 * 2. 仅将精确发生碰撞的孤儿 `session_id` 记入主库自身的 [HistoryCleanup] 待清理日志，随主库导入事务原子提交后再异步清理工坊库。
 */
internal class ImportOwnership(private val chat: ChatDatabase, private val studio: KnowledgeDatabase) {
    private val checkStudio by lazy {
        studio.readableDatabase.rawQuery(
            "SELECT EXISTS(SELECT 1 FROM session_creation_bindings) OR EXISTS(SELECT 1 FROM message_character_calls)",
            null,
        ).use { it.moveToFirst() && it.getInt(0) != 0 }
    }
    private val checkStaged by lazy { hasRows(chat.readableDatabase, SessionBindingJournal.TABLE) }

    /** 在主库当前事务内清除 [newIds] 的暂存绑定日志，并将工坊库中同 ID 的残留孤儿绑定登记到 [HistoryCleanup]。 */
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
