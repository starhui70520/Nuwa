package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction

/**
 * A derived size cache, stored inside the chat database. Counting two large, cold B-trees can
 * take longer than fetching a whole page. Never use a preferences value for this purpose:
 * rollbacks, upgrades and process death must leave the value consistent with the same rows.
 */
internal data class CatalogCounts(val sessions: Int, val catalog: Int) {
    /** A controlled delete knows the exact row deltas. Preserve its warm counts across restarts. */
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

        fun cached(db: SQLiteDatabase): CatalogCounts? =
            db.rawQuery("SELECT sessions, catalog FROM $TABLE WHERE singleton=1", null).use {
                if (it.moveToFirst()) CatalogCounts(it.getInt(0), it.getInt(1)) else null
            }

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
