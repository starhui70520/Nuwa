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
import org.json.JSONException

/**
 * 模块职责：面向超大型备份文件（数百 MB / 数十万条目）的作用域化流式导入编排器。
 * 调用链与依赖：上游由历史导入任务与 [SharedHistoryReader] 在 IO 调度器上调用；
 * 下游组合 [ImportImages]（附件暂存事务）、[ArchiveFormat]、[IncompleteHistoryZip]、[HistoryJsonStream]、[DeepSeekArchiveCodec] 及临时 SQLite 目录索引 [LargeZipReader]。
 * 核心约束与容错边界：
 * 1. 所有打开的 `ZipFile`、一次性临时 SQLite 目录库、解包中间文件及 [ImportImages] 暂存区严格限制在 [withFile] 作用域生命周期内，退出必销毁。
 * 2. 对 GZIP 与带前导字节的 ZIP 最多执行一层解包（`unwrapped = true` 防炸弹嵌套）；若 `ZipFile` 因缺失中央目录打开失败，自动触发一次 [IncompleteHistoryZip.recover] 重建可随机读取的恢复包。
 * 3. 多会话 v3 大包或超大 `conversations.json` 通过无 `ROWID` 临时 SQLite 表按 `original` 键集分页（Keyset Pagination 每次 512 条）流式消费，内存中绝不驻留全量 `ChatSession` 列表。
 */
internal object HistoryFileReader {
    /**
     * 在受控的 [ImportImages] 附件暂存作用域内打开并流式解析备份文件 [file]，向 [consume] 同步投递 [HistoryImportSource]。
     */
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

