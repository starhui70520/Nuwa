package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyEdit
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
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
import java.util.zip.CRC32
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipException
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream

/**
 * 模块职责：DeepSeek 官方导出包与 Nuwa v3 对话归档的统一流式 ZIP 导出、多格式探测导入、截断 ZIP/JSON 抢救及增量树合并门面。
 * 调用链与依赖：上游由备份管理、导入导出任务、[HistoryFileReader] 调用；
 * 下游协调 [ArchiveFormat]、[ArchiveZipWriter]、[ArchiveOutput]、[ArchivePath]、[ArchiveSessionReader]、[ArchiveMemoryMetadata]、[ArchiveTreeMerge]、[HistoryJsonStream] 与 [AttachmentStore]。
 * 核心约束与容错边界：
 * 1. v3 流式导出逐条会话惰性加载并序列化，利用 [ExportSpool] 将 `chat_session_index.json` 与附件拷贝清单暂存到私有缓存目录（无 Context 时降级为内存 GZIP 缓冲），保证峰值内存仅驻留单条会话。
 * 2. `localBackup = true` 时额外导出非图片附件与 `nuwa_compactions` 压缩记忆，且任何单条会话编码失败均立即中止导出以保护备份完整性；普通用户导出则统计并跳过坏记录。
 * 3. 导入侧支持 ZIP（含前导字节与截断无中央目录 ZIP 顺序流抢救）、单层 GZIP、独立 JSON（含截断 JSON 数组 O(N) 括号平衡抢救），并对常见过期下载 HTML 页、接口报错 JSON、空文件及 RAR/7z 给出明确诊断指引。
 */
object DeepSeekArchiveCodec {
    private const val MAX_SINGLE_ENTRY_BYTES = ArchiveFormat.MAX_SINGLE_ENTRY_BYTES

    // MARK: - Streaming DeepSeek/Nuwa v3 ZIP Exporter

    /** 生成全量导出的默认文件名（`deepseek_data-yyyy-MM-dd.zip`）。 */
    fun defaultExportFileName(now: Date = Date()): String =
        "deepseek_data-${SimpleDateFormat("yyyy-MM-dd", Locale.US).format(now)}.zip"

    /** 根据会话标题清洗非法路径字符并截断至 32 字符，生成单会话导出 ZIP 文件名。 */
    fun singleSessionFileName(title: String, now: Date = Date()): String {
        val clean = title.replace(Regex("""[\\/:*?"<>|\r\n\t]"""), " ")
            .trim()
            .replace(Regex("""\s+"""), "_")
            .take(32)
            .ifEmpty { "session" }
        return "nuwa-$clean-${SimpleDateFormat("yyyy-MM-dd", Locale.US).format(now)}.zip"
    }

    /** 生成 Markdown 文档导出文件名：单会话使用清洗后标题，多会话使用日期戳文件名。 */
    fun markdownExportFileName(singleTitle: String?, now: Date = Date()): String {
        val date = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(now)
        if (singleTitle == null) return "nuwa-conversations-$date.md"
        val clean = singleTitle.replace(Regex("""[\\/:*?"<>|\r\n\t]"""), " ")
            .trim()
            .replace(Regex("""\s+"""), "_")
            .take(32)
            .ifEmpty { "chat" }
        return "nuwa-$clean-$date.md"
    }

