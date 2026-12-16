package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.SessionImportOutcome
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.CancellationException
import java.util.concurrent.TimeUnit
import java.util.zip.CRC32
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipException
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream

data class MergeSessionsResult(
    val mergedSessions: List<ChatSession>,
    val changedIds: Set<String>,
    val outcome: SessionImportOutcome,
)

data class ArchiveImportReport(
    val sessions: List<ChatSession>,
    val skippedSessions: Int = 0,
    val skippedAttachments: Int = 0,
    val recoveredFromTruncatedZip: Boolean = false,
)

data class ArchiveExportSummary(
    val exportedSessions: Int = 0,
    val skippedSessions: Int = 0,
    val exportedAttachments: Int = 0,
    val skippedAttachments: Int = 0,
)

enum class DetectedArchiveFormat {
    EMPTY,
    ZIP,
    ZIP_WITH_PREAMBLE,
    JSON,
    GZIP,
    HTML_OR_XML,
    RAR,
    SEVEN_ZIP,
    UNKNOWN,
}

data class ArchiveFileProbe(
    val format: DetectedArchiveFormat,
    val sizeBytes: Long,
    val magicHex: String,
    val zipStartOffset: Long = 0L,
)

class ArchiveImportUserException(
    val userMessage: String,
    val technicalDetail: String? = null,
    cause: Throwable? = null,
) : IllegalStateException(userMessage, cause)

object DeepSeekArchiveCodec {
    internal const val MAX_SINGLE_ENTRY_BYTES = 180L * 1024L * 1024L
    private const val MAX_REMOTE_ARCHIVE_BYTES = 512L * 1024L * 1024L
    private const val SHARE_BROWSER_USER_AGENT =
        "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"

    private val httpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(90, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()

    // MARK: - Streaming DeepSeek/Nuwa v3 ZIP Exporter

    fun defaultExportFileName(now: Date = Date()): String =
        "deepseek_data-${SimpleDateFormat("yyyy-MM-dd", Locale.US).format(now)}.zip"

    fun singleSessionFileName(title: String, now: Date = Date()): String {
        val clean = title.replace(Regex("""[\\/:*?"<>|\r\n\t]"""), " ")
            .trim()
            .replace(Regex("""\s+"""), "_")
            .take(32)
            .ifEmpty { "session" }
        return "nuwa-$clean-${SimpleDateFormat("yyyy-MM-dd", Locale.US).format(now)}.zip"
    }

    fun verifyZipArchiveIntegrity(file: File): Boolean = try {
        ArchiveOutput.verify(file)
        true
    } catch (_: Exception) {
        false
    }

    /**
     * V3 puts its index and images after all session entries. Stream each session once,
     * keeping only that session's JSON and file references in memory on Android.
     * [cacheDirectory] must be the app's private cache directory. Callers without an
     * Android context use a compressed buffer and never write to a system temp folder.
     */
    fun exportSessionsToZipStream(
        output: OutputStream,
        sessions: Iterable<ChatSession>,
        attachmentStore: AttachmentStore? = null,
        cacheDirectory: File? = null,
        loadSession: (ChatSession) -> ChatSession = { it },
    ): ArchiveExportSummary {
        return ArchiveZipWriter.writeTo(output, cacheDirectory) { zos ->
            writeZipEntry(zos, "manifest.json", JSONObject().put("export_format_version", 3).toString(2).toByteArray(Charsets.UTF_8))
            ExportSpool(cacheDirectory).use { index ->
                attachmentStore?.let { ExportSpool(cacheDirectory) }.use { images ->
                    writeArchive(zos, sessions, attachmentStore, loadSession, index, images)
                }
            }
        }
    }

    private class ExportSpool(directory: File?) : Closeable {
        private class PackedBuffer : ByteArrayOutputStream() {
            fun open() = GZIPInputStream(ByteArrayInputStream(buf, 0, count))
        }

        private val packed = if (directory == null) PackedBuffer() else null
        private val file = directory?.let { File.createTempFile("nuwa-export-", ".part", it) }

        fun output() = (file?.outputStream() ?: GZIPOutputStream(checkNotNull(packed))).buffered(32 * 1024)
        fun input() = (file?.inputStream() ?: checkNotNull(packed).open()).buffered(32 * 1024)

        override fun close() {
            if (file != null && !file.delete() && file.exists()) throw IOException("导出缓存清理失败")
        }
    }

    private fun writeArchive(
        zos: ArchiveZipWriter,
        sessions: Iterable<ChatSession>,
        attachmentStore: AttachmentStore?,
        loadSession: (ChatSession) -> ChatSession,
        index: ExportSpool,
        images: ExportSpool?,
    ): ArchiveExportSummary {
        var exportedSessions = 0
        var skippedSessions = 0
        var imageCount = 0
        var exportedAttachments = 0
        // One formatter per export, including concurrent exports.
        val timestamp = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }

        index.output().use { rows ->
            rows.write('['.code)
            images?.output()?.let(::DataOutputStream).use { paths ->
                for (record in sessions) {
                    val entry = try {
                        val session = loadSession(record).durableSnapshot().normalizedTree()
                        check(session.hasLoadedMessages && session.id == record.id) { "对话正文未读取，已跳过" }
                        encodeArchiveSession(session, attachmentStore, timestamp)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        skippedSessions++
                        continue
                    }

                    // Only a bad source row may be skipped. A failed ZIP or spool write
                    // must abort the export so the caller won't publish an incomplete backup.
                    writeZipEntry(zos, entry.path, entry.body)
                    if (exportedSessions > 0) rows.write(','.code)
                    rows.write(entry.indexRow)
                    if (paths != null) for ((path, file) in entry.images) {
                        paths.writeUTF(path)
                        paths.writeUTF(file.path)
                        imageCount++
                    }
                    exportedSessions++
                }
            }
            rows.write(']'.code)
        }
        zos.write(ZipEntry("chat_session_index.json")) { target ->
            index.input().use { it.copyTo(target, 32 * 1024) }
        }

        if (images != null && imageCount > 0) {
            DataInputStream(images.input()).use { paths ->
                repeat(imageCount) {
                    if (writeArchiveImage(zos, paths.readUTF(), File(paths.readUTF()))) exportedAttachments++
                }
            }
        }
        return ArchiveExportSummary(exportedSessions, skippedSessions, exportedAttachments, imageCount - exportedAttachments)
    }

    private data class ArchiveSessionEntry(
        val path: String,
        val body: ByteArray,
        val indexRow: ByteArray,
        val images: Map<String, File>,
    )

    private fun encodeArchiveSession(
        session: ChatSession, attachmentStore: AttachmentStore?, timestamp: SimpleDateFormat,
    ): ArchiveSessionEntry {
        val sidLower = session.id.lowercase()
        val insertedIso = timestamp.format(Date(session.createdAt))
        val updatedIso = if (session.updatedAt == session.createdAt) insertedIso else timestamp.format(Date(session.updatedAt))
        fun formatIso(ms: Long) = when (ms) {
            session.createdAt -> insertedIso
            session.updatedAt -> updatedIso
            else -> timestamp.format(Date(ms))
        }
        val (ordered, numIdById) = numberMessagesIterative(session.messages)

        val exportedMsgs = JSONArray()
        val sessionImageRefs = linkedMapOf<String, File>()
        for (msg in ordered) {
            val numId = numIdById[msg.id] ?: continue
            val parentNum: Any = msg.parentId?.let { numIdById[it] } ?: JSONObject.NULL
            val msgIso = formatIso(msg.createdAt)
            val fragments = JSONArray()

            if (msg.role == "user") {
                if (msg.files.isNotEmpty()) {
                    val filesArr = JSONArray()
                    for (f in msg.files) {
                        var exportPath: Any = JSONObject.NULL
                        if (f.isImage && attachmentStore != null) {
                            val local = runCatching { attachmentStore.localFile(f) }.getOrNull()
                            if (local != null && local.exists() && local.isFile && local.length() > 0L) {
                                val safeName = "${f.id}_${f.name}".replace('/', '_')
                                val zipPath = "chat_sessions/${sidLower}_files/$safeName"
                                exportPath = zipPath
                                sessionImageRefs[zipPath] = local
                            }
                        }
                        filesArr.put(JSONObject().apply {
                            put("id", f.id)
                            put("file_name", f.name)
                            put("file_size", f.size)
                            put("token_usage", JSONObject.NULL)
                            put("inserted_at", msgIso)
                            put("export_path", exportPath)
                            put("is_image", f.isImage)
                            put("width", JSONObject.NULL)
                            put("height", JSONObject.NULL)
                            if (f.excludeFromMemory) put("nuwa_exclude_from_memory", true)
                        })
                    }
                    fragments.put(JSONObject().put("type", "FILE").put("files", filesArr))
                }
                fragments.put(JSONObject().put("type", "REQUEST").put("content", msg.content))
            } else {
                exportAssistantFragments(msg).forEach { fragments.put(it) }
            }

            val statusStr = when {
                msg.role == "user" -> "FINISHED"
                msg.stopReason == "refusal" -> "CONTENT_FILTER"
                msg.status == ReplyStatus.ERROR -> "FAILED"
                msg.status == ReplyStatus.STOPPED -> "INCOMPLETE"
                msg.status == ReplyStatus.DONE -> if (msg.stopReason == "max_tokens") "INCOMPLETE" else "FINISHED"
                else -> "WIP"
            }

            exportedMsgs.put(JSONObject().apply {
                put("id", numId)
                put("parent_id", parentNum)
                put("role", if (msg.role == "user") "USER" else "ASSISTANT")
                put("status", statusStr)
                put("thinking_enabled", msg.thinkingEnabled)
                put("search_enabled", msg.searchEnabled)
                put("accumulated_token_usage", 0)
                put("inserted_at", msgIso)
                put("fragments", fragments)
            })
        }

        val visible = session.visibleMessages()
        val currentId = visible.lastOrNull()?.let { numIdById[it.id] } ?: 0
        val sessionObj = JSONObject().apply {
            put("id", sidLower)
            put("title", if (session.title.isEmpty()) JSONObject.NULL else session.title)
            put("pinned", session.isPinned)
            if (session.pinnedAt != null) put("pinned_at", formatIso(session.pinnedAt))
            put("inserted_at", insertedIso)
            put("updated_at", updatedIso)
            put("current_message_id", currentId)
            put("messages", exportedMsgs)
        }
        val entryBytes = sessionObj.toString().toByteArray(Charsets.UTF_8)
        val indexRow = JSONObject().apply {
            put("id", sidLower)
            put("title", if (session.title.isEmpty()) JSONObject.NULL else session.title)
            put("pinned", session.isPinned)
            put("message_count", exportedMsgs.length())
            put("inserted_at", insertedIso)
            put("updated_at", updatedIso)
        }.toString().toByteArray(Charsets.UTF_8)
        return ArchiveSessionEntry("chat_sessions/$sidLower.json", entryBytes, indexRow, sessionImageRefs)
    }

