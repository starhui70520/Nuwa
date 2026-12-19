package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction

/**
 * 模块职责：聊天数据库（[ChatDatabase]）内部单行行数派生缓存（`history_row_counts`）与触发器维护组件。
 * 调用链与依赖：在 [ChatDatabase.onOpen] 中安装索引与触发器，被 [ChatDatabase.prepareCatalog]、[ChatDatabase.deletePages]
 * 与 [HistoryCatalog.count] 调用。
 * 核心约束：
 * 1. 严禁使用 SharedPreferences 缓存会话总数——计数必须与 `sessions` / `session_catalog` 处于同一 SQLite WAL 事务内，确保回滚与进程强杀后绝对一致。
 * 2. 面对 300k 级冷 B-tree，`COUNT(*)` 全表扫描耗时远高于单页读取；通过 `BEFORE INSERT` 触发器增量累加、`AFTER DELETE` 触发器惰性失效（受控批量删除可调用 [recordDelete] 直接回填精确差值）实现 O(1) 启动计数。
 */
internal data class CatalogCounts(val sessions: Int, val catalog: Int) {
    /** 在受控删除事务内按已知精确删除行数直接回写差值，避免下次启动触发冷表重数。 */
    fun recordDelete(db: SQLiteDatabase, bodies: Int, summaries: Int) {
        check(db.inTransaction())
        if (bodies > sessions || summaries > catalog) return
        db.execSQL(
            "INSERT OR REPLACE INTO $TABLE(singleton,sessions,catalog) VALUES(1,?,?)",
            arrayOf(sessions - bodies, catalog - summaries),
        )
    }

    companion object {
        private const val TABLE = "history_row_counts"
        private const val TOTALS = "(SELECT count(*) FROM sessions), (SELECT count(*) FROM session_catalog)"

        /** 安装排序索引、单例计数表以及新增自增/删除失效触发器（幂等可重入）。 */
        fun install(db: SQLiteDatabase) {
            // The old sort index also supports all four seeks, including legacy null pin times.
            // Do not build a second full index during upgrade.
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_catalog_sort ON session_catalog " +
                    "(is_pinned DESC, pinned_at DESC, updated_at DESC, id DESC)",
            )
            db.transaction(exclusive = false) {
                db.execSQL(
                    "CREATE TABLE IF NOT EXISTS $TABLE (" +
                        "singleton INTEGER PRIMARY KEY CHECK(singleton=1), sessions INTEGER NOT NULL, catalog INTEGER NOT NULL)",
                )
                db.execSQL(
                    "INSERT OR IGNORE INTO $TABLE SELECT 1, 0, 0 " +
                        "WHERE NOT EXISTS(SELECT 1 FROM sessions) AND NOT EXISTS(SELECT 1 FROM session_catalog)",
                )
                for ((table, column) in listOf("sessions" to "sessions", "session_catalog" to "catalog")) {
                    // REPLACE runs BEFORE INSERT while the old row is still present. On systems
                    // with recursive delete triggers it also invalidates the cache, which is safe.
                    db.execSQL(
                        "CREATE TRIGGER IF NOT EXISTS count_new_$table BEFORE INSERT ON $table " +
                            "WHEN NOT EXISTS (SELECT 1 FROM $table WHERE id=NEW.id) " +
                            "BEGIN UPDATE $TABLE SET $column=$column+1 WHERE singleton=1; END",
                    )
                    // A deletion can also be a legacy REPLACE. Recount lazily rather than
                    // interpreting a secondary delete as a change in the number of sessions.
                    db.execSQL(
                        "CREATE TRIGGER IF NOT EXISTS recount_$table AFTER DELETE ON $table " +
                            "BEGIN DELETE FROM $TABLE WHERE singleton=1; END",
                    )
                }
            }
        }

        /** 读取当前已缓存的单例计数行；若已被删除触发器清空则返回 `null`。 */
        fun cached(db: SQLiteDatabase): CatalogCounts? =
            db.rawQuery("SELECT sessions, catalog FROM $TABLE WHERE singleton=1", null).use {
                if (it.moveToFirst()) CatalogCounts(it.getInt(0), it.getInt(1)) else null
            }

        /** 读取精确行数：优先命中 O(1) 缓存，缓存未命中时在事务内执行一次双表 `COUNT(*)` 并回填缓存。 */
        fun read(db: SQLiteDatabase): CatalogCounts {
            if (db.isReadOnly) {
                return db.rawQuery("SELECT $TOTALS", null).use {
                    check(it.moveToFirst())
                    CatalogCounts(it.getInt(0), it.getInt(1))
                }
            }
            return cached(db) ?: db.transaction(exclusive = false) {
                db.execSQL("INSERT OR IGNORE INTO $TABLE SELECT 1, $TOTALS")
                checkNotNull(cached(db))
            }
        }
    }
}
