package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction

/**
 * 模块职责：驻留于主聊天库（[ChatDatabase]）WAL 事务内的全文索引待同步变更队列（`pending_history_index`）与数据库配对身份（`history_identity`）。
 * 调用链与依赖：在 [ChatDatabase.onOpen] 中安装 SQLite 触发器，由 [ChatDatabase.commitSession] 读取票据，
 * 被 [HistoryIndexer] 消费并确认（[acknowledge]），同时供 [HistorySearch] 直接探查尚未入索引的最新会话。
 * 核心约束：
 * 1. `sessions` 表的每次 `INSERT` 或 `title`/`payload_json` 更新均由触发器自动删除旧票据并分配严格递增的新 `seq` 序号；`acknowledge(seqs)` 按精确 `seq` 删除，绝不会误删并发产生的新编辑票据。
 * 2. `history_identity` 生成的 128 位随机十六进制 UID 用于将主库与派生 [SearchIndexDatabase] 绑定，防止索引库被删重建后误继承旧完成标记。
 */
internal class SearchJournal(private val store: HistoryWriter) {
    /** 当前主历史数据库的唯一身份标识（16 字节随机 hex）。 */
    val identity: String
        get() = store.getReadableDatabase().compileStatement(
            "SELECT uid FROM history_identity WHERE singleton=1",
        ).use { it.simpleQueryForString() }

    /** 批量查询给定会话 [ids] 当前挂起的最新索引队列序号 `seq`。 */
    fun tickets(ids: Collection<String>): Map<String, Long> {
        val out = HashMap<String, Long>()
        for (batch in ids.asSequence().chunked(PAGE)) {
            val bindings = batch.joinToString(",") { "?" }
            store.getReadableDatabase().rawQuery(
                "SELECT session_id,seq FROM $TABLE WHERE session_id IN ($bindings)", batch.toTypedArray(),
            ).use { c -> while (c.moveToNext()) out[c.getString(0)] = c.getLong(1) }
        }
        return out
    }

    /** 判断是否存在任何待同步到全文索引库的会话变更。 */
    fun hasPending(): Boolean = store.getReadableDatabase().rawQuery(
        "SELECT 1 FROM $TABLE LIMIT 1", null,
    ).use { it.moveToFirst() }

    /** 判断待建索引积压队列是否超过 2,048 条（大批量恢复期间指导搜索降级为顺序扫描目录表）。 */
    fun hasBacklog(): Boolean = store.getReadableDatabase().rawQuery(
        "SELECT 1 FROM $TABLE LIMIT 1 OFFSET 2048", null,
    ).use { it.moveToFirst() }

    /** 按最新提交倒序返回最近 [limit] 个尚未建立 FTS 索引的会话 ID，供实时搜索直接核验原文。 */
    fun recent(limit: Int): List<String> = store.getReadableDatabase().rawQuery(
        "SELECT session_id FROM $TABLE ORDER BY seq DESC LIMIT ?", arrayOf(limit.toString()),
    ).use { cursor -> buildList { while (cursor.moveToNext()) add(cursor.getString(0)) } }

    /** 按递增序号 `seq > after` 分页拉取后台回填任务批次。 */
    fun page(after: Long): Map<String, Long> = store.getReadableDatabase().rawQuery(
        "SELECT session_id,seq FROM $TABLE WHERE seq > ? ORDER BY seq LIMIT $PAGE", arrayOf(after.toString()),
    ).use { c -> buildMap { while (c.moveToNext()) put(c.getString(0), c.getLong(1)) } }

    /** 为早于触发器机制创建的遗留会话补发索引票据（仅针对当前仍在 `sessions` 中存在的 ID）。 */
    fun enqueueMissing(ids: Collection<String>) {
        for (batch in ids.asSequence().chunked(PAGE)) {
            val bindings = batch.joinToString(",") { "?" }
            store.getWritableDatabase().execSQL(
                "INSERT OR IGNORE INTO $TABLE(session_id) SELECT id FROM sessions WHERE id IN ($bindings)",
                batch.toTypedArray(),
            )
        }
    }

    /** 按精确票据序号 [seqs] 确认已完成 FTS 建索引的条目；若期间同会话发生了更新，新序号不受影响。 */
    fun acknowledge(seqs: Collection<Long>) {
        for (batch in seqs.asSequence().chunked(PAGE)) {
            val bindings = batch.joinToString(",") { "?" }
            store.getWritableDatabase().execSQL("DELETE FROM $TABLE WHERE seq IN ($bindings)", batch.toTypedArray())
        }
    }

    companion object {
        const val TABLE = "pending_history_index"
        private const val PAGE = 256

        /** 在主数据库中幂等创建身份表、待索引队列表及增删改自动入队触发器。 */
        fun install(db: SQLiteDatabase) {
            db.transaction(exclusive = false) {
                db.execSQL(
                    "CREATE TABLE IF NOT EXISTS history_identity(" +
                        "singleton INTEGER PRIMARY KEY CHECK(singleton=1), uid TEXT NOT NULL)",
                )
                db.execSQL("INSERT OR IGNORE INTO history_identity VALUES(1, lower(hex(randomblob(16))))")
                db.execSQL(
                    "CREATE TABLE IF NOT EXISTS $TABLE(" +
                        "seq INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL UNIQUE)",
                )
                // SQLite propagates the outer conflict policy into a trigger. Explicitly
                // replace the old ticket for both ordinary UPDATE and INSERT OR REPLACE.
                for ((name, event) in listOf("insert" to "INSERT", "update" to "UPDATE OF title,payload_json")) {
                    db.execSQL(
                        "CREATE TRIGGER IF NOT EXISTS index_history_$name AFTER $event ON sessions BEGIN " +
                            "DELETE FROM $TABLE WHERE session_id=NEW.id; " +
                            "INSERT INTO $TABLE(session_id) VALUES(NEW.id); END",
                    )
                }
                db.execSQL(
                    "CREATE TRIGGER IF NOT EXISTS index_history_delete AFTER DELETE ON sessions BEGIN " +
                        "DELETE FROM $TABLE WHERE session_id=OLD.id; END",
                )
            }
        }
    }
}