    private fun writeArchiveImage(zos: ArchiveZipWriter, zipPath: String, file: File): Boolean {
        if (!file.exists() || !file.isFile) {
            return false
        }
        val fileLen = runCatching { file.length() }.getOrDefault(0L)
        if (fileLen <= 0L) {
            return false
        }
        if (fileLen <= 8L * 1024L * 1024L) {
            val bytes = runCatching { file.readBytes() }.getOrNull()
            if (bytes == null || bytes.isEmpty()) {
                return false
            }
            val crc = CRC32().apply { update(bytes) }
            val entry = ZipEntry(zipPath).apply {
                method = ZipEntry.STORED
                size = bytes.size.toLong()
                compressedSize = bytes.size.toLong()
                this.crc = crc.value
            }
            zos.write(entry) { it.write(bytes) }
        } else {
            val prepared = runCatching {
                val crc = CRC32()
                var counted = 0L
                file.inputStream().buffered().use { ins ->
                    val buf = ByteArray(32 * 1024)
                    while (true) {
                        val r = ins.read(buf)
                        if (r <= 0) break
                        crc.update(buf, 0, r)
                        counted += r
                    }
                }
                if (counted > 0L) (counted to crc.value) else null
            }.getOrNull()
            if (prepared == null) {
                return false
            }
            // Use DEFLATED for >8MB files so even concurrent size change never throws ZipException on STORED mismatch
            val entry = ZipEntry(zipPath).apply { method = ZipEntry.DEFLATED }
            zos.write(entry) { target ->
                file.inputStream().buffered().use { it.copyTo(target) }
            }
        }
        return true
    }

    fun exportSelectedRoundsToMarkdown(title: String, rounds: List<ContextRound>): String {
        val sb = StringBuilder()
        sb.append("# ").append(title.ifBlank { "Nuwa 对话记录" }).append("\n\n")
        rounds.forEachIndexed { idx, r ->
            sb.append("## 第 ").append(idx + 1).append(" 轮\n\n")
            sb.append("**用户：**\n\n").append(r.question.content.trim()).append("\n\n")
            val think = r.reply.fullThinkingContent.trim()
            if (think.isNotEmpty()) {
                sb.append("<details><summary>深度思考</summary>\n\n").append(think).append("\n\n</details>\n\n")
            }
            sb.append("**助手：**\n\n").append(r.reply.fullTextContent.trim()).append("\n\n---\n\n")
        }
        return sb.toString()
    }

    fun exportSelectedRoundsToSession(source: ChatSession, rounds: List<ContextRound>): ChatSession {
        val msgs = mutableListOf<ChatMessage>()
        var prevId: String? = null
        for (r in rounds) {
            val qId = UUID.randomUUID().toString()
            val aId = UUID.randomUUID().toString()
            msgs.add(r.question.copy(id = qId, parentId = prevId, selectedChildId = aId))
            msgs.add(r.reply.copy(id = aId, parentId = qId, selectedChildId = null))
            prevId = aId
        }
        for (i in 0 until msgs.size - 1) {
            if (msgs[i].selectedChildId == null) {
                msgs[i] = msgs[i].copy(selectedChildId = msgs[i + 1].id)
            }
        }
        return ChatSession(
            id = UUID.randomUUID().toString(),
            title = source.title.ifBlank { "精选对话" },
            rootMessageId = msgs.firstOrNull()?.id,
            messages = msgs,
            createdAt = source.createdAt,
            updatedAt = System.currentTimeMillis(),
            hasLoadedMessages = true,
        )
    }

    // MARK: - Content Magic-Byte Probing & Unified Local File Importer

    fun probeArchiveFile(file: File): ArchiveFileProbe {
        // File.length() already returns zero for a missing file. Use one open handle for
        // both format detection and an optional preamble scan, even if the path changes.
        val size = file.length()
        if (size <= 0L) return ArchiveFileProbe(DetectedArchiveFormat.EMPTY, 0L, "")
        return FileInputStream(file).use { input -> probeArchiveHeader(input, size) }
    }

    private fun probeArchiveHeader(input: FileInputStream, size: Long): ArchiveFileProbe {
        val head = ByteArray(minOf(size, 512L).toInt())
        var readLen = 0
        while (readLen < head.size) {
            val n = input.read(head, readLen, head.size - readLen)
            if (n <= 0) break
            readLen += n
        }
        if (readLen == 0) return ArchiveFileProbe(DetectedArchiveFormat.EMPTY, 0L, "")
        val magicLen = minOf(readLen, 8)
        val magicHex = buildString(magicLen * 2) {
            for (i in 0 until magicLen) {
                val b = head[i].toInt() and 0xFF
                append("0123456789abcdef"[b ushr 4])
                append("0123456789abcdef"[b and 0x0F])
            }
        }

        // 1. Direct binary magic signatures
        if (readLen >= 4 && head[0] == 0x50.toByte() && head[1] == 0x4B.toByte() &&
            ((head[2] == 0x03.toByte() && head[3] == 0x04.toByte()) ||
                (head[2] == 0x05.toByte() && head[3] == 0x06.toByte()) ||
                (head[2] == 0x07.toByte() && head[3] == 0x08.toByte()))
        ) {
            return ArchiveFileProbe(DetectedArchiveFormat.ZIP, size, magicHex, 0L)
        }
        if (readLen >= 2 && head[0] == 0x1F.toByte() && head[1] == 0x8B.toByte()) {
            return ArchiveFileProbe(DetectedArchiveFormat.GZIP, size, magicHex)
        }
        if (readLen >= 4 && head[0] == 0x52.toByte() && head[1] == 0x61.toByte() &&
            head[2] == 0x72.toByte() && head[3] == 0x21.toByte()
        ) {
            return ArchiveFileProbe(DetectedArchiveFormat.RAR, size, magicHex)
        }
        if (readLen >= 6 && head[0] == 0x37.toByte() && head[1] == 0x7A.toByte() &&
            head[2] == 0xBC.toByte() && head[3] == 0xAF.toByte() &&
            head[4] == 0x27.toByte() && head[5] == 0x1C.toByte()
        ) {
            return ArchiveFileProbe(DetectedArchiveFormat.SEVEN_ZIP, size, magicHex)
        }

        // 2. Text signatures (skip optional UTF-8 BOM EF BB BF and leading whitespace)
        var textIdx = 0
        if (readLen >= 3 && head[0] == 0xEF.toByte() && head[1] == 0xBB.toByte() && head[2] == 0xBF.toByte()) {
            textIdx = 3
        }
        while (textIdx < readLen) {
            val c = head[textIdx].toInt() and 0xFF
            if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) textIdx += 1 else break
        }
        if (textIdx < readLen) {
            val firstByte = head[textIdx].toInt() and 0xFF
            if (firstByte == '{'.code || firstByte == '['.code) {
                return ArchiveFileProbe(DetectedArchiveFormat.JSON, size, magicHex)
            }
            if (firstByte == '<'.code) {
                val snippet = String(head, textIdx, minOf(readLen - textIdx, 64), Charsets.US_ASCII).lowercase(Locale.US)
                if (snippet.startsWith("<!doctype") ||
                    snippet.startsWith("<html") ||
                    snippet.startsWith("<head") ||
                    snippet.startsWith("<body") ||
                    snippet.startsWith("<?xml") ||
                    snippet.startsWith("<error") ||
                    snippet.startsWith("<script")
                ) {
                    return ArchiveFileProbe(DetectedArchiveFormat.HTML_OR_XML, size, magicHex)
                }
            }
        }

