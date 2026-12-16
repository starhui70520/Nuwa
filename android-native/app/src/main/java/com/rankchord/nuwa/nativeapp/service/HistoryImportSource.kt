package com.rankchord.nuwa.nativeapp.service

import android.database.sqlite.SQLiteDatabase
import android.util.JsonReader
import android.util.JsonToken
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.ChatSession
import java.io.File
import java.io.IOException
import java.util.zip.CRC32
import java.util.zip.CheckedInputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** The caller must consume this synchronously inside [withFile]. Readers never escape their scope. */
internal class HistoryImportSource(
    val count: Int,
    val note: String? = null,
    internal val images: ImportImages? = null,
    private val read: ((ChatSession) -> Unit) -> Unit,
) {
    fun forEachSession(accept: (ChatSession) -> Unit) = read(accept)

    companion object {
        fun of(sessions: List<ChatSession>, note: String? = null) =
            HistoryImportSource(sessions.size, note) { accept -> sessions.forEach(accept) }

        /** Called on IO. The local ZIP, temporary directory index, and all cursors have scoped lifetimes. */
        suspend fun withFile(
            file: File,
            cache: File,
            store: AttachmentStore,
            onProgress: (Int, Int) -> Unit,
            consume: suspend (HistoryImportSource) -> Unit,
        ) {
            ImportImages(store).use { images ->
                readFile(file, cache, images, onProgress, consume)
            }
        }

        private suspend fun readFile(
            file: File,
            cache: File,
            images: ImportImages,
            onProgress: (Int, Int) -> Unit,
            consume: suspend (HistoryImportSource) -> Unit,
        ) {
            val store = images.staging
            val probe = DeepSeekArchiveCodec.probeArchiveFile(file)
            if (probe.format == DetectedArchiveFormat.ZIP) {
                // Small or truncated files retain the existing explicitly reported recovery flow.
                val opened = try { ZipFile(file) } catch (_: IOException) { null }
                opened?.use { zip ->
                    if (zip.size() > 256) {
                        val layout = DeepSeekArchiveCodec.inspectZip(zip)
                        if (layout.sessions > 0) {
                            val context = currentCoroutineContext()
                            val directory = File.createTempFile("nuwa-zip-directory-", ".db", cache)
                            try {
                                SQLiteDatabase.openOrCreateDatabase(directory, null).use { db ->
                                    val reader = LargeZipReader(zip, layout, db, store)
                                    reader.prepare { sessions, images ->
                                        context.ensureActive()
                                        onProgress(sessions, images)
                                    }
                                    consume(HistoryImportSource(layout.sessions, images = images, read = reader::read))
                                }
                            } finally {
                                SQLiteDatabase.deleteDatabase(directory)
                            }
                            return
                        }
                    }
                }
            }
            val report = DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(file, store, onProgress)
            val notes = buildList {
                if (report.recoveredFromTruncatedZip) add("已从受损压缩包抢救")
                if (report.skippedSessions > 0) add("跳过 ${report.skippedSessions} 条损坏对话")
                if (report.skippedAttachments > 0) add("跳过 ${report.skippedAttachments} 个损坏附件")
            }
            consume(HistoryImportSource(report.sessions.size, notes.joinToString("，").ifEmpty { null }, images) {
                accept -> report.sessions.forEach(accept)
            })
        }
    }
}

/**
 * Keep only normalized paths and image references in a private, disposable SQLite file.
 * Reading bodies in the original lexicographic order preserves duplicate and branch semantics.
 * Neither the ZIP index JSON nor the list of ChatSession objects is materialized in memory.
 */
private class LargeZipReader(
    private val zip: ZipFile,
    private val layout: DeepSeekArchiveCodec.ZipLayout,
    private val db: SQLiteDatabase,
    private val store: AttachmentStore,
) {
    fun prepare(progress: (Int, Int) -> Unit) {
        layout.index?.let { verifyIndex(it) }
        var sessions = 0
        var images = 0
        db.execSQL("CREATE TABLE entries(path TEXT PRIMARY KEY, original TEXT, local TEXT) WITHOUT ROWID")
        db.transaction {
            db.compileStatement("INSERT INTO entries VALUES(?, ?, ?)").use { put ->
                for (entry in DeepSeekArchiveCodec.files(zip)) {
                    val path = entry.name.trimStart('/').removePrefix(layout.prefix)
                    put.bindString(1, path)
                    when {
                        DeepSeekArchiveCodec.isSessionPath(path) -> {
                            put.bindString(2, entry.name)
                            put.bindNull(3)
                            sessions++
                        }
                        path.startsWith("chat_sessions/") && path.contains("_files/") -> {
                            val bytes = DeepSeekArchiveCodec.readBoundedBytes(zip, entry, 64L * 1024 * 1024)
                            check(bytes.isNotEmpty()) { "备份中的附件为空，已取消导入" }
                            val local = store.saveImageContentAddressed(bytes, path.substringAfterLast('/'))
                            put.bindNull(2)
                            put.bindString(3, local)
                            images++
                        }
                        else -> continue
                    }
                    // A duplicate path is ambiguous even if a ZipFile reader silently picks the last entry.
                    put.execute()
                    if ((sessions + images) % 256 == 0) progress(sessions, images)
                }
            }
        }
        check(sessions == layout.sessions) { "备份目录与会话数量不符，已取消导入" }
        progress(sessions, images)
    }

    private fun verifyIndex(entry: ZipEntry) {
        val crc = CRC32()
        var count = 0
        CheckedInputStream(zip.getInputStream(entry), crc).use { input ->
            JsonReader(input.bufferedReader(Charsets.UTF_8)).use { json ->
                json.beginArray()
                while (json.hasNext()) {
                    json.skipValue()
                    count++
                }
                json.endArray()
                check(json.peek() == JsonToken.END_DOCUMENT)
            }
        }
        check(count == layout.sessions && (entry.crc < 0 || crc.value == entry.crc)) {
            "备份索引损坏或不完整，已取消导入"
        }
    }

    fun read(accept: (ChatSession) -> Unit) {
        val image: (String) -> String? = { path ->
            db.rawQuery("SELECT local FROM entries WHERE path=?", arrayOf(path)).use { c ->
                check(c.moveToFirst() && !c.isNull(0)) { "备份缺少已引用的附件，已取消导入" }
                c.getString(0)
            }
        }
        db.rawQuery("SELECT original FROM entries WHERE original IS NOT NULL ORDER BY path", null).use { c ->
            while (c.moveToNext()) {
                val entry = checkNotNull(zip.getEntry(c.getString(0))) { "备份目录不完整，已取消导入" }
                accept(DeepSeekArchiveCodec.readZipSession(zip, entry, image))
            }
        }
    }
}
