package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import androidx.core.database.sqlite.transaction

/**
 * The queue lives in the primary WAL. A crash between the chat commit and the FTS commit
 * leaves a ticket to replay. Acknowledgements never remove a newer edit to the same ID.
 */
internal class SearchJournal(private val store: HistoryWriter) {
    val identity: String
        get() = store.getReadableDatabase().compileStatement(
            "SELECT uid FROM history_identity WHERE singleton=1",
        ).use { it.simpleQueryForString() }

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

    fun hasPending(): Boolean = store.getReadableDatabase().rawQuery(
        "SELECT 1 FROM $TABLE LIMIT 1", null,
    ).use { it.moveToFirst() }

    /** For a large restore the sequential catalog scan beats one random fetch per queued ID. */
    fun hasBacklog(): Boolean = store.getReadableDatabase().rawQuery(
        "SELECT 1 FROM $TABLE LIMIT 1 OFFSET 2048", null,
    ).use { it.moveToFirst() }

    /** Newest first. A search must never deserialize an entire import backlog. */
    fun recent(limit: Int): List<String> = store.getReadableDatabase().rawQuery(
        "SELECT session_id FROM $TABLE ORDER BY seq DESC LIMIT ?", arrayOf(limit.toString()),
    ).use { cursor -> buildList { while (cursor.moveToNext()) add(cursor.getString(0)) } }

    fun page(after: Long): Map<String, Long> = store.getReadableDatabase().rawQuery(
        "SELECT session_id,seq FROM $TABLE WHERE seq > ? ORDER BY seq LIMIT $PAGE", arrayOf(after.toString()),
    ).use { c -> buildMap { while (c.moveToNext()) put(c.getString(0), c.getLong(1)) } }

    /** Legacy rows predate the triggers. Never re-create work for a deleted ID. */
    fun enqueueMissing(ids: Collection<String>) {
        for (batch in ids.asSequence().chunked(PAGE)) {
            val bindings = batch.joinToString(",") { "?" }
            store.getWritableDatabase().execSQL(
                "INSERT OR IGNORE INTO $TABLE(session_id) SELECT id FROM sessions WHERE id IN ($bindings)",
                batch.toTypedArray(),
            )
        }
    }

    fun acknowledge(seqs: Collection<Long>) {
        for (batch in seqs.asSequence().chunked(PAGE)) {
            val bindings = batch.joinToString(",") { "?" }
            store.getWritableDatabase().execSQL("DELETE FROM $TABLE WHERE seq IN ($bindings)", batch.toTypedArray())
        }
    }

    companion object {
        const val TABLE = "pending_history_index"
        private const val PAGE = 256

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
