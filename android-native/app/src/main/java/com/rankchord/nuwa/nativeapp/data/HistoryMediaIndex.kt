package com.rankchord.nuwa.nativeapp.data

import android.database.sqlite.SQLiteDatabase
import android.util.JsonReader
import android.util.JsonToken
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import java.io.StringReader

/**
 * 模块职责：会话本地附件文件的反向引用索引（`media_refs`）与延迟垃圾回收队列表（`media_retired`）。
 * 调用链与依赖：在 [ChatDatabase.onOpen] 中安装表结构与触发器，在会话落盘事务内调用 [recorded] 实时登记引用，
 * 并由 [HistoryMediaMaintenance] 在空闲期分步驱动 [advance] 回填与 [collectPage] 物理文件删除。
 * 核心约束：
 * 1. 引用计数必须覆盖会话 JSON 中的**全部分支消息**（含未激活历史分支），使用流式 `JsonReader` 遍历整棵 JSON 树（最大深度 64）提取所有 `localFileName`，防止删掉隐藏分支仍在引用的附件。
 * 2. 只要 `media_backfill` 尚未扫完或 `media_refs` 中仍存在 `file_name=''` 的未解析旧会话哨兵，`ready()` 即为 `false`，此时严禁物理删除任何磁盘附件（`Step.BLOCKED`）。
 */
internal class HistoryMediaIndex(private val chat: HistoryWriter) {
    /** 渐进式媒体索引回填或退役文件回收的单步推进状态。 */
    enum class Step { MORE, READY, BLOCKED }

    /** 在单线程历史写入器上推进一页旧会话扫描或解析一条未决会话的附件引用，每步独立短事务以避免阻塞正常聊天落盘。 */
    fun advance(): Step {
        val db = chat.getWritableDatabase()
        return db.transaction(exclusive = false) {
            val cursor = db.rawQuery("SELECT last_id FROM media_backfill WHERE singleton=1", null).use {
                if (!it.moveToFirst()) return@use null
                if (it.isNull(0)) emptyArray<String>() else arrayOf(it.getString(0))
            }
            if (cursor != null) {
                val where = if (cursor.isEmpty()) "" else "WHERE id > ?"
                val page = db.rawQuery(
                    "SELECT id, $HAS_NAME FROM sessions $where ORDER BY id LIMIT 96", cursor,
                ).use { rows ->
                    buildList { while (rows.moveToNext()) add(rows.getString(0) to (rows.getInt(1) != 0)) }
                }
                for ((id, hasName) in page) {
                    if (hasName) db.execSQL(
                        "INSERT OR IGNORE INTO media_refs(session_id,file_name) VALUES(?,'')", arrayOf(id),
                    )
                }
                if (page.size < 96) db.delete("media_backfill", null, null)
                else db.execSQL("UPDATE media_backfill SET last_id=?", arrayOf(page.last().first))
                return@transaction Step.MORE
            }
            val id = db.rawQuery("SELECT session_id FROM media_refs WHERE file_name='' LIMIT 1", null)
                .use { if (it.moveToFirst()) it.getString(0) else null } ?: return@transaction Step.READY
            val body = db.readSessionPayload(id) ?: return@transaction Step.BLOCKED
            // Never infer a negative from a partial decode. Do not parse user text as JSON.
            val files = try {
                readReferences(body)
            } catch (_: java.io.IOException) {
                return@transaction Step.BLOCKED
            } catch (_: IllegalArgumentException) {
                return@transaction Step.BLOCKED
            } catch (_: IllegalStateException) {
                return@transaction Step.BLOCKED
            }
            db.delete("media_refs", "session_id=?", arrayOf(id))
            add(db, id, files)
            Step.MORE
        }
    }

    /** 将候选孤儿文件名登记到 `media_retired` 待回收队列表。 */
    fun retire(names: Collection<String>) {
        if (names.isEmpty()) return
        val db = chat.getWritableDatabase()
        db.transaction(exclusive = false) { enqueue(db, names) }
    }

    /**
     * 在反向索引已完全就绪且写入器空闲的前提下，回收最多 64 个既不在 `media_refs` 被引用、也不在内存草稿 [pinned] 保护集中的托管附件文件。
     */
    fun collectPage(store: AttachmentStore, pinned: Set<String>, idle: () -> Boolean): Step {
        val db = chat.getWritableDatabase()
        return db.transaction(exclusive = false) {
            if (!ready(db) || !idle()) return@transaction Step.BLOCKED
            val page = db.rawQuery("SELECT file_name FROM media_retired ORDER BY file_name LIMIT 64", null)
                .use { rows -> buildSet { while (rows.moveToNext()) add(rows.getString(0)) } }
            if (page.isEmpty()) return@transaction Step.READY
            val unused = unreferenced(db, page - pinned).filterTo(hashSetOf(), store::isManagedAttachment)
            if (!idle()) return@transaction Step.BLOCKED
            if (unused.isNotEmpty()) store.clearFiles(unused)
            for (name in page) db.delete("media_retired", "file_name=?", arrayOf(name))
            Step.MORE
        }
    }

    fun hasTickets(): Boolean = chat.getReadableDatabase().rawQuery("SELECT 1 FROM media_retired LIMIT 1", null)
        .use { it.moveToFirst() }