        // 3. Scan first 1 MB for embedded PK\x03\x04 local header (preamble / SFX / wrapper prefix)
        val scanLimit = minOf(size, 1024L * 1024L)
        val zipOffset = findZipLocalHeaderOffset(input, head, readLen, scanLimit)
        if (zipOffset >= 0L) {
            return ArchiveFileProbe(
                format = if (zipOffset == 0L) DetectedArchiveFormat.ZIP else DetectedArchiveFormat.ZIP_WITH_PREAMBLE,
                sizeBytes = size,
                magicHex = magicHex,
                zipStartOffset = zipOffset,
            )
        }
        return ArchiveFileProbe(DetectedArchiveFormat.UNKNOWN, size, magicHex)
    }

    private fun findZipLocalHeaderOffset(
        input: FileInputStream, head: ByteArray, readLen: Int, maxScanBytes: Long,
    ): Long {
        var buffer = head
        var valid = readLen
        var position = readLen.toLong()
        while (true) {
            for (i in 0..(valid - 4)) {
                if (buffer[i] == 0x50.toByte() && buffer[i + 1] == 0x4B.toByte() &&
                    buffer[i + 2] == 0x03.toByte() && buffer[i + 3] == 0x04.toByte()
                ) return position - valid + i
            }
            if (position >= maxScanBytes) return -1L
            // A four-byte local header can span either the initial read or a scan block.
            val carry = minOf(3, valid)
            val next = if (buffer === head) ByteArray(32 * 1024) else buffer
            buffer.copyInto(next, 0, valid - carry, valid)
            val limit = minOf((next.size - carry).toLong(), maxScanBytes - position).toInt()
            val n = input.read(next, carry, limit)
            if (n <= 0) return -1L
            buffer = next
            valid = carry + n
            position += n
        }
    }

    fun formatArchiveDiagnostic(file: File, probe: ArchiveFileProbe = probeArchiveFile(file)): String {
        val rawName = file.name
        val dot = rawName.lastIndexOf('.')
        val ext = if (dot >= 0 && dot < rawName.length - 1) {
            rawName.substring(dot).lowercase(Locale.US).take(12).replace(Regex("""[^a-z0-9._-]"""), "")
        } else {
            "(none)"
        }
        return "ext=$ext size=${probe.sizeBytes} type=${probe.format.name.lowercase(Locale.US)} magic=${probe.magicHex}"
    }

    fun importFromAnyLocalFileDetailed(
        file: File,
        attachmentStore: AttachmentStore? = null,
        onProgress: ((Int, Int) -> Unit)? = null,
    ): ArchiveImportReport = importFromAnyLocalFileInternal(file, attachmentStore, onProgress, gzipDepth = 0)

    private fun importFromAnyLocalFileInternal(
        file: File,
        attachmentStore: AttachmentStore?,
        onProgress: ((Int, Int) -> Unit)?,
        gzipDepth: Int,
    ): ArchiveImportReport {
        val probe = probeArchiveFile(file)
        return when (probe.format) {
            DetectedArchiveFormat.EMPTY -> throw ArchiveImportUserException(
                userMessage = "所选文件为空（0 字节），可能尚未从云盘、微信或浏览器完整下载到本地。导出包本身可重复使用，请先完整下载后再导入。",
                technicalDetail = formatArchiveDiagnostic(file, probe),
            )
            DetectedArchiveFormat.HTML_OR_XML -> throw ArchiveImportUserException(
                userMessage = "所选文件实际是网页或错误提示页（常见于 DeepSeek 导出下载链接过期后被浏览器存为 .zip）。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。",
                technicalDetail = formatArchiveDiagnostic(file, probe),
            )
            DetectedArchiveFormat.RAR -> throw ArchiveImportUserException(
                userMessage = "暂不支持 RAR 压缩包，请导入原始 .zip 导出包，或解压后直接导入里面的 conversations.json。",
                technicalDetail = formatArchiveDiagnostic(file, probe),
            )
            DetectedArchiveFormat.SEVEN_ZIP -> throw ArchiveImportUserException(
                userMessage = "暂不支持 7z 压缩包，请导入原始 .zip 导出包，或解压后直接导入里面的 conversations.json。",
                technicalDetail = formatArchiveDiagnostic(file, probe),
            )
            DetectedArchiveFormat.JSON -> {
                if (probe.sizeBytes > MAX_SINGLE_ENTRY_BYTES) {
                    throw ArchiveImportUserException(
                        userMessage = "备份 JSON 文件体积超过安全上限（180 MB），请改用标准 ZIP 导出包导入。",
                        technicalDetail = formatArchiveDiagnostic(file, probe),
                    )
                }
                val bytes = file.readBytes()
                val (sessions, skipped, salvaged) = importFromJsonBytesWithSalvage(bytes)
                if (sessions.isNotEmpty()) {
                    onProgress?.invoke(sessions.size, 0)
                    ArchiveImportReport(
                        sessions = sessions,
                        skippedSessions = skipped,
                        skippedAttachments = 0,
                        recoveredFromTruncatedZip = salvaged,
                    )
                } else {
                    val trimmed = decodeUtf8NoBom(bytes).trim()
                    val isApiErrorJson = runCatching {
                        val obj = JSONObject(trimmed)
                        obj.has("error") || (obj.has("code") && (obj.has("msg") || obj.has("message")))
                    }.getOrDefault(false)
                    if (isApiErrorJson) {
                        throw ArchiveImportUserException(
                            userMessage = "所选文件是接口报错 JSON（常见于导出下载链接已过期），而非对话记录。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。",
                            technicalDetail = formatArchiveDiagnostic(file, probe),
                        )
                    }
                    throw ArchiveImportUserException(
                        userMessage = "未在该 JSON / .nuwa 文件中找到可识别的 DeepSeek 或 Nuwa 对话记录。",
                        technicalDetail = formatArchiveDiagnostic(file, probe),
                    )
                }
            }
            DetectedArchiveFormat.GZIP -> {
                if (gzipDepth >= 1) {
                    throw ArchiveImportUserException(
                        userMessage = "压缩包嵌套过深或格式异常，请确认文件为标准 DeepSeek / Nuwa 导出包。",
                        technicalDetail = formatArchiveDiagnostic(file, probe),
                    )
                }
                val tmp = File.createTempFile("nuwa_gunzip_", ".bin", file.parentFile)
                try {
                    FileInputStream(file).use { fis ->
                        GZIPInputStream(BufferedInputStream(fis), 16 * 1024).use { gz ->
                            FileOutputStream(tmp).use { out ->
                                val buf = ByteArray(16 * 1024)
                                var total = 0L
                                while (true) {
                                    val n = gz.read(buf)
                                    if (n <= 0) break
                                    total += n
                                    if (total > MAX_SINGLE_ENTRY_BYTES) {
                                        throw ArchiveImportUserException(
                                            userMessage = "解压后文件体积超过安全上限（180 MB）。",
                                            technicalDetail = formatArchiveDiagnostic(file, probe),
                                        )
                                    }
                                    out.write(buf, 0, n)
                                }
                            }
                        }
                    }
                    importFromAnyLocalFileInternal(tmp, attachmentStore, onProgress, gzipDepth = gzipDepth + 1)
                } catch (e: ArchiveImportUserException) {
                    throw e
                } catch (e: Exception) {
                    throw ArchiveImportUserException(
                        userMessage = "该 GZIP 压缩包已损坏或下载不完整，请重新下载完整导出包后再导入。",
                        technicalDetail = "${formatArchiveDiagnostic(file, probe)} | ${e.message}",
                        cause = e,
                    )
                } finally {
                    runCatching { tmp.delete() }
                }
            }
            DetectedArchiveFormat.ZIP, DetectedArchiveFormat.ZIP_WITH_PREAMBLE -> {
                importFromZipFileDetailed(file, attachmentStore, onProgress, zipStartOffset = probe.zipStartOffset)
            }
            DetectedArchiveFormat.UNKNOWN -> {
                throw ArchiveImportUserException(
                    userMessage = "无法识别该文件（既非完整 ZIP 压缩包，也不是 JSON / .nuwa 备份）。导出包本身可重复使用，请确认文件已完整下载，或直接使用「一键迁移」。",
                    technicalDetail = formatArchiveDiagnostic(file, probe),
                )
            }
        }
    }

    // MARK: - DeepSeek / Nuwa ZIP & JSON Importer

    /** Previewing a shared backup must yield under the same memory pressure as importing it. */
    suspend fun detectArchiveSessionsCount(file: File): Pair<Int?, Int?> {
        val context = currentCoroutineContext()
        context.ensureActive()
        val probe = probeArchiveFile(file)
        return try {
            when (probe.format) {
                DetectedArchiveFormat.JSON -> {
                    val count = when {
                        probe.sizeBytes > MAX_SINGLE_ENTRY_BYTES -> null
                        probe.sizeBytes >= HistoryJsonStream.STREAM_THRESHOLD ->
                            HistoryJsonStream(file).count { context.ensureActive() }
                        else -> importFromJsonBytes(file.readBytes()).size
                    }
                    count to null
                }
                DetectedArchiveFormat.ZIP -> ZipFile(file).use { zf ->
                    val layout = inspectImportZip(zf)
                    val legacy = layout.legacy
                    val count = when {
                        layout.sessions > 0 -> layout.sessions
                        legacy != null && (legacy.size >= HistoryJsonStream.STREAM_THRESHOLD || legacy.size < 0) ->
                            HistoryJsonStream(zf, legacy).count { context.ensureActive() }
                        legacy != null -> {
                            val body = readBoundedBytes(zf, legacy, MAX_SINGLE_ENTRY_BYTES)
                            JSONArray(decodeUtf8NoBom(body)).length()
                        }
                        layout.manifest -> 0
                        else -> null
                    }
                    count to layout.files
                }
                else -> null to null
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            context.ensureActive()
            null to null
        }
    }

    fun importFromZipFile(
        file: File,
        attachmentStore: AttachmentStore? = null,
        onProgress: ((Int, Int) -> Unit)? = null,
    ): List<ChatSession> = importFromZipFileDetailed(file, attachmentStore, onProgress).sessions

    fun importFromZipFileDetailed(
        file: File,
        attachmentStore: AttachmentStore? = null,
        onProgress: ((Int, Int) -> Unit)? = null,
        zipStartOffset: Long = 0L,
    ): ArchiveImportReport {
        val primary = if (zipStartOffset == 0L) {
            runCatching {
                ZipFile(file).use { zf ->
                    val scan = ZipLayoutScan()
                    val allEntries = files(zf).onEach(scan::add).toList()
                    val byPath = LinkedHashMap<String, ZipEntry>()
                    val prefix = scan.result().prefix
                    for (e in allEntries) {
                        val p = e.name.trimStart('/').removePrefix(prefix)
                        if (p.isNotEmpty()) byPath[p] = e
                    }

                    // 1. Extract embedded images first into content-addressed local files
                    val savedImageByZipPath = HashMap<String, String>()
                    var attachCount = 0
                    var skippedAttachments = 0
                    if (attachmentStore != null) {
                        for ((path, entry) in byPath) {
                            if (path.startsWith("chat_sessions/") && path.contains("_files/")) {
                                val ok = runCatching {
                                    val bytes = readBoundedBytes(zf, entry, 64L * 1024L * 1024L)
                                    if (bytes.isNotEmpty()) {
                                        val localName = attachmentStore.saveImageContentAddressed(bytes, path.substringAfterLast('/'))
                                        savedImageByZipPath[path] = localName
                                        attachCount += 1
                                        true
                                    } else false
                                }.getOrDefault(false)
                                if (!ok) skippedAttachments += 1
                            }
                        }
                    }

                    // 2. DeepSeek/Nuwa v3 chat_sessions/*.json
                    val sessionPaths = byPath.keys.filter { it.startsWith("chat_sessions/") && it.endsWith(".json") }.sorted()
                    if (sessionPaths.isNotEmpty()) {
                        val out = mutableListOf<ChatSession>()
                        var skippedSessions = 0
                        for (path in sessionPaths) {
                            val entry = byPath[path] ?: continue
                            val raw = runCatching { decodeUtf8NoBom(readBoundedBytes(zf, entry, MAX_SINGLE_ENTRY_BYTES)) }.getOrNull()
                            if (raw == null) {
                                skippedSessions += 1
                                continue
                            }
                            val parsed = runCatching { parseDeepSeekSessionJson(JSONObject(raw), savedImageByZipPath) }.getOrNull()
                            if (parsed != null) {
                                out.add(parsed)
                                onProgress?.invoke(out.size, attachCount)
                            } else {
                                skippedSessions += 1
                            }
                        }
                        if (out.isNotEmpty()) {
                            return@use ArchiveImportReport(out, skippedSessions, skippedAttachments, false)
                        }
                    }

                    // 3. Official DeepSeek legacy conversations.json
                    byPath["conversations.json"]?.let { entry ->
                        val bytes = readBoundedBytes(zf, entry, MAX_SINGLE_ENTRY_BYTES)
                        val (sessions, skipped, salvagedJson) = importFromJsonBytesWithSalvage(bytes, savedImageByZipPath)
                        onProgress?.invoke(sessions.size, attachCount)
                        if (sessions.isNotEmpty()) {
                            return@use ArchiveImportReport(sessions, skipped, skippedAttachments, salvagedJson)
                        }
                    }

                    // 4. Fallback: any single JSON file inside zip
                    for ((path, entry) in byPath) {
                        if (path.endsWith(".json") && path != "manifest.json" && path != "chat_session_index.json" && !path.startsWith("yejian")) {
                            val bytes = runCatching { readBoundedBytes(zf, entry, MAX_SINGLE_ENTRY_BYTES) }.getOrNull() ?: continue
                            val (sessions, skipped, salvagedJson) = runCatching { importFromJsonBytesWithSalvage(bytes, savedImageByZipPath) }
                                .getOrDefault(Triple(emptyList<ChatSession>(), 0, false))
                            if (sessions.isNotEmpty()) {
                                onProgress?.invoke(sessions.size, attachCount)
                                return@use ArchiveImportReport(sessions, skipped, skippedAttachments, salvagedJson)
                            }
                        }
                    }
                    throw ArchiveImportUserException("未在压缩包中找到可识别的 DeepSeek / Nuwa 对话记录")
                }
            }
        } else {
            Result.failure(ZipException("zip preamble offset=$zipStartOffset"))
        }
        primary.onSuccess { return it }

        // Sequential ZipInputStream salvage fallback when the ZIP central directory / tail is truncated,
        // has >64KB trailing garbage (e.g. overwritten file), or carries a preamble prefix!
        val salvaged = runCatching { salvageTruncatedZip(file, attachmentStore, onProgress, zipStartOffset) }.getOrNull()
        if (salvaged != null && salvaged.sessions.isNotEmpty()) {
            return salvaged
        }

        val err = primary.exceptionOrNull()
        if (err is ArchiveImportUserException) throw err
        val rawMsg = err?.message.orEmpty()
        if (err is ZipException || rawMsg.contains("zip", ignoreCase = true) || rawMsg.contains("END header", ignoreCase = true)) {
            throw ArchiveImportUserException(
                userMessage = "该导出压缩包不完整或已损坏（无法读取压缩包目录，常见于下载中断、云盘未完整拉取或文件被截断）。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。",
                technicalDetail = "${formatArchiveDiagnostic(file)} | $rawMsg",
                cause = err,
            )
        }
        throw ArchiveImportUserException(
            userMessage = rawMsg.ifBlank { "未在压缩包中找到可识别的 DeepSeek / Nuwa 对话记录" },
            technicalDetail = "${formatArchiveDiagnostic(file)} | $rawMsg",
            cause = err,
        )
    }

    private fun salvageTruncatedZip(
        file: File,
        attachmentStore: AttachmentStore?,
        onProgress: ((Int, Int) -> Unit)?,
        zipStartOffset: Long = 0L,
    ): ArchiveImportReport {
        val rawSessionJsons = LinkedHashMap<String, String>()
        var conversationsBytes: ByteArray? = null
        val fallbackJsonEntries = LinkedHashMap<String, ByteArray>()
        val savedImageByPath = HashMap<String, String>()
        var attachCount = 0
        var skippedAttachments = 0
        var skippedSessions = 0

        FileInputStream(file).use { fis ->
            if (zipStartOffset > 0L) {
                var remaining = zipStartOffset
                while (remaining > 0L) {
                    val skipped = fis.skip(remaining)
                    if (skipped <= 0L) break
                    remaining -= skipped
                }
            }
            BufferedInputStream(fis, 32 * 1024).use { rawIn ->
                ZipInputStream(rawIn).use { zis ->
                    while (true) {
                        val entry = runCatching { zis.nextEntry }.getOrNull() ?: break
                        if (entry.isDirectory || entry.name.contains("__MACOSX") || entry.name.endsWith(".DS_Store")) continue
                        val normalized = entry.name.replace('\\', '/').trimStart('/')
                        // Preserve already-inflated bytes even if EOFException / ZipException strikes mid-entry
                        // (crucial for recovering 99% of a truncated single-file DeepSeek conversations.json!).
                        val out = ByteArrayOutputStream()
                        val buf = ByteArray(16 * 1024)
                        var total = 0L
                        var entryTruncated = false
                        try {
                            while (true) {
                                val n = zis.read(buf)
                                if (n <= 0) break
                                total += n
                                if (total > MAX_SINGLE_ENTRY_BYTES) {
                                    entryTruncated = true
                                    break
                                }
                                out.write(buf, 0, n)
                            }
                        } catch (_: Exception) {
                            entryTruncated = true
                        }
                        val bytes = out.toByteArray()
                        if (bytes.isEmpty()) {
                            if (normalized.contains("_files/")) skippedAttachments += 1
                            else if (normalized.endsWith(".json")) skippedSessions += 1
                            if (entryTruncated) break
                            continue
                        }
                        val baseName = normalized.substringAfterLast('/').lowercase(Locale.US)
                        when {
                            normalized.contains("chat_sessions/") && normalized.contains("_files/") -> {
                                if (!entryTruncated && attachmentStore != null) {
                                    val rel = "chat_sessions/" + normalized.substringAfter("chat_sessions/")
                                    val saved = runCatching {
                                        attachmentStore.saveImageContentAddressed(bytes, rel.substringAfterLast('/'))
                                    }.getOrNull()
                                    if (saved != null) {
                                        savedImageByPath[rel] = saved
                                        attachCount += 1
                                    } else {
                                        skippedAttachments += 1
                                    }
                                } else if (entryTruncated) {
                                    skippedAttachments += 1
                                }
                            }
                            normalized.contains("chat_sessions/") && normalized.endsWith(".json", ignoreCase = true) -> {
                                val rel = "chat_sessions/" + normalized.substringAfter("chat_sessions/")
                                rawSessionJsons[rel] = decodeUtf8NoBom(bytes)
                            }
                            baseName == "conversations.json" -> {
                                conversationsBytes = bytes
                            }
                            normalized.endsWith(".json", ignoreCase = true) &&
                                baseName != "manifest.json" &&
                                baseName != "chat_session_index.json" &&
                                !baseName.startsWith("yejian") &&
                                !normalized.startsWith("yejian/") -> {
                                fallbackJsonEntries[normalized] = bytes
                            }
                        }
                        if (entryTruncated) break
                    }
                }
            }
        }

        val out = mutableListOf<ChatSession>()
        for ((_, raw) in rawSessionJsons) {
            val parsed = runCatching { parseDeepSeekSessionJson(JSONObject(raw), savedImageByPath) }.getOrNull()
            if (parsed != null) {
                out.add(parsed)
                onProgress?.invoke(out.size, attachCount)
            } else {
                skippedSessions += 1
            }
        }
        if (out.isEmpty() && conversationsBytes != null) {
            val (legacy, skipped, _) = runCatching { importFromJsonBytesWithSalvage(conversationsBytes!!, savedImageByPath) }
                .getOrDefault(Triple(emptyList<ChatSession>(), 1, true))
            out.addAll(legacy)
            skippedSessions += skipped
            onProgress?.invoke(out.size, attachCount)
        }
        if (out.isEmpty() && fallbackJsonEntries.isNotEmpty()) {
            for ((_, bytes) in fallbackJsonEntries) {
                val (extra, skipped, _) = runCatching { importFromJsonBytesWithSalvage(bytes, savedImageByPath) }
                    .getOrDefault(Triple(emptyList<ChatSession>(), 0, true))
                if (extra.isNotEmpty()) {
                    out.addAll(extra)
                    skippedSessions += skipped
                    onProgress?.invoke(out.size, attachCount)
                    break
                }
            }
        }
        return ArchiveImportReport(
            sessions = out,
            skippedSessions = skippedSessions,
            skippedAttachments = skippedAttachments,
            recoveredFromTruncatedZip = true,
        )
    }

    private fun decodeUtf8NoBom(bytes: ByteArray): String {
        val offset = if (bytes.size >= 3 &&
            bytes[0] == 0xEF.toByte() &&
            bytes[1] == 0xBB.toByte() &&
            bytes[2] == 0xBF.toByte()
        ) 3 else 0
        return String(bytes, offset, bytes.size - offset, Charsets.UTF_8)
    }

    fun importFromJsonBytes(
        bytes: ByteArray,
        savedImageByZipPath: Map<String, String> = emptyMap(),
    ): List<ChatSession> = importFromJsonBytesWithStats(bytes, savedImageByZipPath).first

    fun importFromJsonBytesWithStats(
        bytes: ByteArray,
        savedImageByZipPath: Map<String, String> = emptyMap(),
    ): Pair<List<ChatSession>, Int> {
        val (sessions, skipped, _) = importFromJsonBytesWithSalvage(bytes, savedImageByZipPath)
        return sessions to skipped
    }

    /**
     * Parses DeepSeek / Nuwa JSON backups (UTF-8 BOM safe) and automatically salvages complete
     * top-level session objects from a truncated JSON array (`[ {...}, {...}, <cut off>`).
     * Returns `(sessions, skippedCount, wasSalvagedFromTruncatedJson)`.
     */
    fun importFromJsonBytesWithSalvage(
        bytes: ByteArray,
        savedImageByZipPath: Map<String, String> = emptyMap(),
    ): Triple<List<ChatSession>, Int, Boolean> {
        val raw = decodeUtf8NoBom(bytes).trim()
        if (raw.isEmpty()) return Triple(emptyList(), 0, false)
        if (raw.startsWith("[")) {
            val strict = runCatching {
                val arr = JSONArray(raw)
                val out = mutableListOf<ChatSession>()
                var skipped = 0
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i)
                    val parsed = o?.let { runCatching { parseDeepSeekSessionJson(it, savedImageByZipPath) }.getOrNull() }
                    if (parsed != null) out.add(parsed) else skipped += 1
                }
                Triple(out as List<ChatSession>, skipped, false)
            }.getOrNull()
            if (strict != null) return strict

            // Truncated JSON array salvage (e.g. incomplete conversations.json download!)
            val (rescued, skipped) = salvageTruncatedJsonObjectArray(raw, savedImageByZipPath)
            if (rescued.isNotEmpty()) {
                return Triple(rescued, skipped + 1, true)
            }
            return Triple(emptyList(), 1, false)
        }
        val strictObj = runCatching {
            val obj = JSONObject(raw)
            obj.optJSONArray("sessions")?.let { arr ->
                val out = mutableListOf<ChatSession>()
                var skipped = 0
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i)
                    val parsed = o?.let { runCatching { parseDeepSeekSessionJson(it, savedImageByZipPath) }.getOrNull() }
                    if (parsed != null) out.add(parsed) else skipped += 1
                }
                return@runCatching Triple(out as List<ChatSession>, skipped, false)
            }
            if (obj.has("messages") || obj.has("mapping")) {
                val single = parseDeepSeekSessionJson(obj, savedImageByZipPath)
                if (single.messages.isNotEmpty() || obj.optString("title").isNotBlank()) {
                    return@runCatching Triple(listOf(single), 0, false)
                }
            }
            Triple(emptyList<ChatSession>(), 1, false)
        }.getOrNull()
        if (strictObj != null) return strictObj

        // Also handle truncated `{"sessions":[ {...}, {...}, <cut off>` wrapper!
        val sessionsKeyIdx = raw.indexOf("\"sessions\"")
        if (sessionsKeyIdx >= 0) {
            val arrStart = raw.indexOf('[', sessionsKeyIdx)
            if (arrStart >= 0) {
                val (rescued, skipped) = salvageTruncatedJsonObjectArray(raw.substring(arrStart), savedImageByZipPath)
                if (rescued.isNotEmpty()) {
                    return Triple(rescued, skipped + 1, true)
                }
            }
        }
        return Triple(emptyList(), 1, false)
    }

    /**
     * Linear O(N) bracket-balanced scanner extracting every complete top-level `{...}` session object
     * before the truncation point inside a broken JSON array.
     */
    private fun salvageTruncatedJsonObjectArray(
        rawArrayText: String,
        savedImageByZipPath: Map<String, String>,
    ): Pair<List<ChatSession>, Int> {
        val out = mutableListOf<ChatSession>()
        var skipped = 0
        var inString = false
        var escaped = false
        var depth = 0
        var objStart = -1
        val len = rawArrayText.length
        for (i in 0 until len) {
            val ch = rawArrayText[i]
            if (inString) {
                if (escaped) {
                    escaped = false
                } else if (ch == '\\') {
                    escaped = true
                } else if (ch == '"') {
                    inString = false
                }
                continue
            }
            when (ch) {
                '"' -> inString = true
                '{' -> {
                    if (depth == 0) objStart = i
                    depth += 1
                }
                '}' -> {
                    if (depth > 0) {
                        depth -= 1
                        if (depth == 0 && objStart >= 0) {
                            val slice = rawArrayText.substring(objStart, i + 1)
                            val parsed = runCatching {
                                parseDeepSeekSessionJson(JSONObject(slice), savedImageByZipPath)
                            }.getOrNull()
                            if (parsed != null) out.add(parsed) else skipped += 1
                            objStart = -1
                        }
                    }
                }
            }
        }
        return out to skipped
    }

    // MARK: - Protected Incremental Merge Rules 1–4 (Bit-identical Dual FNV-1a)

    fun mergeSessions(
        incoming: List<ChatSession>,
        existing: List<ChatSession>,
        loadExisting: (ChatSession) -> ChatSession,
    ): MergeSessionsResult = mergeSessionBatch(incoming, existing, { null }, loadExisting)

    /** A streamed import supplies the previously committed branches only on actual divergence. */
    internal fun mergeSessionBatch(
        incoming: List<ChatSession>,
        existing: List<ChatSession>,
        previousBranch: (id: String) -> ChatSession?,
        loadExisting: (ChatSession) -> ChatSession,
    ): MergeSessionsResult {
        val merged = existing.toMutableList()
        val existingById = HashMap<String, Int>(existing.size * 2)
        existing.forEachIndexed { idx, s -> existingById[s.id] = idx }

        var added = 0
        var updated = 0
        var skipped = 0
        var branched = 0
        var focusId: String? = null
        val changed = LinkedHashSet<String>()

        fun materialize(s: ChatSession): ChatSession {
            val loaded = if (s.hasLoadedMessages) s else loadExisting(s)
            check(loaded.hasLoadedMessages && loaded.id == s.id) { "本地对话正文读取失败，已取消合并，原记录未改动" }
            return loaded
        }

        incomingLoop@ for (itemRaw in incoming) {
            require(itemRaw.hasLoadedMessages) { "导入记录缺少正文，已取消合并" }
            // Callers can also supply sessions directly. A new row bypasses path matching,
            // so enforce the same identity constraints as a strict database read here.
            require(itemRaw.id.isNotBlank()) { "对话标识为空，已取消合并" }
            val messageIds = HashSet<String>(itemRaw.messages.size)
            require(itemRaw.messages.all { it.id.isNotBlank() && messageIds.add(it.id) }) {
                "存在空白或重复消息标识，已取消合并"
            }
            val item = itemRaw.normalizedTree()
            val idx = existingById[item.id]
            if (idx == null) {
                existingById[item.id] = merged.size
                merged.add(item)
                added += 1
                focusId = item.id
                changed.add(item.id)
                continue
            }

            val local = materialize(merged[idx]).normalizedTree()
            val localKeys = messagePathKeys(local)
            val incomingKeys = messagePathKeys(item)
            val localPaths = localKeys.values.groupingBy { it }.eachCount()
            val incomingPaths = incomingKeys.values.groupingBy { it }.eachCount()
            val localHasExtra = localPaths.any { (k, count) -> count > (incomingPaths[k] ?: 0) }
            val incomingHasExtra = incomingPaths.any { (k, count) -> count > (localPaths[k] ?: 0) }

            if (!incomingHasExtra) {
                // Rules 1 & 2: Local identical or strictly ahead -> skip without overwriting
                skipped += 1
                if (focusId == null) focusId = local.id
                continue
            }

            val extended = if (!localHasExtra) extendLocalTree(local, item, localKeys, incomingKeys) else null
            if (extended != null) {
                // Reuse local nodes, including IDs referenced by summaries, usage and local file bindings.
                val nextTitle = item.title.trim().ifEmpty { local.title }
                val nextPinned = local.isPinned || item.isPinned
                val nextPinnedAt = if (nextPinned) (local.pinnedAt ?: item.pinnedAt ?: item.updatedAt) else null
                merged[idx] = extended.copy(
                    title = nextTitle,
                    updatedAt = maxOf(local.updatedAt, item.updatedAt),
                    isPinned = nextPinned,
                    pinnedAt = nextPinnedAt,
                    hasLoadedMessages = true,
                )
                updated += 1
                focusId = local.id
                changed.add(local.id)
                continue
            }

            // Rule 4. Resolve only branches scoped to this source ID. A renamed
            // branch is still a match. Never overwrite a collision, an edited
            // branch, or a legacy random-ID chat with a similar title.
            var attempt = 0
            var branchId: String
            while (true) {
                branchId = ArchiveSessionIdentity.branch(item, attempt++)
                val candidate = existingById[branchId]?.let { merged[it] } ?: previousBranch(branchId) ?: break
                check(candidate.id == branchId) { "分支标识与本地正文不匹配" }
                val paths = messagePathKeys(materialize(candidate)).values.groupingBy { it }.eachCount()
                if (incomingPaths.all { (key, count) -> (paths[key] ?: 0) >= count }) {
                    skipped += 1
                    if (focusId == null) focusId = branchId
                    continue@incomingLoop
                }
            }

            merged[idx] = local.copy(title = withBranchPrefix(local.title, "N分支·"), hasLoadedMessages = true)
            val incomingBranched = item.copy(
                id = branchId,
                title = withBranchPrefix(item.title, "D分支·"),
                hasLoadedMessages = true,
            )
            existingById[incomingBranched.id] = merged.size
            merged.add(incomingBranched)
            branched += 1
            focusId = incomingBranched.id
            changed.add(local.id)
            changed.add(incomingBranched.id)
        }

        return MergeSessionsResult(
            mergedSessions = merged,
            changedIds = changed,
            outcome = SessionImportOutcome(added, updated, skipped, branched, focusId),
        )
    }

    fun buildSessionPathSignatures(session: ChatSession): Set<String> = messagePathKeys(session).values.toHashSet()

    private fun messagePathKeys(session: ChatSession): Map<String, String> {
        val norm = session.normalizedTree()
        val byId = HashMap<String, ChatMessage>(norm.messages.size * 2)
        for (m in norm.messages) if (m.id !in byId) byId[m.id] = m
        val memo = HashMap<String, String>(norm.messages.size * 2)

        for (start in norm.messages) {
            if (start.id in memo) continue
            val chain = mutableListOf<ChatMessage>()
            val visiting = HashSet<String>()
            var cur: ChatMessage? = start
            while (cur != null && cur.id !in memo && visiting.add(cur.id)) {
                chain.add(cur)
                cur = cur.parentId?.let { byId[it] }
            }
            var parentSig = cur?.let { memo[it.id] } ?: "ROOT"
            for (node in chain.asReversed()) {
                val sig = hashStep(parentSig, messageSignature(node))
                memo[node.id] = sig
                parentSig = sig
            }
        }
        require(memo.size == norm.messages.size) { "存在重复消息标识，已取消合并" }
        return memo
    }

    internal fun hashStep(seed: String, text: String): String {
        var h1 = 0x811c9dc5u
        var h2 = 0x01000193u
        for (ch in seed) {
            val c = ch.code.toUInt()
            h1 = (h1 xor c) * 0x01000193u
            h2 = (h2 xor (c + 17u)) * 0x85ebca6bu
        }
        h1 = (h1 xor 0x3eu) * 0x01000193u
        h2 = (h2 xor 0x3eu) * 0x85ebca6bu
        for (ch in text) {
            val c = ch.code.toUInt()
            h1 = (h1 xor c) * 0x01000193u
            h2 = (h2 xor (c + 31u)) * 0x85ebca6bu
        }
        // Avoid Formatter and its temporary objects on every node of a large re-import.
        return buildString(16) {
            for (shift in 28 downTo 0 step 4) append("0123456789abcdef"[h1.toInt() ushr shift and 15])
            for (shift in 28 downTo 0 step 4) append("0123456789abcdef"[h2.toInt() ushr shift and 15])
        }
    }

    private fun messageSignature(msg: ChatMessage): String = if (msg.role == "user") {
        val files = msg.files.joinToString(",") { "${it.name.length}:${it.name}:${it.size}" }
        "U:${msg.content.length}:${msg.content}|$files"
    } else {
        val joined = msg.blocks.filterIsInstance<ReplyBlock.Text>().joinToString("\n") { it.text }.ifEmpty { msg.content }
        "${msg.role}:$joined"
    }

    private fun withBranchPrefix(title: String, prefix: String): String {
        val clean = title.trim()
            .removePrefix("N分支·")
            .removePrefix("D分支·")
            .trim()
            .ifEmpty { "未命名对话" }
        return "$prefix$clean"
    }

    // ZIP v3 assigns numeric IDs. Matching a filename globally can silently attach a file
    // from a different turn. Only extend a tree with an unambiguous, parent-preserving map.
    private fun extendLocalTree(
        local: ChatSession, incoming: ChatSession,
        localKeys: Map<String, String>, incomingKeys: Map<String, String>,
    ): ChatSession? {
        val candidates = incoming.messages.groupBy { incomingKeys.getValue(it.id) }
        val retained = HashMap<String, ChatMessage>()
        for (old in local.messages) {
            val matches = candidates[localKeys.getValue(old.id)] ?: return null
            val match = matches.singleOrNull() ?: matches.singleOrNull { it.id == old.id } ?: return null
            if (messageSignature(match) != messageSignature(old) || retained.put(match.id, old) != null) return null
        }
        val reserved = localKeys.keys.toMutableSet()
        val remap = incoming.messages.associate { node ->
            val id = retained[node.id]?.id ?: if (reserved.add(node.id)) node.id else UUID.randomUUID().toString()
            node.id to id
        }
        val messages = incoming.messages.map { node ->
            val old = retained[node.id]
            val parent = node.parentId?.let { remap[it] ?: return null }
            if (old != null && old.parentId != parent) return null
            val source = old ?: node
            val files = if (old == null) node.files else old.files.mapIndexed { index, file ->
                val restored = node.files[index]
                if (file.localFileName == null && restored.localFileName != null && file.id == restored.id)
                    file.copy(localFileName = restored.localFileName, mimeType = restored.mimeType)
                else file
            }
            source.copy(
                id = remap.getValue(node.id), parentId = parent,
                selectedChildId = node.selectedChildId?.let { remap[it] ?: return null }, files = files,
            )
        }
        return local.copy(rootMessageId = incoming.rootMessageId?.let(remap::get), messages = messages)
    }

    // MARK: - Share Link & Direct ZIP URL Importer

    internal suspend fun withShareInput(
        rawInput: String,
        cache: File,
        attachmentStore: AttachmentStore,
        onStage: (String) -> Unit,
        consume: suspend (HistoryImportSource) -> Unit,
    ) = withContext(Dispatchers.IO) {
        suspend fun acceptShare(id: String) = consume(HistoryImportSource.of(listOf(fetchShareSession(id))))

        val shareId = extractShareId(rawInput)
        if (shareId != null) {
            onStage("正在获取分享对话...")
            return@withContext acceptShare(shareId)
        }
        val urlMatch = Regex("""https?://[^\s<>"'`）)】》]+""").find(rawInput)
            ?: throw IllegalStateException("未识别到有效的 DeepSeek 分享链接或导出包地址")
        val targetUrl = urlMatch.value.trimEnd('.', ',', ';', ':', '!', '?', '。', '，', '；', '：', '！', '？')
        onStage("正在下载链接内容...")
        val req = Request.Builder()
            .url(targetUrl)
            .header("User-Agent", SHARE_BROWSER_USER_AGENT)
            .header("Accept", "*/*")
            .get()
            .build()
        httpClient.newCall(req).execute().use { res ->
            val finalUrl = res.request.url.toString()
            extractShareId(finalUrl)?.let { id ->
                onStage("正在获取分享对话...")
                return@withContext acceptShare(id)
            }
            if (res.code in setOf(403, 404, 410)) {
                throw IllegalStateException("链接已失效或已过期（HTTP ${res.code}）")
            }
            if (!res.isSuccessful) {
                throw IllegalStateException("下载失败（HTTP ${res.code}）")
            }
            val body = res.body ?: throw IllegalStateException("链接内容为空")
            val tmp = File.createTempFile("nuwa-url-import-", ".download", cache)
            try {
                var totalRead = 0L
                val magic = ByteArray(4)
                var magicFilled = 0
                body.byteStream().use { ins ->
                    FileOutputStream(tmp).use { out ->
                        val buf = ByteArray(32 * 1024)
                        while (true) {
                            val r = ins.read(buf)
                            if (r <= 0) break
                            totalRead += r
                            if (totalRead > MAX_REMOTE_ARCHIVE_BYTES) {
                                throw IllegalStateException("远程备份包超过 512 MB 上限")
                            }
                            if (magicFilled < 4) {
                                val copyLen = minOf(4 - magicFilled, r)
                                System.arraycopy(buf, 0, magic, magicFilled, copyLen)
                                magicFilled += copyLen
                            }
                            out.write(buf, 0, r)
                        }
                    }
                }
                if (totalRead <= 0L) throw IllegalStateException("链接内容为空")
                val isZip = magicFilled >= 4 && magic[0] == 0x50.toByte() && magic[1] == 0x4B.toByte() &&
                    (magic[2] == 0x03.toByte() || magic[2] == 0x05.toByte())
                if (isZip) {
                    onStage("正在解析对话压缩包...")
                    return@withContext HistoryImportSource.withFile(tmp, cache, attachmentStore, { count, _ ->
                        onStage("正在读取备份（$count 条对话）")
                    }, consume)
                }
                if (totalRead <= 512 * 1024) {
                    val html = tmp.readBytes().toString(Charsets.UTF_8)
                    extractShareId(html)?.let { id ->
                        onStage("正在获取分享对话...")
                        return@withContext acceptShare(id)
                    }
                }
            } finally {
                runCatching { tmp.delete() }
            }
            throw IllegalStateException("该链接不是有效的 DeepSeek 分享链接或对话备份包")
        }
    }

    private fun extractShareId(input: String): String? {
        Regex("""(?:https?://)?(?:[a-z0-9-]+\.)*deepseek\.com/(?:a/chat/s|share)/([A-Za-z0-9_-]{4,64})""", RegexOption.IGNORE_CASE)
            .find(input)?.let { return it.groupValues[1] }
        val trimmed = input.trim()
        if (Regex("""^[A-Za-z0-9_-]{8,64}$""").matches(trimmed)) return trimmed
        return null
    }

    private fun fetchShareSession(shareId: String): ChatSession {
        val encodedId = java.net.URLEncoder.encode(shareId, "UTF-8")
        val url = "https://chat.deepseek.com/api/v0/share/content?share_id=$encodedId"
        val referer = "https://chat.deepseek.com/share/$encodedId"
        var lastCode = 0
        for (attempt in 0..1) {
            val req = Request.Builder()
                .url(url)
                .header("Accept", "application/json, text/plain, */*")
                .header("User-Agent", SHARE_BROWSER_USER_AGENT)
                .header("Referer", referer)
                .header("Accept-Language", "zh-CN,zh;q=0.9,en;q=0.8")
                .get()
                .build()
            httpClient.newCall(req).execute().use { res ->
                lastCode = res.code
                if (res.code in setOf(429, 502, 503, 504) && attempt == 0) {
                    Thread.sleep(1200L)
                    return@use
                }
                if (!res.isSuccessful) throw IllegalStateException("获取分享内容失败（HTTP ${res.code}）")
                val root = JSONObject(res.body?.string().orEmpty())
                val data = root.optJSONObject("data")
                if (root.optInt("code", -1) != 0 || data == null || data.optInt("biz_code", -1) != 0) {
                    throw IllegalStateException(data?.optString("biz_msg")?.takeIf { it.isNotBlank() } ?: "分享链接已失效或无法访问")
                }
                val biz = data.optJSONObject("biz_data") ?: throw IllegalStateException("分享数据为空")
                val session = parseDeepSeekSessionJson(biz, emptyMap())
                val genericTitles = setOf("", "Shared Conversation", "来自分享的对话")
                val resolvedTitle = if (session.title.trim() in genericTitles) {
                    val userMsgs = session.visibleMessages().filter { it.role == "user" }
                    val firstPrompt = userMsgs.firstOrNull { it.content.isNotBlank() }?.content
                        ?.replace(Regex("""\s+"""), " ")?.trim()?.take(28)
                    val firstFile = userMsgs.firstOrNull { it.files.isNotEmpty() }?.files?.firstOrNull()?.name
                        ?.trim()?.take(28)
                    firstPrompt?.takeIf { it.isNotEmpty() }
                        ?: firstFile?.takeIf { it.isNotEmpty() }
                        ?: "分享导入的对话"
                } else session.title
                return session.copy(id = UUID.randomUUID().toString(), title = resolvedTitle)
            }
        }
        throw IllegalStateException("获取分享内容失败（HTTP $lastCode）")
    }

    // MARK: - Internal Helpers

    private fun numberMessagesIterative(messages: List<ChatMessage>): Pair<List<ChatMessage>, Map<String, Int>> {
        val indexById = HashMap<String, Int>(messages.size * 2)
        messages.forEachIndexed { idx, m ->
            require(indexById.put(m.id, idx) == null) { "对话含重复消息标识，已跳过导出" }
        }
        val ids = HashMap<String, Int>(messages.size * 2)
        val ordered = ArrayList<ChatMessage>(messages.size)
        for (start in messages) {
            if (start.id in ids) continue
            val chain = mutableListOf<ChatMessage>()
            val visiting = HashSet<String>()
            var cur: ChatMessage? = start
            while (cur != null && cur.id !in ids && visiting.add(cur.id)) {
                chain.add(cur)
                cur = cur.parentId?.let { indexById[it] }?.let { messages[it] }
            }
            for (node in chain.asReversed()) {
                if (node.id !in ids) {
                    ordered.add(node)
                    ids[node.id] = ordered.size
                }
            }
        }
        return ordered to ids
    }

    private fun exportAssistantFragments(msg: ChatMessage): List<JSONObject> {
        if (msg.blocks.isEmpty()) {
            val out = mutableListOf<JSONObject>()
            if (msg.reasoning.isNotEmpty()) {
                out.add(JSONObject().apply {
                    put("type", "THINK")
                    put("content", msg.reasoning)
                    if (msg.thinkingSeconds != null) put("elapsed_secs", msg.thinkingSeconds)
                })
            }
            if (msg.content.isNotEmpty()) {
                out.add(JSONObject().put("type", "RESPONSE").put("content", msg.content))
            }
            return out
        }
        val resultsByToolId = HashMap<String, ReplyBlock>()
        for (b in msg.blocks) {
            when (b) {
                is ReplyBlock.WebSearchResult -> resultsByToolId[b.toolUseId] = b
                is ReplyBlock.WebFetchResult -> resultsByToolId[b.toolUseId] = b
                else -> Unit
            }
        }
        val frags = mutableListOf<JSONObject>()
        for (b in msg.blocks) {
            when (b) {
                is ReplyBlock.Thinking -> if (b.text.isNotEmpty()) {
                    val secs = b.elapsedSeconds ?: if (b.startedAtMs != null && b.endedAtMs != null) {
                        (b.endedAtMs - b.startedAtMs) / 1000.0
                    } else null
                    frags.add(JSONObject().apply {
                        put("type", "THINK")
                        put("content", b.text)
                        put("elapsed_secs", secs ?: JSONObject.NULL)
                    })
                }
                is ReplyBlock.Text -> if (b.text.isNotEmpty()) {
                    frags.add(JSONObject().put("type", if (b.isTemplate) "TEMPLATE_RESPONSE" else "RESPONSE").put("content", b.text))
                }
                is ReplyBlock.ServerToolUse -> {
                    val res = resultsByToolId[b.info.id]
                    when (b.info.action) {
                        "search" -> {
                            val sr = res as? ReplyBlock.WebSearchResult
                            val status = when {
                                sr == null -> "WIP"
                                sr.errorCode != null -> "FAILED"
                                else -> "FINISHED"
                            }
                            val resArr = JSONArray()
                            sr?.items?.forEach { item ->
                                resArr.put(JSONObject().apply {
                                    put("url", item.url)
                                    put("title", item.title)
                                    put("snippet", item.snippet ?: "")
                                    put("published_at", item.pageAge ?: JSONObject.NULL)
                                    put("site_name", item.siteName ?: JSONObject.NULL)
                                    put("site_icon", item.siteIcon ?: JSONObject.NULL)
                                })
                            }
                            frags.add(JSONObject().apply {
                                put("type", "TOOL_SEARCH")
                                put("queries", JSONArray(b.info.queries))
                                put("status", status)
                                put("results", resArr)
                            })
                        }
                        "read_link" -> {
                            val fr = res as? ReplyBlock.WebFetchResult
                            val sig = fr?.signature?.trim()
                            if (!sig.isNullOrEmpty()) {
                                val r = JSONObject().put("title", fr.result.title ?: JSONObject.NULL).put("signature", sig)
                                (fr.result.url ?: b.info.url)?.takeIf { it.isNotBlank() }?.let { r.put("url", it) }
                                frags.add(JSONObject().put("type", "READ_LINK").put("results", JSONArray().put(r)))
                            }
                        }
                        "find_in_page" -> {
                            val fr = res as? ReplyBlock.WebFetchResult
                            val status = when {
                                fr == null -> "WIP"
                                fr.result.errorCode == null -> "FINISHED"
                                else -> "FAILED"
                            }
                            frags.add(JSONObject().put("type", "TOOL_FIND").put("status", status).put("pattern", b.info.pattern ?: ""))
                        }
                        else -> {
                            val fr = res as? ReplyBlock.WebFetchResult
                            val status = when {
                                fr == null -> "WIP"
                                fr.result.errorCode == null -> "FINISHED"
                                else -> "FAILED"
                            }
                            frags.add(JSONObject().apply {
                                put("type", "TOOL_OPEN")
                                put("status", status)
                                put("url", fr?.result?.url ?: b.info.url ?: JSONObject.NULL)
                                put("title", fr?.result?.title ?: JSONObject.NULL)
                                put("snippet", if (status == "FINISHED") "" else JSONObject.NULL)
                                put("site_name", JSONObject.NULL)
                                put("published_at", fr?.result?.publishedAt ?: JSONObject.NULL)
                            })
                        }
                    }
                }
                else -> Unit
            }
        }
        return frags
    }

    internal fun parseDeepSeekSessionJson(
        obj: JSONObject,
        savedImageByZipPath: Map<String, String>,
        lookupImage: (String) -> String? = savedImageByZipPath::get,
        timestamps: ArchiveTimestamps = ArchiveTimestamps(),
    ): ChatSession {
        val rawId = if (obj.isNull("id")) "" else obj.optString("id", "").trim()
        val sessionId = ArchiveSessionIdentity.fromExternal(rawId)
        val title = if (obj.isNull("title")) "" else obj.optString("title", "")
        val pinned = obj.optBoolean("pinned", false)
        val createdAt = timestamps.parse(obj.opt("inserted_at") ?: obj.opt("created_at")) ?: System.currentTimeMillis()
        val updatedAt = timestamps.parse(obj.opt("updated_at")) ?: createdAt
        val pinnedAt = if (pinned) timestamps.parse(obj.opt("pinned_at")) ?: updatedAt else null

        // Support both `messages` array AND DeepSeek `mapping` object
        val rawMsgs = mutableListOf<JSONObject>()
        obj.optJSONArray("messages")?.let { arr ->
            for (i in 0 until arr.length()) arr.optJSONObject(i)?.let { rawMsgs.add(it) }
        }
        if (rawMsgs.isEmpty()) {
            obj.optJSONObject("mapping")?.let { mapping ->
                val keys = mapping.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    val node = mapping.optJSONObject(k) ?: continue
                    val msgObj = node.optJSONObject("message") ?: continue
                    val combined = JSONObject(msgObj.toString())
                    if (!combined.has("id")) combined.put("id", k)
                    if (!combined.has("parent_id") && !node.isNull("parent")) combined.put("parent_id", node.opt("parent"))
                    rawMsgs.add(combined)
                }
            }
        }

        // Sort by numeric id when possible
        rawMsgs.sortBy { it.optInt("id", it.optInt("message_id", Int.MAX_VALUE)) }

        fun JSONObject.optRawIdKey(): String? {
            val idVal = if (isNull("id")) null else opt("id")
            val msgIdVal = if (isNull("message_id")) null else opt("message_id")
            return (idVal ?: msgIdVal)?.toString()?.takeIf { it.isNotBlank() }
        }

        val uuidByRawKey = HashMap<String, String>(rawMsgs.size * 2)
        for (m in rawMsgs) {
            val rawKey = m.optRawIdKey() ?: continue
            // Missing legacy IDs get independent UUIDs below. Reused IDs make parent
            // references ambiguous, so let the archive reader skip this session only.
            require(rawKey !in uuidByRawKey) { "对话含重复消息标识" }
            uuidByRawKey[rawKey] = UUID.randomUUID().toString()
        }

        val parsedMsgs = mutableListOf<ChatMessage>()
        val parentKeyByUuid = HashMap<String, String?>()

        for (m in rawMsgs) {
            val rawKey = m.optRawIdKey()
            val uuid = rawKey?.let { uuidByRawKey[it] } ?: UUID.randomUUID().toString()
            val roleRaw = m.optString("role", "").uppercase()
            val frags = m.optJSONArray("fragments")
            val isUser = if (roleRaw.isNotEmpty()) roleRaw == "USER" else {
                frags != null && (0 until frags.length()).any { frags.optJSONObject(it)?.optString("type") == "REQUEST" }
            }
            val targetParentRole = if (isUser) "assistant" else "user"
            val rawParent = if (m.isNull("parent_id")) null else m.opt("parent_id")?.toString()?.takeIf { it.isNotBlank() && it != "0" }
            val parentUuid = if (rawParent != null) {
                uuidByRawKey[rawParent]
                    ?: parsedMsgs.lastOrNull { it.role == targetParentRole }?.id
                    ?: parsedMsgs.lastOrNull()?.id
            } else null
            parentKeyByUuid[uuid] = parentUuid

            val msgTs = timestamps.parse(m.opt("inserted_at") ?: m.opt("created_at")) ?: createdAt

            if (isUser) {
                val textParts = mutableListOf<String>()
                val files = mutableListOf<FileAttachment>()
                if (frags != null) {
                    for (i in 0 until frags.length()) {
                        val f = frags.optJSONObject(i) ?: continue
                        when (f.optString("type").uppercase()) {
                            "REQUEST" -> f.optString("content", "").takeIf { it.isNotEmpty() }?.let { textParts.add(it) }
                            "FILE" -> {
                                val farr = f.optJSONArray("files") ?: JSONArray()
                                for (j in 0 until farr.length()) {
                                    val fo = farr.optJSONObject(j) ?: continue
                                    val fname = fo.optString("file_name", fo.optString("name", "file"))
                                    val exportPath = if (fo.isNull("export_path")) null else fo.optString("export_path", "").takeIf { it.isNotBlank() }
                                    val localName = exportPath?.let(lookupImage)
                                    val isImg = fo.optBoolean("is_image", AttachmentStore.isImageFile(fname, ""))
                                    files.add(
                                        FileAttachment(
                                            id = fo.optString("id", UUID.randomUUID().toString()),
                                            name = fname,
                                            size = fo.optLong("file_size", 0L),
                                            isImage = isImg,
                                            mimeType = AttachmentStore.mimeFromExtension(fname),
                                            localFileName = localName,
                                            excludeFromMemory = fo.optBoolean("nuwa_exclude_from_memory", false),
                                        )
                                    )
                                }
                            }
                        }
                    }
                } else {
                    m.optString("content", "").takeIf { it.isNotEmpty() }?.let { textParts.add(it) }
                }
                parsedMsgs.add(
                    ChatMessage(
                        id = uuid,
                        parentId = parentUuid,
                        role = "user",
                        content = textParts.joinToString("\n"),
                        files = files,
                        status = ReplyStatus.DONE,
                        createdAt = msgTs,
                    )
                )
            } else {
                val statusRaw = m.optString("status", "FINISHED").uppercase()
                val (status, stopReason) = when (statusRaw) {
                    "CONTENT_FILTER" -> ReplyStatus.DONE to "refusal"
                    "FAILED", "CONTEXT_LENGTH_EXCEEDED", "TIMEOUT" -> ReplyStatus.ERROR to null
                    "INCOMPLETE", "WIP" -> ReplyStatus.STOPPED to null
                    else -> ReplyStatus.DONE to "end_turn"
                }
                val blocks = mutableListOf<ReplyBlock>()
                val contentBuf = StringBuilder()
                val thinkBuf = StringBuilder()
                var totalThinkSec: Double? = null
                val hasDeepTool = frags != null && (0 until frags.length()).any {
                    val t = frags.optJSONObject(it)?.optString("type")?.uppercase()
                    t == "TOOL_OPEN" || t == "TOOL_FIND"
                }

                if (frags != null) {
                    for (i in 0 until frags.length()) {
                        val f = frags.optJSONObject(i) ?: continue
                        when (f.optString("type").uppercase()) {
                            "THINK" -> {
                                val txt = f.optString("content", "")
                                val secs = if (f.has("elapsed_secs") && !f.isNull("elapsed_secs")) f.optDouble("elapsed_secs").takeIf { !it.isNaN() } else null
                                if (secs != null) totalThinkSec = (totalThinkSec ?: 0.0) + secs
                                if (txt.isNotEmpty()) {
                                    if (thinkBuf.isNotEmpty()) thinkBuf.append("\n")
                                    thinkBuf.append(txt)
                                    blocks.add(ReplyBlock.Thinking(text = txt, elapsedSeconds = secs))
                                }
                            }
                            "RESPONSE", "TEMPLATE_RESPONSE" -> {
                                val txt = f.optString("content", "")
                                val isTpl = f.optString("type").equals("TEMPLATE_RESPONSE", true)
                                if (txt.isNotEmpty()) {
                                    contentBuf.append(txt)
                                    blocks.add(ReplyBlock.Text(text = txt, isTemplate = isTpl))
                                }
                            }
                            "TOOL_SEARCH" -> {
                                val tid = "imp_search_$i"
                                val qArr = f.optJSONArray("queries") ?: JSONArray()
                                val queries = List(qArr.length()) { qArr.optString(it) }.filter { it.isNotBlank() }
                                val kind = if (hasDeepTool) "deep_search" else "search"
                                blocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", kind, "search", queries)))
                                val rArr = f.optJSONArray("results") ?: JSONArray()
                                val items = List(rArr.length()) { j ->
                                    rArr.optJSONObject(j)?.let { r ->
                                        val u = r.optString("url", "").trim()
                                        if (u.isEmpty()) null else WebSearchResultItem(
                                            url = u,
                                            title = r.optString("title", u).ifBlank { u },
                                            snippet = if (r.isNull("snippet")) null else r.optString("snippet"),
                                            siteName = if (r.isNull("site_name")) null else r.optString("site_name"),
                                            siteIcon = if (r.isNull("site_icon")) null else r.optString("site_icon"),
                                            pageAge = if (r.isNull("published_at")) null else r.optString("published_at"),
                                        )
                                    }
                                }.filterNotNull()
                                val err = if (f.optString("status").equals("FAILED", true)) "failed" else null
                                blocks.add(ReplyBlock.WebSearchResult(toolUseId = tid, kind = kind, items = items, errorCode = err))
                            }
                            "TOOL_OPEN" -> {
                                val tid = "imp_open_$i"
                                val u = if (f.isNull("url")) null else f.optString("url")
                                blocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", "deep_search", "open_page", url = u)))
                                val err = if (f.optString("status").equals("FAILED", true)) "failed" else null
                                blocks.add(
                                    ReplyBlock.WebFetchResult(
                                        toolUseId = tid,
                                        kind = "open_page",
                                        result = WebFetchResultInfo(
                                            url = u,
                                            title = if (f.isNull("title")) null else f.optString("title"),
                                            publishedAt = if (f.isNull("published_at")) null else f.optString("published_at"),
                                            errorCode = err,
                                        ),
                                    )
                                )
                            }
                            "TOOL_FIND" -> {
                                val tid = "imp_find_$i"
                                val pat = f.optString("pattern", "")
                                blocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", "deep_search", "find_in_page", pattern = pat)))
                                val err = if (f.optString("status").equals("FAILED", true)) "failed" else null
                                blocks.add(ReplyBlock.WebFetchResult(toolUseId = tid, kind = "find_in_page", result = WebFetchResultInfo(errorCode = err)))
                            }
                            "READ_LINK" -> {
                                val rArr = f.optJSONArray("results") ?: JSONArray()
                                for (j in 0 until rArr.length()) {
                                    val r = rArr.optJSONObject(j) ?: continue
                                    val tid = "imp_rl_${i}_$j"
                                    val u = if (r.isNull("url")) null else r.optString("url")
                                    blocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_read_url", "read_link", "read_link", url = u)))
                                    blocks.add(
                                        ReplyBlock.WebFetchResult(
                                            toolUseId = tid,
                                            kind = "read_link",
                                            signature = if (r.isNull("signature")) null else r.optString("signature"),
                                            result = WebFetchResultInfo(url = u, title = if (r.isNull("title")) null else r.optString("title")),
                                        )
                                    )
                                }
                            }
                        }
                    }
                } else {
                    m.optString("content", "").let { contentBuf.append(it) }
                    m.optString("reasoning_content", "").let { thinkBuf.append(it) }
                }

                parsedMsgs.add(
                    ChatMessage(
                        id = uuid,
                        parentId = parentUuid,
                        role = "assistant",
                        content = contentBuf.toString(),
                        reasoning = thinkBuf.toString(),
                        thinkingSeconds = totalThinkSec,
                        blocks = blocks,
                        status = status,
                        stopReason = stopReason,
                        thinkingEnabled = m.optBoolean("thinking_enabled", thinkBuf.isNotEmpty()),
                        searchEnabled = m.optBoolean("search_enabled", false),
                        prefixEnabled = false,
                        createdAt = msgTs,
                    )
                )
            }
        }

        // Link active branch from current_message_id back to root
        val curRaw = obj.opt("current_message_id")?.toString()
        val curUuid = curRaw?.let { uuidByRawKey[it] } ?: parsedMsgs.lastOrNull()?.id
        val selectedChildByParent = HashMap<String, String>()
        var rootId: String? = null
        var walk = curUuid
        val visited = HashSet<String>()
        while (walk != null && visited.add(walk)) {
            val parent = parentKeyByUuid[walk]
            if (parent == null) {
                rootId = walk
                break
            }
            selectedChildByParent[parent] = walk
            walk = parent
        }
        val finalMsgs = parsedMsgs.map { m ->
            selectedChildByParent[m.id]?.let { m.copy(selectedChildId = it) } ?: m
        }

        return ChatSession(
            id = sessionId,
            title = title,
            rootMessageId = rootId ?: finalMsgs.firstOrNull()?.id,
            messages = finalMsgs,
            createdAt = createdAt,
            updatedAt = updatedAt,
            isPinned = pinned,
            pinnedAt = pinnedAt,
            hasLoadedMessages = true,
        ).normalizedTree()
    }

    internal data class ZipLayout(
        val prefix: String,
        val sessions: Int,
        val files: Int,
        val manifest: Boolean,
        val legacy: ZipEntry?,
        val index: ZipEntry?,
    )

    private fun isArchiveFile(entry: ZipEntry) =
        !entry.isDirectory && !entry.name.contains("__MACOSX") && !entry.name.endsWith(".DS_Store")

    internal fun files(zip: ZipFile): Sequence<ZipEntry> = zip.entries().asSequence().filter(::isArchiveFile)

    internal fun inspectZip(zip: ZipFile): ZipLayout = inspectZip(zip) {}

    internal suspend fun inspectImportZip(zip: ZipFile): ZipLayout {
        if (zip.size() < 65_536) return inspectZip(zip)
        return withContext(Dispatchers.IO) {
            val heap = Runtime.getRuntime()
            val pressure = heap.maxMemory() / 2
            inspectZip(zip) {
                ensureActive()
                if (Thread.currentThread().isInterrupted) throw CancellationException("压缩包目录读取被中断")
                // ZipFile can leave a large temporary name table behind. On one core,
                // let the collector run before a burst of ZipEntry allocations fills the heap.
                if (heap.totalMemory() - heap.freeMemory() > pressure) delay(1)
            }
        }
    }

    internal inline fun inspectZip(zip: ZipFile, checkpoint: () -> Unit): ZipLayout {
        val scan = ZipLayoutScan()
        var visited = 0
        for (entry in zip.entries()) {
            if (visited++ % 1024 == 0) checkpoint()
            if (isArchiveFile(entry)) scan.add(entry)
        }
        return scan.result()
    }

    internal fun isSessionPath(name: String) =
        name.startsWith("chat_sessions/") && isSessionBody(name, 0)

    private fun isSessionBody(name: String, offset: Int) =
        name.endsWith(".json") && name.indexOf("_files/", offset) < 0

    /**
     * Count both possible roots in one pass. A final entry can still disprove a
     * common wrapper, or identify a wrapper which is itself named chat_sessions.
     * Only the index and legacy JSON need to survive the iteration.
     */
    internal class ZipLayoutScan {
        private val root = Contents("")
        private var nested: Contents? = null
        private var files = 0

        fun add(entry: ZipEntry) {
            val path = entry.name
            val name = if (path.startsWith('/')) path.trimStart('/') else path
            if (files++ == 0) {
                val slash = name.indexOf('/')
                if (slash > 0) nested = Contents(name.substring(0, slash + 1))
            }
            root.add(name, entry)
            val candidate = nested ?: return
            if (!name.startsWith(candidate.prefix)) nested = null
            else candidate.add(name, entry)
        }

        fun result(): ZipLayout {
            val chosen = nested?.takeIf {
                it.prefix != "chat_sessions/" || it.manifest || it.legacy != null || it.hasSessionFolder
            } ?: root
            return ZipLayout(chosen.prefix, chosen.sessions, files, chosen.manifest, chosen.legacy, chosen.index)
        }

        private class Contents(val prefix: String) {
            private val manifestPath = prefix + "manifest.json"
            private val legacyPath = prefix + "conversations.json"
            private val indexPath = prefix + "chat_session_index.json"
            var sessions = 0
            var hasSessionFolder = false
            var manifest = false
            var legacy: ZipEntry? = null
            var index: ZipEntry? = null

            fun add(name: String, entry: ZipEntry) {
                when (name) {
                    manifestPath -> manifest = true
                    legacyPath -> legacy = entry
                    indexPath -> index = entry
                    else -> if (name.startsWith("chat_sessions/", prefix.length)) {
                        hasSessionFolder = true
                        if (isSessionBody(name, prefix.length)) sessions++
                    }
                }
            }
        }
    }

    internal fun readZipSession(
        zip: ZipFile,
        entry: ZipEntry,
        lookupImage: (String) -> String?,
        timestamps: ArchiveTimestamps,
        expectedMessages: Int,
    ): ChatSession {
        val raw = if (entry.size >= HistoryJsonStream.STREAM_THRESHOLD || entry.size < 0) {
            HistoryJsonStream(zip, entry).singleObject()
        } else {
            JSONObject(decodeUtf8NoBom(readBoundedBytes(zip, entry, MAX_SINGLE_ENTRY_BYTES)))
        }
        check(raw.optJSONArray("messages") != null || raw.optJSONObject("mapping") != null) {
            "备份中的会话缺少消息列表，已取消导入"
        }
        val session = parseDeepSeekSessionJson(raw, emptyMap(), lookupImage, timestamps)
        check(expectedMessages < 0 || session.messages.size == expectedMessages) {
            "备份会话的消息数与索引不符，已取消导入"
        }
        return session
    }

    internal fun readBoundedBytes(zf: ZipFile, entry: ZipEntry, maxBytes: Long): ByteArray {
        val declared = entry.size
        // Guard against valid oversize entries while still allowing unknown (-1) or ZIP64 0xFFFFFFFF sentinel via stream cap
        if (declared > maxBytes && declared != 0xFFFFFFFFL) {
            throw IllegalStateException("压缩包单文件体积超过安全上限")
        }
        fun checked(data: ByteArray): ByteArray {
            if (entry.crc >= 0 && CRC32().apply { update(data) }.value != entry.crc) {
                throw ZipException("压缩包文件校验失败")
            }
            return data
        }
        zf.getInputStream(entry).use { ins ->
            // A known size needs one exact buffer. Never allocate a large array
            // from an untrusted directory alone. Large history reads use streaming.
            if (declared in 0L..minOf(16L * 1024 * 1024, Runtime.getRuntime().maxMemory() / 8)) {
                val data = ByteArray(declared.toInt())
                DataInputStream(ins).readFully(data)
                if (ins.read() != -1) throw ZipException("压缩包记录大小不符")
                return checked(data)
            }
            val initialCap = if (declared in 1..16_777_216L) declared.toInt() else 32 * 1024
            val out = java.io.ByteArrayOutputStream(initialCap)
            val buf = ByteArray(32 * 1024)
            var total = 0L
            while (true) {
                val r = ins.read(buf)
                if (r <= 0) break
                total += r
                if (total > maxBytes) {
                    throw IllegalStateException("压缩包解压体积超过安全上限")
                }
                out.write(buf, 0, r)
            }
            return checked(out.toByteArray())
        }
    }

    private fun writeZipEntry(zos: ArchiveZipWriter, name: String, data: ByteArray) {
        zos.write(ZipEntry(name)) { it.write(data) }
    }
}