    /**
     * 按文件探测类型分派至单层解包、流式大 JSON、带临时 SQLite 索引的 `LargeZipReader`（含截断 ZIP 重建恢复）或常规小文件解码器。
     */
    private suspend fun readFile(
        file: File,
        cache: File,
        images: ImportImages,
        onProgress: (Int, Int) -> Unit,
        consume: suspend (HistoryImportSource) -> Unit,
        unwrapped: Boolean = false,
        recovered: ArchiveFormat.ZipLayout? = null,
    ) {
        val store = images.staging
        val probe = ArchiveFormat.probeArchiveFile(file)
        val context = currentCoroutineContext()
        if (probe.format == DetectedArchiveFormat.GZIP || probe.format == DetectedArchiveFormat.ZIP_WITH_PREAMBLE) {
            check(!unwrapped) { "压缩包嵌套过深，请使用标准备份包" }
            val unpacked = File.createTempFile("nuwa-history-", ".part", cache)
            try {
                file.inputStream().use { input ->
                    if (probe.format == DetectedArchiveFormat.GZIP) {
                        GZIPInputStream(input.buffered()).use { gzip ->
                            unpacked.outputStream().use { out ->
                                AttachmentPolicy.copyBounded(gzip, out, ArchiveFormat.MAX_SINGLE_ENTRY_BYTES) {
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
                        consume(
                            input.withPrependedNote(
                                prefixNote = "已从受损压缩包恢复，记录可能不完整，缺失附件仅保留名称和信息",
                                overrideImages = images,
                            ),
                        )
                    }, unwrapped = true, recovered = layout)
                } finally {
                    rebuilt.delete()
                }
                return
            }
            opened.use { zip ->
                // Recovery already inspected the verified entries. Re-enumerating a large directory
                // immediately after ZipFile builds its name table can exhaust a small Android heap.
                val layout = recovered ?: ArchiveFormat.inspectImportZip(zip)
                val expanded = if (zip.size() > 256) Long.MAX_VALUE else ArchiveFormat.files(zip).sumOf {
                    if (it.size < 0) HistoryJsonStream.STREAM_THRESHOLD
                    else it.size.coerceAtMost(HistoryJsonStream.STREAM_THRESHOLD)
                }
                val large = expanded >= HistoryJsonStream.STREAM_THRESHOLD
                val multi = layout.sessions > 0
                val legacy = if (layout.sessions == 0 && large) {
                    // Also handle a renamed conversations.json while keeping unrelated manifest files out.
                    layout.legacy ?: ArchiveFormat.files(zip).firstOrNull {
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
                                consume(
                                    HistoryImportSource(layout.sessions, reader.note, images) { source, accept ->
                                        reader.read(accept, onSkippedSession = source::recordSkippedSession)
                                    },
                                )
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

/**
 * 基于一次性私有 SQLite 表（`entries WITHOUT ROWID`）的大规模 ZIP 归档目录索引与附件预提取器。
 * 按原始条目字典序键集分页回读会话正文，既避免在堆中驻留数十万条 `ChatSession` 或 `chat_session_index.json`，又严格保持重名拦截与分支合并语义。
 */
private class LargeZipReader(
    private val zip: ZipFile,
    private val layout: ArchiveFormat.ZipLayout,
    private val db: SQLiteDatabase,
    private val store: AttachmentStore,
    private val recovering: Boolean,
) {
    var note: String? = null
        private set

    /**
     * 遍历归档文件条目：将会话条目写入 SQLite 目录表并将附件流式落盘至暂存区，随后核验 `chat_session_index.json` 的会话计数与期望消息数。
     */
    fun prepare(progress: (Int, Int) -> Unit) {
        var sessions = 0
        var images = 0
        db.execSQL("CREATE TABLE entries(path TEXT PRIMARY KEY, original TEXT, local TEXT, expected INTEGER) WITHOUT ROWID")
        db.transaction {
            db.compileStatement("INSERT INTO entries(path,original,local) VALUES(?, ?, ?)").use { put ->
                for (entry in ArchiveFormat.files(zip)) {
                    val path = ArchivePath.normalized(entry.name).removePrefix(layout.prefix)
                    when {
                        ArchiveFormat.isSessionPath(path) -> {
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
            if (sessions > 0) {
                layout.index?.let { indexEntry ->
                    if (recovering) {
                        runCatching { verifyIndex(indexEntry) { progress(sessions, images) } }
                    } else {
                        verifyIndex(indexEntry) { progress(sessions, images) }
                    }
                }
            }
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

    /**
     * 流式解析并校验 `chat_session_index.json`（含 CRC32），将每条会话声明的 `message_count` 写回 SQLite 目录表供后续正文读取做交叉核验。
     */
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
                        val resolvedId = checkNotNull(id) { "备份索引缺少会话标识，已取消导入" }
                        mark.bindLong(1, messages?.toLong() ?: -1)
                        mark.bindString(2, resolvedId)
                        val updated = mark.executeUpdateDelete()
                        if (!recovering) {
                            check(updated == 1) { "备份索引有重复或缺失的会话，已取消导入" }
                        }
                        if (++count % 256 == 0) checkActive()
                    }
                }
                json.endArray()
                check(json.peek() == JsonToken.END_DOCUMENT)
            }
        }
        check(entry.crc < 0 || crc.value == entry.crc) { "备份索引校验失败，已取消导入" }
        // A legacy writer emitted a valid [] placeholder. Check each real body and
        // its CRC against the directory. Never treat a partial list as this case unless recovering a truncated ZIP.
        if (count == 0) {
            note = "备份索引为空，已按文件目录逐条核验并重建"
        } else if (!recovering) {
            check(count == layout.sessions) { "备份索引不完整，已取消导入" }
        }
    }

    /** 根据规范化归档附件路径查询已暂存的本地文件名；非恢复模式下若缺失被引用附件则立即抛错中止导入。 */
    fun image(path: String): String? = db.rawQuery("SELECT local FROM entries WHERE path=?", arrayOf(path)).use { c ->
        if (c.moveToFirst() && !c.isNull(0)) return@use c.getString(0)
        check(recovering) { "备份缺少已引用的附件，已取消导入" }
        null // The caller identifies the damaged package. Only its complete messages are recoverable.
    }

    /** 以 512 条为单位做 Keyset 分页查询，逐条读取并校验会话正文后推送给下游消费者 [accept]；对单条会话结构异常（非 ZIP/IO 损坏）调用 [onSkippedSession] 安全跳过。 */
    fun read(accept: (ChatSession) -> Unit, onSkippedSession: () -> Unit = {}) {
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
                    rows++
                    after = c.getString(0)
                    val entry = checkNotNull(zip.getEntry(after)) { "备份目录不完整，已取消导入" }
                    val messages = if (c.isNull(2)) -1 else c.getInt(2)
                    val session = try {
                        DeepSeekArchiveCodec.readZipSession(zip, entry, lookup, timestamps, messages)
                    } catch (_: IllegalArgumentException) {
                        onSkippedSession()
                        continue
                    } catch (_: JSONException) {
                        onSkippedSession()
                        continue
                    }
                    check(session.id == c.getString(1)) { "备份中的会话标识与目录不符，已取消导入" }
                    accept(session)
                }
            }
        } while (rows == 512)
    }
}