    /** 调用 [ArchiveOutput.verify] 校验本地备份 ZIP 的条目完整性与尾部 EOCD 结构，异常时返回 `false`。 */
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
        localBackup: Boolean = false,
        loadSession: (ChatSession) -> ChatSession = { it },
    ): ArchiveExportSummary {
        return ArchiveZipWriter.writeTo(output, cacheDirectory) { zos ->
            writeZipEntry(zos, "manifest.json", JSONObject().put("export_format_version", 3).toString(2).toByteArray(Charsets.UTF_8))
            ExportSpool(cacheDirectory).use { index ->
                attachmentStore?.let { ExportSpool(cacheDirectory) }.use { images ->
                    writeArchive(zos, sessions, attachmentStore, loadSession, index, images, localBackup)
                }
            }
        }
    }

    /**
     * 导出期用于暂存 `chat_session_index.json` 与待写入附件路径对的临时缓冲池：有私有缓存目录时走磁盘临时文件，无目录时走内存 GZIP 压缩流。
     */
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

    /**
     * 执行 v3 归档核心写出流水线：依次流式写入 `chat_sessions/<id>.json` 正文、回放写出 `chat_session_index.json`，最后写入所有引用的本地附件实体。
     */
    private fun writeArchive(
        zos: ArchiveZipWriter,
        sessions: Iterable<ChatSession>,
        attachmentStore: AttachmentStore?,
        loadSession: (ChatSession) -> ChatSession,
        index: ExportSpool,
        images: ExportSpool?,
        localBackup: Boolean,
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
                        encodeArchiveSession(session, attachmentStore, timestamp, localBackup)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (failure: Exception) {
                        if (localBackup) throw failure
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
                    check(writeArchiveAttachment(zos, paths.readUTF(), File(paths.readUTF()))) {
                        "导出期间附件已失效，请检查文件后重试"
                    }
                    exportedAttachments++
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

    /**
     * 将单条已加载消息树的 [ChatSession] 编码为 DeepSeek/Nuwa v3 兼容的会话 JSON 字节数组、索引行字节数组及待打包附件映射表。
     */
    private fun encodeArchiveSession(
        session: ChatSession, attachmentStore: AttachmentStore?, timestamp: SimpleDateFormat,
        localBackup: Boolean,
    ): ArchiveSessionEntry {
        val sidLower = session.id.lowercase()
        require(ArchivePath.normalized(sidLower) == sidLower && !sidLower.contains('/'))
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
                        if ((f.isImage || localBackup) && attachmentStore != null) {
                            val local = runCatching { attachmentStore.localFile(f) }.getOrNull()
                            if (local != null && local.exists() && local.isFile && local.length() > 0L) {
                                val zipPath = ArchivePath.exportFile(sidLower, f.id, f.name, sessionImageRefs.keys)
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
            } else if (!localBackup && msg.replyEdit != null) {
                // Historical thoughts can quote the text the user just corrected.
                fragments.put(JSONObject().put("type", "RESPONSE").put("content", msg.fullTextContent))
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
                if (msg.role == "assistant") msg.replyEdit?.let {
                    put(ReplyEdit.ARCHIVE_KEY, it.archive(privateBackup = localBackup))
                }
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
            if (localBackup) ArchiveMemoryMetadata.write(this, session, numIdById)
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

    /**
     * 将单个本地附件文件写入归档：<= 8 MiB 采用预计算 CRC32 的 `STORED` 直存避免二次压缩开销；> 8 MiB 采用流式 `DEFLATED` 避免大数组分配及并发长度变化导致 `STORED` 异常。
     */
    private fun writeArchiveAttachment(zos: ArchiveZipWriter, zipPath: String, file: File): Boolean {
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

    /**
     * 将用户勾选的若干对话轮次渲染为 Markdown 文本：文档头带「导出时间 · 共 N 轮对话」摘要（N = [rounds] 数量），
     * 每轮顺序与四端统一：`**用户：**` → 可选发送时间行 → 可选 `> 附件：…` → 提问正文 → `**助手：**` →
     * 可选折叠深度思考块（`<details>`，置于 `**助手：**` 标签之后、正文之前）→ 回答正文 → `---`；
     * 可按 [options] 省略深度思考并在每轮 `**用户：**` 标签后输出发送时间行。
     */
    fun exportSelectedRoundsToMarkdown(
        title: String,
        rounds: List<ContextRound>,
        options: MarkdownExportOptions = MarkdownExportOptions(),
    ): String {
        val exportedAt = formatMarkdownExportTime(System.currentTimeMillis())
        val sb = StringBuilder()
        sb.append("# ").append(title.ifBlank { "Nuwa 对话记录" }).append("\n\n")
        appendMarkdownExportHeader(sb, exportedAt, rounds.size)
        rounds.forEachIndexed { idx, r ->
            sb.append("## 第 ").append(idx + 1).append(" 轮\n\n")
            sb.append("**用户：**\n\n")
            appendMarkdownExportUserTime(sb, r.question, options)
            appendMarkdownExportAttachments(sb, r.question)
            val questionText = r.question.content.trim()
            if (questionText.isNotEmpty()) {
                sb.append(questionText).append("\n\n")
            }
            sb.append(if (r.reply.replyEdit == null) "**助手：**\n\n" else "**助手（用户已编辑）：**\n\n")
            if (options.includeThinking && r.reply.replyEdit == null) {
                val think = r.reply.fullThinkingContent.trim()
                if (think.isNotEmpty()) {
                    sb.append("<details><summary>深度思考</summary>\n\n").append(think).append("\n\n</details>\n\n")
                }
            }
            sb.append(r.reply.fullTextContent.trim()).append("\n\n---\n\n")
        }
        return sb.toString()
    }

    /**
     * 将单条或多条会话按当前可见主分支流式写出为 UTF-8 Markdown 文档（恒定 O(1) 内存，支持上万条历史无 OOM）。
     * 每条会话文档头带「导出时间 · 共 N 轮对话」摘要（N = 当前可见主分支中的用户消息数，与 `## 第 k 轮` 编号一致）；
     * 每轮顺序与四端统一（见 [exportSelectedRoundsToMarkdown]），自动保留开场白、每轮问答正文、
     * `<details>` 深度思考折叠块（置于 `**助手：**` 标签之后）以及附件文件名清单，
     * 可按 [options] 省略深度思考并在每轮 `**用户：**` 标签后输出发送时间行。
     */
    fun writeSessionsToMarkdown(
        output: java.io.OutputStream,
        sessions: Iterable<ChatSession>,
        options: MarkdownExportOptions = MarkdownExportOptions(),
    ): Int {
        val writer = output.bufferedWriter(Charsets.UTF_8)
        // 一次导出内所有会话共享同一「导出时刻」，文档头时间取自此刻而非各会话自身时间戳。
        val exportedAt = formatMarkdownExportTime(System.currentTimeMillis())
        var exported = 0
        for (session in sessions) {
            val visible = session.visibleMessages()
            if (visible.isEmpty()) continue
            if (exported > 0) writer.write("\n---\n\n")
            writer.write("# ")
            writer.write(session.title.ifBlank { "Nuwa 对话记录" })
            writer.write("\n\n")
            appendMarkdownExportHeader(writer, exportedAt, visible.count { it.role == "user" })
            var roundIndex = 0
            for (msg in visible) {
                val isUser = msg.role == "user"
                if (isUser) {
                    roundIndex += 1
                    writer.write("## 第 ")
                    writer.write(roundIndex.toString())
                    writer.write(" 轮\n\n")
                    writer.write("**用户：**\n\n")
                    appendMarkdownExportUserTime(writer, msg, options)
                    appendMarkdownExportAttachments(writer, msg)
                    val text = msg.content.trim()
                    if (text.isNotEmpty()) {
                        writer.write(text)
                        writer.write("\n\n")
                    }
                } else {
                    writer.write(if (msg.replyEdit == null) "**助手：**\n\n" else "**助手（用户已编辑）：**\n\n")
                    if (options.includeThinking && msg.replyEdit == null) {
                        val think = msg.fullThinkingContent.trim()
                        if (think.isNotEmpty()) {
                            writer.write("<details><summary>深度思考</summary>\n\n")
                            writer.write(think)
                            writer.write("\n\n</details>\n\n")
                        }
                    }
                    val body = msg.fullTextContent.trim()
                    if (body.isNotEmpty()) {
                        writer.write(body)
                        writer.write("\n\n")
                    }
                    writer.write("---\n\n")
                }
            }
            exported += 1
        }
        writer.flush()
        return exported
    }

    /**
     * 写出紧随标题之后的文档头摘要行 `> 导出时间：yyyy-MM-DD HH:mm · 共 N 轮对话`（含其后空行）。
     * [exportedAt] 为已格式化的导出时刻文本，[totalRounds] 为该会话（或自选轮次集合）的可见轮数。
     */
    private fun appendMarkdownExportHeader(target: Appendable, exportedAt: String, totalRounds: Int) {
        target.append("> 导出时间：")
        target.append(exportedAt)
        target.append(" · 共 ")
        target.append(totalRounds.toString())
        target.append(" 轮对话\n\n")
    }

    /** 在用户消息的发送时间行之后、正文之前写出附件名清单行 `> 附件：a、b`（空文件名回退为附件 ID；无附件时不输出）。 */
    private fun appendMarkdownExportAttachments(target: Appendable, message: ChatMessage) {
        if (message.files.isEmpty()) return
        target.append("> 附件：")
        target.append(message.files.joinToString("、") { it.name.ifBlank { it.id } })
        target.append("\n\n")
    }

    /**
     * 在每轮 `**用户：**` 标签行之后按 [MarkdownExportOptions.includeTimestamps] 追加发送时间行 `*yyyy-MM-dd HH:mm*` 及其后空行。
     * 仅用户消息输出时间（助手消息省略以避免同轮重复）；`createdAt <= 0` 视为未知时间而跳过该行。
     */
    private fun appendMarkdownExportUserTime(target: Appendable, question: ChatMessage, options: MarkdownExportOptions) {
        if (!options.includeTimestamps || question.createdAt <= 0L) return
        target.append('*')
        target.append(formatMarkdownExportTime(question.createdAt))
        target.append("*\n\n")
    }

    /** 将用户勾选的若干对话轮次重新编号并串联为一条全新的独立线性 [ChatSession]，供单会话 ZIP 导出。 */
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

    /** 探测本地归档文件的实际魔数格式与前导偏移。 */
    fun probeArchiveFile(file: File): ArchiveFileProbe = ArchiveFormat.probeArchiveFile(file)

    /** 生成脱敏的文件扩展名、字节大小、探测类型与头部魔数诊断摘要串（绝不包含完整路径或用户会话正文）。 */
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

    /**
     * 统一本地文件导入入口：自动嗅探 ZIP / 带前缀 ZIP / 单层 GZIP / JSON 格式并完成解析或截断抢救，对不支持或损坏文件抛出 [ArchiveImportUserException]。
     */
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
                val gunzipDir = attachmentStore?.tempCacheDirectory ?: run {
                    val base = File(System.getProperty("java.io.tmpdir") ?: ".")
                    File(base, "nuwa_tmp").apply { mkdirs() }
                }
                val tmp = File.createTempFile("nuwa_gunzip_", ".bin", gunzipDir)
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
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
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

    /**
     * 轻量级预检归档内可导入的会话总数与文件条目数（供导入确认弹窗展示），在大文件场景下自动切换流式计数并响应协程取消。
     */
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
                    val layout = ArchiveFormat.inspectImportZip(zf)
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

    /** 从标准或受损 ZIP 归档导入全部可恢复会话列表的便捷入口。 */
    fun importFromZipFile(
        file: File,
        attachmentStore: AttachmentStore? = null,
        onProgress: ((Int, Int) -> Unit)? = null,
    ): List<ChatSession> = importFromZipFileDetailed(file, attachmentStore, onProgress).sessions

    /**
     * 从本地 ZIP 文件导入对话与内嵌附件：优先通过 `ZipFile` 中央目录按「提取内容寻址图片 -> v3 `chat_sessions/` -> 旧版 `conversations.json` -> 兜底 JSON」顺序读取；
     * 若中央目录缺失/截断或存在前导字节（`zipStartOffset > 0`），自动降级至 [salvageTruncatedZip] 顺序流抢救。
     */
    fun importFromZipFileDetailed(
        file: File,
        attachmentStore: AttachmentStore? = null,
        onProgress: ((Int, Int) -> Unit)? = null,
        zipStartOffset: Long = 0L,
    ): ArchiveImportReport {
        var hasDirectory = false
        val primary = if (zipStartOffset == 0L) {
            runCatching {
                ZipFile(file).use { zf ->
                    hasDirectory = true
                    val scan = ArchiveFormat.ZipLayoutScan()
                    val allEntries = ArchiveFormat.files(zf).onEach(scan::add).toList()
                    val byPath = LinkedHashMap<String, ZipEntry>()
                    val prefix = scan.result().prefix
                    for (e in allEntries) {
                        val p = ArchivePath.normalized(e.name).removePrefix(prefix)
                        check(byPath.put(p, e) == null) { "压缩包含重名文件，已取消导入" }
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
                    val sessionPaths = byPath.keys.filter(ArchiveFormat::isSessionPath).sorted()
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
                        if (!path.contains("_files/") && path.endsWith(".json") && path != "manifest.json" && path != "chat_session_index.json" && !path.startsWith("yejian")) {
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
        // A duplicate path, cancellation or rejected record is not a missing directory.
        if (hasDirectory) throw checkNotNull(primary.exceptionOrNull())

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

    /**
     * 顺序扫描本地文件头的 `ZipInputStream` 截断抢救器：即使中央目录丢失或单文件 `conversations.json` 在中途遭遇 EOF，也保留已解压前缀以抢救已闭合会话。
     */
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
                        val entry = try { zis.nextEntry } catch (_: java.io.EOFException) { null } ?: break
                        if (entry.isDirectory || entry.name.contains("__MACOSX") || entry.name.endsWith(".DS_Store")) continue
                        val normalized = ArchivePath.normalized(entry.name)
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
                        } catch (_: java.io.EOFException) {
                            entryTruncated = true
                        } catch (error: ZipException) {
                            if (entry.method != ZipEntry.STORED || total >= entry.size ||
                                error.message?.contains("EOF", ignoreCase = true) != true
                            ) throw error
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

    /** 剥离可选 UTF-8 BOM（`EF BB BF`）后将字节数组解码为字符串。 */
    private fun decodeUtf8NoBom(bytes: ByteArray): String {
        val offset = if (bytes.size >= 3 &&
            bytes[0] == 0xEF.toByte() &&
            bytes[1] == 0xBB.toByte() &&
            bytes[2] == 0xBF.toByte()
        ) 3 else 0
        return String(bytes, offset, bytes.size - offset, Charsets.UTF_8)
    }

    /** 从 UTF-8 JSON 字节数组解析会话列表（自动兼容 BOM 与尾部截断抢救）。 */
    fun importFromJsonBytes(
        bytes: ByteArray,
        savedImageByZipPath: Map<String, String> = emptyMap(),
    ): List<ChatSession> = importFromJsonBytesWithStats(bytes, savedImageByZipPath).first

    /** 从 UTF-8 JSON 字节数组解析会话列表并返回 `(sessions, skippedCount)`。 */
    fun importFromJsonBytesWithStats(
        bytes: ByteArray,
        savedImageByZipPath: Map<String, String> = emptyMap(),
    ): Pair<List<ChatSession>, Int> {
        val (sessions, skipped, _) = importFromJsonBytesWithSalvage(bytes, savedImageByZipPath)
        return sessions to skipped
    }

    /**
     * 解析 DeepSeek / Nuwa JSON 备份（兼容顶层数组、`{"sessions":[...]}` 包装与单会话对象），
     * 并在严格解析失败时自动从截断的 JSON 数组中抢救所有已完整闭合的顶层会话对象。
     *
     * @return `(sessions, skippedCount, wasSalvagedFromTruncatedJson)` 三元组。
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
                if (single.messages.isNotEmpty() || obj.textOr("title").isNotBlank()) {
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
     * 线性 O(N) 括号平衡状态机（严格跟踪字符串字面量与转义符），在截断 JSON 数组中提取截断点之前每一个闭合的顶层 `{...}` 会话对象。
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

    /** 对外暴露的四规则保护式会话增量合并入口。 */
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
    ): MergeSessionsResult = ArchiveTreeMerge.mergeSessionBatch(incoming, existing, previousBranch, loadExisting)

    fun buildSessionPathSignatures(session: ChatSession): Set<String> =
        ArchiveTreeMerge.buildSessionPathSignatures(session)

    internal fun hashStep(seed: String, text: String) = ArchiveTreeMerge.hashStep(seed, text)

    // MARK: - Internal Helpers

    /**
     * 以非递归祖先回溯保证父节点始终排在子节点之前，并为每条消息分配从 1 开始的连续导出整数编号。
     */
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

    /**
     * 将助手消息的 [ReplyBlock] 结构化块（深度思考、正文/模板回复、联网搜索/网页打开/页内查找/链接阅读工具调用与结果）还原为 DeepSeek v3 `fragments` 数组。
     */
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
                                IndependentSearch.provider(b)?.let { put(IndependentSearch.PROVIDER_FIELD, it.id) }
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
    ): ChatSession = ArchiveSessionReader.read(obj, lookupImage, timestamps)

    /**
     * 从已打开的 [ZipFile] 读取单条会话条目（大条目自动切换 [HistoryJsonStream.singleObject] 流式解码）并核对索引声明的消息总数 [expectedMessages]。
     */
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
        require(raw.optJSONArray("messages") != null || raw.optJSONObject("mapping") != null) {
            "备份中的会话缺少消息列表"
        }
        val session = parseDeepSeekSessionJson(raw, emptyMap(), lookupImage, timestamps)
        check(expectedMessages < 0 || session.messages.size == expectedMessages) {
            "备份会话的消息数与索引不符，已取消导入"
        }
        return session
    }

    /**
     * 带解压字节上限 [maxBytes] 与 CRC32 完整性校验的安全 ZIP 条目字节读取器；对不可信的超大声明长度拒绝盲目预分配大数组。
     */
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