    companion object {
        // A JSON escape in a property name can come from legacy or recovery writers.
        private const val HAS_NAME = "(instr(payload_json,'localFileName')>0 OR instr(payload_json,'\\u')>0)"

        /** 安装 `media_refs`、`media_retired`、`media_backfill` 表及 `sessions` 增删改自动登记退役触发器。 */
        fun install(db: SQLiteDatabase) {
            db.transaction(exclusive = false) {
                val fresh = !db.rawQuery(
                    "SELECT 1 FROM sqlite_master WHERE type='table' AND name='media_refs'", null,
                ).use { it.moveToFirst() }
                db.execSQL("CREATE TABLE IF NOT EXISTS media_refs(session_id TEXT NOT NULL, file_name TEXT NOT NULL, " +
                    "PRIMARY KEY(session_id,file_name)) WITHOUT ROWID")
                db.execSQL("CREATE INDEX IF NOT EXISTS idx_media_files ON media_refs(file_name)")
                db.execSQL("CREATE TABLE IF NOT EXISTS media_retired(file_name TEXT PRIMARY KEY NOT NULL) WITHOUT ROWID")
                db.execSQL("CREATE TABLE IF NOT EXISTS media_backfill(singleton INTEGER PRIMARY KEY, last_id TEXT)")
                if (fresh) db.execSQL("INSERT INTO media_backfill(singleton) SELECT 1 WHERE EXISTS(SELECT 1 FROM sessions)")
                val checkBody = HAS_NAME.replace("payload_json", "NEW.payload_json")
                val invalidate = """
                    INSERT OR IGNORE INTO media_retired SELECT file_name FROM media_refs
                        WHERE session_id=NEW.id AND file_name<>'';
                    DELETE FROM media_refs WHERE session_id=NEW.id;
                    INSERT INTO media_refs SELECT NEW.id,'' WHERE $checkBody;
                """.trimIndent()
                // SQLite REPLACE need not invoke delete triggers. Always invalidate on insertion.
                db.execSQL("CREATE TRIGGER IF NOT EXISTS media_insert AFTER INSERT ON sessions BEGIN $invalidate END")
                db.execSQL("CREATE TRIGGER IF NOT EXISTS media_update AFTER UPDATE OF payload_json ON sessions BEGIN $invalidate END")
                db.execSQL("""
                    CREATE TRIGGER IF NOT EXISTS media_delete AFTER DELETE ON sessions BEGIN
                        INSERT OR IGNORE INTO media_retired SELECT file_name FROM media_refs
                            WHERE session_id=OLD.id AND file_name<>'';
                        DELETE FROM media_refs WHERE session_id=OLD.id;
                    END
                """.trimIndent())
            }
        }

        /** 在正常会话写入事务内直接将已知附件集合同步至 `media_refs`，省去后续 JSON 二次扫描。 */
        fun recorded(db: SQLiteDatabase, session: ChatSession) {
            val names = session.messages.asSequence().flatMap { it.files.asSequence() }
                .mapNotNull { it.localFileName }.filter { it.isNotBlank() }.toSet()
            if (names.isEmpty()) return
            db.delete("media_refs", "session_id=? AND file_name=''", arrayOf(session.id))
            add(db, session.id, names)
        }

        private fun add(db: SQLiteDatabase, id: String, names: Set<String>) {
            for (name in names) {
                db.execSQL("INSERT INTO media_refs(session_id,file_name) VALUES(?,?)", arrayOf(id, name))
                db.delete("media_retired", "file_name=?", arrayOf(name))
            }
        }

        fun enqueue(db: SQLiteDatabase, names: Collection<String>) {
            for (name in names) db.execSQL("INSERT OR IGNORE INTO media_retired VALUES(?)", arrayOf(name))
        }

        private fun ready(db: SQLiteDatabase) = !db.rawQuery(
            "SELECT 1 WHERE EXISTS(SELECT 1 FROM media_backfill) OR EXISTS(SELECT 1 FROM media_refs WHERE file_name='')",
            null,
        ).use { it.moveToFirst() }

        /** A delayed clear-all replay must leave a subsequently re-imported copy intact. */
        fun clearRetired(db: SQLiteDatabase, store: AttachmentStore, names: Set<String>) {
            check(db.inTransaction())
            if (!db.rawQuery("SELECT 1 FROM sessions LIMIT 1", null).use { it.moveToFirst() }) {
                store.clearFiles(names)
            } else if (ready(db)) {
                store.clearFiles(unreferenced(db, names))
            } else {
                enqueue(db, names)
            }
        }

        private fun unreferenced(db: SQLiteDatabase, names: Set<String>): Set<String> {
            val result = names.toMutableSet()
            for (page in names.chunked(300)) {
                val args = page.joinToString(",") { "?" }
                db.rawQuery(
                    "SELECT DISTINCT file_name FROM media_refs WHERE file_name IN ($args)", page.toTypedArray(),
                ).use { rows -> while (rows.moveToNext()) result.remove(rows.getString(0)) }
            }
            return result
        }

        /** Scan the representation, not just the selected message path or recoverable subset. */
        private fun readReferences(body: String): Set<String> = buildSet {
            JsonReader(StringReader(body)).use { reader ->
                fun visit(depth: Int) {
                    require(depth <= 64)
                    when (reader.peek()) {
                        JsonToken.BEGIN_OBJECT -> {
                            reader.beginObject()
                            while (reader.hasNext()) {
                                if (reader.nextName() != "localFileName") visit(depth + 1)
                                else if (reader.peek() == JsonToken.NULL) reader.nextNull()
                                else {
                                    require(reader.peek() == JsonToken.STRING)
                                    reader.nextString().takeIf { it.isNotBlank() }?.let(::add)
                                }
                            }
                            reader.endObject()
                        }
                        JsonToken.BEGIN_ARRAY -> {
                            reader.beginArray()
                            while (reader.hasNext()) visit(depth + 1)
                            reader.endArray()
                        }
                        else -> reader.skipValue()
                    }
                }
                require(reader.peek() == JsonToken.BEGIN_OBJECT)
                visit(0)
                require(reader.peek() == JsonToken.END_DOCUMENT)
            }
        }
    }
}
