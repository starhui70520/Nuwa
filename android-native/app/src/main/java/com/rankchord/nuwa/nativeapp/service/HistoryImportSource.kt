package com.rankchord.nuwa.nativeapp.service

import android.database.sqlite.SQLiteDatabase
import android.util.JsonReader
import android.util.JsonToken
import androidx.core.database.sqlite.transaction
import com.rankchord.nuwa.nativeapp.model.ChatSession
import java.io.File
import java.io.IOException
import java.util.zip.CRC32
import java.util.zip.GZIPInputStream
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
            unwrapped: Boolean = false,
            recovered: DeepSeekArchiveCodec.ZipLayout? = null,
        ) {
            val store = images.staging
            val probe = DeepSeekArchiveCodec.probeArchiveFile(file)
            val context = currentCoroutineContext()
            if (probe.format == DetectedArchiveFormat.GZIP || probe.format == DetectedArchiveFormat.ZIP_WITH_PREAMBLE) {
                check(!unwrapped) { "压缩包嵌套过深，请使用标准备份包" }
                val unpacked = File.createTempFile("nuwa-history-", ".part", cache)
                try {
                    file.inputStream().use { input ->
                        if (probe.format == DetectedArchiveFormat.GZIP) {
                            GZIPInputStream(input.buffered()).use { gzip ->
                                unpacked.outputStream().use { out ->
                                    AttachmentPolicy.copyBounded(gzip, out, DeepSeekArchiveCodec.MAX_SINGLE_ENTRY_BYTES) {
                                        context.ensureActive()
                                    }
                                }
                            }
                        } else {
                            input.channel.position(probe.zipStartOffset)
                            unpacked.outputStream().use { out ->
                                AttachmentPolicy.copyBounded(input, out, file.length()) { context.ensureActive() }
                            }
                        }
                    }
                    readFile(unpacked, cache, images, onProgress, consume, unwrapped = true)
                } finally {
                    unpacked.delete()
                }
                return
            }
            if (probe.format == DetectedArchiveFormat.JSON && probe.sizeBytes >= HistoryJsonStream.STREAM_THRESHOLD) {
                consume(HistoryJsonStream(file).prepare(images) { count ->
                    context.ensureActive()
                    onProgress(count, 0)
                })
                return
            }
            if (probe.format == DetectedArchiveFormat.ZIP) {
                val opened = try {
                    ZipFile(file)
                } catch (failure: IOException) {
                    if (recovered != null) throw failure
                    val rebuilt = File.createTempFile("nuwa-recovered-", ".zip", cache)
                    try {
                        val layout = IncompleteHistoryZip.recover(file, rebuilt, cache) { context.ensureActive() }
                        readFile(rebuilt, cache, images, onProgress, consume = { input ->
                            val note = listOfNotNull("已从受损压缩包恢复，记录可能不完整，缺失附件仅保留名称和信息", input.note).joinToString("，")
                            consume(HistoryImportSource(input.count, note, images, input.read))
                        }, unwrapped = true, recovered = layout)
                    } finally {
                        rebuilt.delete()
                    }
                    return
                }
                opened.use { zip ->
                    // Recovery already inspected the verified entries. Re-enumerating a large directory
                    // immediately after ZipFile builds its name table can exhaust a small Android heap.
                    val layout = recovered ?: DeepSeekArchiveCodec.inspectImportZip(zip)
                    val expanded = if (zip.size() > 256) Long.MAX_VALUE else DeepSeekArchiveCodec.files(zip).sumOf {
                        if (it.size < 0) HistoryJsonStream.STREAM_THRESHOLD
                        else it.size.coerceAtMost(HistoryJsonStream.STREAM_THRESHOLD)
                    }
                    val large = expanded >= HistoryJsonStream.STREAM_THRESHOLD
                    val multi = layout.sessions > 0
                    val legacy = if (layout.sessions == 0 && large) {
                        // Also handle a renamed conversations.json while keeping unrelated manifest files out.
                        layout.legacy ?: DeepSeekArchiveCodec.files(zip).firstOrNull {
                            val name = ArchivePath.normalized(it.name).substringAfterLast('/')
                            name.endsWith(".json") && name != "manifest.json" && name != "chat_session_index.json" &&
                                !name.startsWith("yejian") && (it.size < 0 || it.size >= HistoryJsonStream.STREAM_THRESHOLD)
                        }
                    } else null
                    if (multi || legacy != null) {
                        val directory = File.createTempFile("nuwa-zip-directory-", ".db", cache)
                        try {
                            SQLiteDatabase.openOrCreateDatabase(directory, null).use { db ->
                                val reader = LargeZipReader(zip, layout, db, store, recovering = recovered != null)
                                reader.prepare { sessions, images ->
                                    context.ensureActive()
                                    onProgress(sessions, images)
                                }
                                if (legacy != null) {
                                    consume(HistoryJsonStream(zip, legacy).prepare(images, reader::image) { count ->
                                        context.ensureActive()
                                        onProgress(count, 0)
                                    })
                                } else {
                                    consume(HistoryImportSource(layout.sessions, reader.note, images, reader::read))
                                }
                            }
                        } finally {
                            SQLiteDatabase.deleteDatabase(directory)
                        }
                        return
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
    private val recovering: Boolean,
) {
    var note: String? = null
        private set

    fun prepare(progress: (Int, Int) -> Unit) {
        var sessions = 0
        var images = 0
        db.execSQL("CREATE TABLE entries(path TEXT PRIMARY KEY, original TEXT, local TEXT, expected INTEGER) WITHOUT ROWID")
        db.transaction {
            db.compileStatement("INSERT INTO entries(path,original,local) VALUES(?, ?, ?)").use { put ->
                for (entry in DeepSeekArchiveCodec.files(zip)) {
                    val path = ArchivePath.normalized(entry.name).removePrefix(layout.prefix)
                    when {
                        DeepSeekArchiveCodec.isSessionPath(path) -> {
                            put.bindString(1, sessionKey(path.removePrefix("chat_sessions/").removeSuffix(".json")))
                            put.bindString(2, entry.name)
                            put.bindNull(3)
                            sessions++
                        }
                        path.startsWith("chat_sessions/") && path.contains("_files/") -> {
                            val local = zip.getInputStream(entry).use { input ->
                                store.stageArchiveImage(input, path.substringAfterLast('/'), entry.size, entry.crc) {
                                    progress(sessions, images)
                                }
                            }
                            put.bindString(1, path)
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
            // Keyset reads keep each CursorWindow small even for a 300k-entry archive.
            db.execSQL("CREATE UNIQUE INDEX by_original ON entries(original) WHERE original IS NOT NULL")
            if (sessions > 0) layout.index?.let { verifyIndex(it) { progress(sessions, images) } }
        }
        check(sessions == layout.sessions) { "备份目录与会话数量不符，已取消导入" }
        progress(sessions, images)
    }

    // Only UUIDs are case-insensitive. Legacy IDs retain case and share a namespace
    // with real UUIDs, so also reject ambiguous aliases in an archive.
    private fun sessionKey(id: String): String {
        check(id.isNotBlank()) { "备份中的会话标识为空，已取消导入" }
        return ArchiveSessionIdentity.fromExternal(id)
    }

    private fun verifyIndex(entry: ZipEntry, checkActive: () -> Unit) {
        val crc = CRC32()
        var count = 0
        CheckedInputStream(zip.getInputStream(entry), crc).use { input ->
            JsonReader(input.bufferedReader(Charsets.UTF_8)).use { json ->
                json.beginArray()
                db.compileStatement(
                    "UPDATE entries SET expected=? WHERE path=? AND original IS NOT NULL AND expected IS NULL",
                ).use { mark ->
                    while (json.hasNext()) {
                        var id: String? = null
                        var messages: Int? = null
                        json.beginObject()
                        while (json.hasNext()) {
                            when (json.nextName()) {
                                "id" -> {
                                    check(id == null) { "备份中的会话标识重复，已取消导入" }
                                    id = sessionKey(json.nextString())
                                }
                                "message_count" -> {
                                    check(messages == null) { "备份消息数量重复，已取消导入" }
                                    messages = json.nextInt().also { check(it >= 0) { "备份消息数量无效，已取消导入" } }
                                }
                                else -> json.skipValue()
                            }
                        }
                        json.endObject()
                        mark.bindLong(1, messages?.toLong() ?: -1)
                        mark.bindString(2, checkNotNull(id) { "备份索引缺少会话标识，已取消导入" })
                        check(mark.executeUpdateDelete() == 1) { "备份索引有重复或缺失的会话，已取消导入" }
                        if (++count % 256 == 0) checkActive()
                    }
                }
                json.endArray()
                check(json.peek() == JsonToken.END_DOCUMENT)
            }
        }
        check(entry.crc < 0 || crc.value == entry.crc) { "备份索引校验失败，已取消导入" }
        // A legacy writer emitted a valid [] placeholder. Check each real body and
        // its CRC against the directory. Never treat a partial list as this case.
        if (count == 0) {
            note = "备份索引为空，已按文件目录逐条核验并重建"
        } else {
            check(count == layout.sessions) { "备份索引不完整，已取消导入" }
        }
    }

    fun image(path: String): String? = db.rawQuery("SELECT local FROM entries WHERE path=?", arrayOf(path)).use { c ->
        if (c.moveToFirst() && !c.isNull(0)) return@use c.getString(0)
        check(recovering) { "备份缺少已引用的附件，已取消导入" }
        null // The caller identifies the damaged package. Only its complete messages are recoverable.
    }

    fun read(accept: (ChatSession) -> Unit) {
        val timestamps = ArchiveTimestamps()
        val lookup = ::image
        var after = ""
        do {
            var rows = 0
            db.rawQuery(
                "SELECT original, path, expected FROM entries WHERE original > ? ORDER BY original LIMIT 512",
                arrayOf(after),
            ).use { c ->
                while (c.moveToNext()) {
                    after = c.getString(0)
                    val entry = checkNotNull(zip.getEntry(after)) { "备份目录不完整，已取消导入" }
                    val messages = if (c.isNull(2)) -1 else c.getInt(2)
                    val session = DeepSeekArchiveCodec.readZipSession(zip, entry, lookup, timestamps, messages)
                    check(session.id == c.getString(1)) { "备份中的会话标识与目录不符，已取消导入" }
                    accept(session)
                    rows++
                }
            }
        } while (rows == 512)
    }
}
