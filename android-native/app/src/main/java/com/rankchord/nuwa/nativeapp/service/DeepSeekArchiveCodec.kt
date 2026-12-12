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
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedOutputStream
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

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

object DeepSeekArchiveCodec {
    private const val MAX_SINGLE_ENTRY_BYTES = 180L * 1024L * 1024L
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

    fun exportSessionsToZipStream(
        output: OutputStream,
        sessions: List<ChatSession>,
        attachmentStore: AttachmentStore? = null,
        loadSession: (ChatSession) -> ChatSession = { it },
    ) {
        val imageRefs = mutableListOf<Pair<String, File>>()
        val addedImagePaths = HashSet<String>()
        val indexArr = JSONArray()

        ZipOutputStream(BufferedOutputStream(output)).use { zos ->
            // 1. manifest.json MUST be first
            writeZipEntry(zos, "manifest.json", JSONObject().put("export_format_version", 3).toString(2).toByteArray(Charsets.UTF_8))

            // 2. chat_sessions/<id>.json
            for (record in sessions) {
                val session = loadSession(record).normalizedTree()
                val sidLower = session.id.lowercase()
                val insertedIso = formatIso(session.createdAt)
                val updatedIso = formatIso(session.updatedAt)
                val (ordered, numIdById) = numberMessagesIterative(session.messages)

                val exportedMsgs = JSONArray()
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
                                    val local = attachmentStore.localFile(f)
                                    if (local != null && local.length() > 0L) {
                                        val safeName = "${f.id}_${f.name}".replace('/', '_')
                                        val zipPath = "chat_sessions/${sidLower}_files/$safeName"
                                        exportPath = zipPath
                                        if (addedImagePaths.add(zipPath)) {
                                            imageRefs.add(zipPath to local)
                                        }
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
                writeZipEntry(zos, "chat_sessions/$sidLower.json", sessionObj.toString().toByteArray(Charsets.UTF_8))

                indexArr.put(JSONObject().apply {
                    put("id", sidLower)
                    put("title", if (session.title.isEmpty()) JSONObject.NULL else session.title)
                    put("pinned", session.isPinned)
                    put("message_count", exportedMsgs.length())
                    put("inserted_at", insertedIso)
                    put("updated_at", updatedIso)
                })
            }

            // 3. chat_session_index.json
            writeZipEntry(zos, "chat_session_index.json", indexArr.toString().toByteArray(Charsets.UTF_8))

            // 4. Embedded image files (streamed in STORED mode to skip redundant Deflate CPU spin on compressed media)
            for ((zipPath, file) in imageRefs) {
                runCatching {
                    val fileLen = file.length()
                    if (fileLen > 0L) {
                        val crc = CRC32()
                        file.inputStream().buffered().use { ins ->
                            val buf = ByteArray(32 * 1024)
                            while (true) {
                                val r = ins.read(buf)
                                if (r <= 0) break
                                crc.update(buf, 0, r)
                            }
                        }
                        val entry = ZipEntry(zipPath).apply {
                            method = ZipEntry.STORED
                            size = fileLen
                            compressedSize = fileLen
                            this.crc = crc.value
                        }
                        zos.putNextEntry(entry)
                        file.inputStream().buffered().use { it.copyTo(zos) }
                        zos.closeEntry()
                    }
                }
            }
        }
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

    // MARK: - DeepSeek / Nuwa ZIP & JSON Importer

    fun detectArchiveSessionsCount(file: File): Pair<Int?, Int?> {
        val lower = file.name.lowercase()
        if (lower.endsWith(".json")) {
            val count = runCatching { importFromJsonBytes(file.readBytes()).size }.getOrNull()
            return count to null
        }
        return runCatching {
            ZipFile(file).use { zf ->
                val entries = zf.entries().toList().filter { !it.isDirectory && !it.name.contains("__MACOSX") }
                val hasManifest = entries.any { stripWrapper(it.name, entries) == "manifest.json" }
                val hasConversations = entries.any { stripWrapper(it.name, entries) == "conversations.json" }
                val sessionJsons = entries.filter {
                    val p = stripWrapper(it.name, entries)
                    p.startsWith("chat_sessions/") && p.endsWith(".json")
                }
                if (hasManifest || sessionJsons.isNotEmpty()) {
                    sessionJsons.size to entries.size
                } else if (hasConversations) {
                    val e = entries.first { stripWrapper(it.name, entries) == "conversations.json" }
                    val arr = JSONArray(readBoundedBytes(zf, e, MAX_SINGLE_ENTRY_BYTES).toString(Charsets.UTF_8))
                    arr.length() to entries.size
                } else {
                    null to entries.size
                }
            }
        }.getOrDefault(null to null)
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
    ): ArchiveImportReport {
        val primary = runCatching {
            ZipFile(file).use { zf ->
                val allEntries = zf.entries().toList().filter { !it.isDirectory && !it.name.contains("__MACOSX") && !it.name.endsWith(".DS_Store") }
                val byPath = LinkedHashMap<String, ZipEntry>()
                for (e in allEntries) {
                    val p = stripWrapper(e.name, allEntries)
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
                        val raw = runCatching { readBoundedBytes(zf, entry, MAX_SINGLE_ENTRY_BYTES).toString(Charsets.UTF_8) }.getOrNull()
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
                    val (sessions, skipped) = importFromJsonBytesWithStats(bytes, savedImageByZipPath)
                    onProgress?.invoke(sessions.size, attachCount)
                    if (sessions.isNotEmpty()) {
                        return@use ArchiveImportReport(sessions, skipped, skippedAttachments, false)
                    }
                }

                // 4. Fallback: any single JSON file inside zip
                for ((path, entry) in byPath) {
                    if (path.endsWith(".json") && path != "manifest.json" && path != "chat_session_index.json" && !path.startsWith("yejian")) {
                        val bytes = runCatching { readBoundedBytes(zf, entry, MAX_SINGLE_ENTRY_BYTES) }.getOrNull() ?: continue
                        val (sessions, skipped) = runCatching { importFromJsonBytesWithStats(bytes, savedImageByZipPath) }
                            .getOrDefault(emptyList<ChatSession>() to 0)
                        if (sessions.isNotEmpty()) {
                            onProgress?.invoke(sessions.size, attachCount)
                            return@use ArchiveImportReport(sessions, skipped, skippedAttachments, false)
                        }
                    }
                }
                throw IllegalStateException("未在压缩包中找到可识别的 DeepSeek / Nuwa 对话记录")
            }
        }
        primary.onSuccess { return it }

        // Sequential ZipInputStream salvage fallback when the ZIP central directory / tail is truncated!
        val salvaged = runCatching { salvageTruncatedZip(file, attachmentStore, onProgress) }.getOrNull()
        if (salvaged != null && salvaged.sessions.isNotEmpty()) {
            return salvaged
        }
        throw primary.exceptionOrNull() ?: IllegalStateException("未在压缩包中找到可识别的 DeepSeek / Nuwa 对话记录")
    }

    private fun salvageTruncatedZip(
        file: File,
        attachmentStore: AttachmentStore?,
        onProgress: ((Int, Int) -> Unit)?,
    ): ArchiveImportReport {
        val rawSessionJsons = LinkedHashMap<String, String>()
        var conversationsBytes: ByteArray? = null
        val savedImageByPath = HashMap<String, String>()
        var attachCount = 0
        var skippedAttachments = 0
        var skippedSessions = 0

        file.inputStream().buffered().use { rawIn ->
            ZipInputStream(rawIn).use { zis ->
                while (true) {
                    val entry = runCatching { zis.nextEntry }.getOrNull() ?: break
                    if (entry.isDirectory || entry.name.contains("__MACOSX") || entry.name.endsWith(".DS_Store")) continue
                    val normalized = entry.name.replace('\\', '/').trimStart('/')
                    val bytes = runCatching {
                        val out = java.io.ByteArrayOutputStream()
                        val buf = ByteArray(16 * 1024)
                        var total = 0L
                        while (true) {
                            val n = zis.read(buf)
                            if (n <= 0) break
                            total += n
                            if (total > MAX_SINGLE_ENTRY_BYTES) throw IllegalStateException("entry too large")
                            out.write(buf, 0, n)
                        }
                        out.toByteArray()
                    }.getOrNull()
                    if (bytes == null || bytes.isEmpty()) {
                        if (normalized.contains("_files/")) skippedAttachments += 1
                        else if (normalized.endsWith(".json")) skippedSessions += 1
                        continue
                    }
                    when {
                        normalized.contains("chat_sessions/") && normalized.contains("_files/") -> {
                            val rel = "chat_sessions/" + normalized.substringAfter("chat_sessions/")
                            if (attachmentStore != null) {
                                val saved = runCatching {
                                    attachmentStore.saveImageContentAddressed(bytes, rel.substringAfterLast('/'))
                                }.getOrNull()
                                if (saved != null) {
                                    savedImageByPath[rel] = saved
                                    attachCount += 1
                                } else {
                                    skippedAttachments += 1
                                }
                            }
                        }
                        normalized.contains("chat_sessions/") && normalized.endsWith(".json") -> {
                            val rel = "chat_sessions/" + normalized.substringAfter("chat_sessions/")
                            rawSessionJsons[rel] = bytes.toString(Charsets.UTF_8)
                        }
                        normalized == "conversations.json" || normalized.endsWith("/conversations.json") -> {
                            conversationsBytes = bytes
                        }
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
            val (legacy, skipped) = runCatching { importFromJsonBytesWithStats(conversationsBytes!!, savedImageByPath) }
                .getOrDefault(emptyList<ChatSession>() to 1)
            out.addAll(legacy)
            skippedSessions += skipped
            onProgress?.invoke(out.size, attachCount)
        }
        return ArchiveImportReport(
            sessions = out,
            skippedSessions = skippedSessions,
            skippedAttachments = skippedAttachments,
            recoveredFromTruncatedZip = true,
        )
    }

    fun importFromJsonBytes(
        bytes: ByteArray,
        savedImageByZipPath: Map<String, String> = emptyMap(),
    ): List<ChatSession> = importFromJsonBytesWithStats(bytes, savedImageByZipPath).first

    fun importFromJsonBytesWithStats(
        bytes: ByteArray,
        savedImageByZipPath: Map<String, String> = emptyMap(),
    ): Pair<List<ChatSession>, Int> {
        val raw = bytes.toString(Charsets.UTF_8).trim()
        if (raw.startsWith("[")) {
            val arr = JSONArray(raw)
            val out = mutableListOf<ChatSession>()
            var skipped = 0
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i)
                val parsed = o?.let { runCatching { parseDeepSeekSessionJson(it, savedImageByZipPath) }.getOrNull() }
                if (parsed != null) out.add(parsed) else skipped += 1
            }
            return out to skipped
        }
        val obj = JSONObject(raw)
        obj.optJSONArray("sessions")?.let { arr ->
            val out = mutableListOf<ChatSession>()
            var skipped = 0
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i)
                val parsed = o?.let { runCatching { parseDeepSeekSessionJson(it, savedImageByZipPath) }.getOrNull() }
                if (parsed != null) out.add(parsed) else skipped += 1
            }
            return out to skipped
        }
        return listOf(parseDeepSeekSessionJson(obj, savedImageByZipPath)) to 0
    }

    // MARK: - Protected Incremental Merge Rules 1–4 (Bit-identical Dual FNV-1a)

    fun mergeSessions(
        incoming: List<ChatSession>,
        existing: List<ChatSession>,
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

        fun materialize(s: ChatSession): ChatSession = if (s.hasLoadedMessages) s else loadExisting(s)

        for (itemRaw in incoming) {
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
            val localPaths = buildSessionPathSignatures(local)
            val incomingPaths = buildSessionPathSignatures(item)
            val localHasExtra = localPaths.any { it !in incomingPaths }
            val incomingHasExtra = incomingPaths.any { it !in localPaths }

            if (!incomingHasExtra) {
                // Rules 1 & 2: Local identical or strictly ahead -> skip without overwriting
                skipped += 1
                if (focusId == null) focusId = local.id
                continue
            }

            if (!localHasExtra) {
                // Rule 3: Local behind -> update messages preserving local attachments & pin
                val nextTitle = item.title.trim().ifEmpty { local.title }
                val nextPinned = local.isPinned || item.isPinned
                val nextPinnedAt = if (nextPinned) (local.pinnedAt ?: item.pinnedAt ?: item.updatedAt) else null
                merged[idx] = local.copy(
                    title = nextTitle,
                    rootMessageId = item.rootMessageId,
                    messages = carryOverLocalAttachments(local, item.messages),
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

            // Rule 4: Both diverged -> guard duplicate D分支·, else fork N分支· + D分支·
            val duplicateBranch = merged.firstOrNull { candidate ->
                candidate.title.startsWith("D分支·") && buildSessionPathSignatures(materialize(candidate)) == incomingPaths
            }
            if (duplicateBranch != null) {
                skipped += 1
                if (focusId == null) focusId = duplicateBranch.id
                continue
            }

            merged[idx] = local.copy(title = withBranchPrefix(local.title, "N分支·"), hasLoadedMessages = true)
            val incomingBranched = item.copy(
                id = UUID.randomUUID().toString(),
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

    fun buildSessionPathSignatures(session: ChatSession): Set<String> {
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
        return memo.values.toHashSet()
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
        return String.format(Locale.US, "%08x%08x", h1.toInt(), h2.toInt())
    }

    private fun messageSignature(msg: ChatMessage): String = if (msg.role == "user") {
        val files = msg.files.joinToString(",") { "${it.name}:${it.size}" }
        "U:${msg.content}|$files"
    } else {
        val joined = msg.blocks.filterIsInstance<ReplyBlock.Text>().joinToString("\n") { it.text }.ifEmpty { msg.content }
        "A:$joined"
    }

    private fun withBranchPrefix(title: String, prefix: String): String {
        val clean = title.trim()
            .removePrefix("N分支·")
            .removePrefix("D分支·")
            .trim()
            .ifEmpty { "未命名对话" }
        return "$prefix$clean"
    }

    private fun carryOverLocalAttachments(local: ChatSession, incoming: List<ChatMessage>): List<ChatMessage> {
        val byId = HashMap<String, FileAttachment>()
        val byKey = HashMap<String, FileAttachment>()
        for (m in local.messages) {
            for (f in m.files) {
                if (f.localFileName != null || f.serverId != null) {
                    byId[f.id] = f
                    byKey["${f.name}:${f.size}"] = f
                }
            }
        }
        if (byId.isEmpty()) return incoming
        return incoming.map { m ->
            if (m.files.isEmpty()) m else m.copy(
                files = m.files.map { f ->
                    val match = byId[f.id] ?: byKey["${f.name}:${f.size}"]
                    if (match != null) {
                        f.copy(
                            localFileName = f.localFileName ?: match.localFileName,
                            serverId = f.serverId ?: match.serverId,
                            serverIdScope = f.serverIdScope ?: match.serverIdScope,
                            mimeType = if (f.mimeType == "application/octet-stream") match.mimeType else f.mimeType,
                        )
                    } else f
                }
            )
        }
    }

    // MARK: - Share Link & Direct ZIP URL Importer

    suspend fun importFromShareInput(
        rawInput: String,
        attachmentStore: AttachmentStore? = null,
        onStage: ((String) -> Unit)? = null,
    ): List<ChatSession> = withContext(Dispatchers.IO) {
        val shareId = extractShareId(rawInput)
        if (shareId != null) {
            onStage?.invoke("正在获取分享对话...")
            return@withContext listOf(fetchShareSession(shareId))
        }
        val urlMatch = Regex("""https?://[^\s<>"'`）)】》]+""").find(rawInput)
            ?: throw IllegalStateException("未识别到有效的 DeepSeek 分享链接或导出包地址")
        val targetUrl = urlMatch.value.trimEnd('.', ',', ';', ':', '!', '?', '。', '，', '；', '：', '！', '？')
        onStage?.invoke("正在下载链接内容...")
        val req = Request.Builder()
            .url(targetUrl)
            .header("User-Agent", SHARE_BROWSER_USER_AGENT)
            .header("Accept", "*/*")
            .get()
            .build()
        httpClient.newCall(req).execute().use { res ->
            val finalUrl = res.request.url.toString()
            extractShareId(finalUrl)?.let { id ->
                onStage?.invoke("正在获取分享对话...")
                return@withContext listOf(fetchShareSession(id))
            }
            if (res.code in setOf(403, 404, 410)) {
                throw IllegalStateException("链接已失效或已过期（HTTP ${res.code}）")
            }
            if (!res.isSuccessful) {
                throw IllegalStateException("下载失败（HTTP ${res.code}）")
            }
            val body = res.body ?: throw IllegalStateException("链接内容为空")
            val tmp = File.createTempFile("nuwa-url-import-", ".download")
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
                    onStage?.invoke("正在解析对话压缩包...")
                    return@withContext importFromZipFile(tmp, attachmentStore)
                }
                if (totalRead <= 512 * 1024) {
                    val html = tmp.readBytes().toString(Charsets.UTF_8)
                    extractShareId(html)?.let { id ->
                        onStage?.invoke("正在获取分享对话...")
                        return@withContext listOf(fetchShareSession(id))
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
        messages.forEachIndexed { idx, m -> if (m.id !in indexById) indexById[m.id] = idx }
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

    private fun parseDeepSeekSessionJson(
        obj: JSONObject,
        savedImageByZipPath: Map<String, String>,
    ): ChatSession {
        val rawId = obj.optString("id", "").trim()
        val sessionId = runCatching { UUID.fromString(rawId).toString() }.getOrElse { UUID.randomUUID().toString() }
        val title = if (obj.isNull("title")) "" else obj.optString("title", "")
        val pinned = obj.optBoolean("pinned", false)
        val createdAt = parseTimestampMs(obj.opt("inserted_at") ?: obj.opt("created_at")) ?: System.currentTimeMillis()
        val updatedAt = parseTimestampMs(obj.opt("updated_at")) ?: createdAt
        val pinnedAt = if (pinned) parseTimestampMs(obj.opt("pinned_at")) ?: updatedAt else null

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

            val msgTs = parseTimestampMs(m.opt("inserted_at") ?: m.opt("created_at")) ?: createdAt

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
                                    val localName = exportPath?.let { savedImageByZipPath[it] }
                                    val isImg = fo.optBoolean("is_image", AttachmentStore.isImageFile(fname, ""))
                                    files.add(
                                        FileAttachment(
                                            id = fo.optString("id", UUID.randomUUID().toString()),
                                            name = fname,
                                            size = fo.optLong("file_size", 0L),
                                            isImage = isImg,
                                            mimeType = AttachmentStore.mimeFromExtension(fname),
                                            localFileName = localName,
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

    private fun stripWrapper(path: String, all: List<ZipEntry>): String {
        val clean = path.trimStart('/')
        if (all.isEmpty()) return clean
        val firstSegs = all.mapNotNull { e ->
            val p = e.name.trimStart('/')
            val slash = p.indexOf('/')
            if (slash > 0) p.substring(0, slash) else null
        }.toSet()
        return if (firstSegs.size == 1 && all.all { it.name.trimStart('/').startsWith("${firstSegs.first()}/") }) {
            clean.removePrefix("${firstSegs.first()}/")
        } else clean
    }

    private fun readBoundedBytes(zf: ZipFile, entry: ZipEntry, maxBytes: Long): ByteArray {
        val declared = entry.size
        // Guard against valid oversize entries while still allowing unknown (-1) or ZIP64 0xFFFFFFFF sentinel via stream cap
        if (declared > maxBytes && declared != 0xFFFFFFFFL) {
            throw IllegalStateException("压缩包单文件体积超过安全上限")
        }
        zf.getInputStream(entry).use { ins ->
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
            return out.toByteArray()
        }
    }

    private fun writeZipEntry(zos: ZipOutputStream, name: String, data: ByteArray) {
        zos.putNextEntry(ZipEntry(name))
        zos.write(data)
        zos.closeEntry()
    }

    private fun formatIso(ms: Long): String {
        val df = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
        df.timeZone = TimeZone.getTimeZone("UTC")
        return df.format(Date(ms))
    }

    private fun parseTimestampMs(raw: Any?): Long? {
        if (raw == null || raw == JSONObject.NULL) return null
        if (raw is Number) {
            val d = raw.toDouble()
            return if (d > 1e12) d.toLong() else (d * 1000.0).toLong()
        }
        val s = raw.toString().trim()
        if (s.isEmpty()) return null
        s.toDoubleOrNull()?.let { d ->
            return if (d > 1e12) d.toLong() else (d * 1000.0).toLong()
        }
        val patterns = listOf(
            "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
            "yyyy-MM-dd'T'HH:mm:ss'Z'",
            "yyyy-MM-dd'T'HH:mm:ss.SSSXXX",
            "yyyy-MM-dd'T'HH:mm:ssXXX",
            "yyyy-MM-dd HH:mm:ss",
        )
        for (p in patterns) {
            runCatching {
                val df = SimpleDateFormat(p, Locale.US)
                df.timeZone = TimeZone.getTimeZone("UTC")
                df.parse(s)?.time
            }.getOrNull()?.let { return it }
        }
        return null
    }
}
