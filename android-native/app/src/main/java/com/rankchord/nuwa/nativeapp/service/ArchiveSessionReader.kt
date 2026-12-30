package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyEdit
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ServerToolUseInfo
import com.rankchord.nuwa.nativeapp.model.WebFetchResultInfo
import com.rankchord.nuwa.nativeapp.model.WebSearchResultItem
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * 模块职责：DeepSeek 官方导出格式（`messages` 数组或 `mapping` 节点字典）与 Nuwa v3 会话 JSON 的纯内存反序列化器。
 * 调用链与依赖：上游由 [DeepSeekArchiveCodec]、[HistoryJsonStream]、[SharedHistoryReader] 调用；
 * 下游依赖 [ArchiveSessionIdentity]、[ArchivePath]、[ArchiveTimestamps]、[AttachmentStore] 及 [ArchiveMemoryMetadata]。
 * 核心约束与容错边界：
 * 1. 纯函数式解码，绝不直接读写持久化数据库；内嵌图片通过外部注入的 `lookupImage` 映射到本地落盘文件名。
 * 2. 同时兼容树状 `mapping`（含无 `message` 的虚拟桥接父节点，带环路检测与路径压缩）、带 `parent_id` 的数组及无 `parent_id` 的旧线性分享数组。
 * 3. 会话内若出现重复原始消息标识（`id` / `message_id`）或虚拟父节点成环，立即抛异常由外层仅跳过该损坏会话。
 */
internal object ArchiveSessionReader {
    /**
     * 将单条 DeepSeek / Nuwa 会话 [obj] 解析为已规范化消息树与活跃分支指针的 [ChatSession]。
     *
     * @param obj 会话级 JSON 对象。
     * @param lookupImage 根据归档内规范化附件路径查找已导入本地文件名的回调。
     * @param timestamps 当前导入批次复用的有界时间戳解析缓存。
     */
    fun read(
        obj: JSONObject,
        lookupImage: (String) -> String?,
        timestamps: ArchiveTimestamps = ArchiveTimestamps(),
    ): ChatSession {
        val rawId = if (obj.isNull("id")) "" else obj.textOr("id", "").trim()
        val sessionId = ArchiveSessionIdentity.fromExternal(rawId)
        val title = if (obj.isNull("title")) "" else obj.textOr("title", "")
        val pinned = obj.optBoolean("pinned", false)
        val createdAt = timestamps.parse(obj.opt("inserted_at") ?: obj.opt("created_at")) ?: System.currentTimeMillis()
        val updatedAt = timestamps.parse(obj.opt("updated_at")) ?: createdAt
        val pinnedAt = if (pinned) timestamps.parse(obj.opt("pinned_at")) ?: updatedAt else null

        val rawMsgs = mutableListOf<JSONObject>()
        val aliases = HashMap<String, String>()
        val virtualParents = HashMap<String, String?>()
        val mappingParents = HashMap<String, String?>()

        fun JSONObject.optRawIdKey(): String? =
            (if (!isNull("id")) opt("id") else if (!isNull("message_id")) opt("message_id") else null)
                ?.toString()?.takeIf { it.isNotBlank() }

        obj.optJSONArray("messages")?.let { arr ->
            for (i in 0 until arr.length()) arr.optJSONObject(i)?.let { rawMsgs.add(it) }
        }
        val mapping = if (rawMsgs.isEmpty()) obj.optJSONObject("mapping") else null
        if (mapping != null) {
            for (key in mapping.keys()) {
                val node = mapping.optJSONObject(key) ?: continue
                val parent = node.textOr("parent").takeIf { it.isNotBlank() }
                val msg = node.optJSONObject("message")
                if (msg == null) {
                    virtualParents[key] = parent
                    continue
                }
                // The node key, msg.id and msg.message_id are distinct in some official exports.
                val record = if (msg.optRawIdKey() == null) JSONObject(msg.toString()).put("id", key) else msg
                val id = checkNotNull(record.optRawIdKey())
                aliases[key] = id
                mappingParents[id] = parent
                rawMsgs.add(record)
            }
        }
        val linear = mapping == null && rawMsgs.none { it.has("parent_id") }
        rawMsgs.sortBy { it.optLong("id", it.optLong("message_id", Long.MAX_VALUE)) }

        val uuidByRawKey = HashMap<String, String>(rawMsgs.size * 2)
        for (m in rawMsgs) {
            val rawKey = m.optRawIdKey() ?: continue
            // Missing legacy IDs get independent UUIDs below. Reused IDs make parent
            // references ambiguous, so let the archive reader skip this session only.
            require(rawKey !in uuidByRawKey) { "对话含重复消息标识" }
            uuidByRawKey[rawKey] = UUID.randomUUID().toString()
        }

        fun resolveNode(raw: String?): String? {
            var key = raw ?: return null
            if (key in virtualParents) {
                val seen = HashSet<String>()
                while (key in virtualParents) {
                    require(seen.add(key)) { "对话中的虚拟节点循环引用" }
                    val next = virtualParents[key]
                    if (next == null) {
                        seen.forEach { virtualParents[it] = null }
                        return null
                    }
                    key = next
                }
                seen.forEach { virtualParents[it] = key }
            }
            return uuidByRawKey[aliases[key] ?: key]
        }

        val parsedMsgs = mutableListOf<ChatMessage>()
        val parentKeyByUuid = HashMap<String, String?>()

        for (m in rawMsgs) {
            val rawKey = m.optRawIdKey()
            val uuid = rawKey?.let { uuidByRawKey[it] } ?: UUID.randomUUID().toString()
            val roleRaw = m.textOr("role", "").uppercase()
            val frags = m.optJSONArray("fragments")
            val isUser = if (roleRaw.isNotEmpty()) roleRaw == "USER" else {
                frags != null && (0 until frags.length()).any { frags.optJSONObject(it)?.textOr("type") == "REQUEST" }
            }
            val parentKey = if (m.has("parent_id")) m.textOr("parent_id").takeIf { it.isNotBlank() }
                else mappingParents[rawKey]
            val parentUuid = when {
                linear -> parsedMsgs.lastOrNull()?.id
                mapping != null || parentKey == null || parentKey == "0" -> resolveNode(parentKey)
                else -> resolveNode(parentKey)
                    // Old share arrays sometimes omit the referenced ancestor entirely.
                    ?: parsedMsgs.lastOrNull { it.role == if (isUser) "assistant" else "user" }?.id
                    ?: parsedMsgs.lastOrNull()?.id
            }
            parentKeyByUuid[uuid] = parentUuid

            val msgTs = timestamps.parse(m.opt("inserted_at") ?: m.opt("created_at")) ?: createdAt

            if (isUser) {
                val textParts = mutableListOf<String>()
                val files = mutableListOf<FileAttachment>()
                if (frags != null) {
                    for (i in 0 until frags.length()) {
                        val f = frags.optJSONObject(i) ?: continue
                        when (f.textOr("type").uppercase()) {
                            "REQUEST" -> f.textOr("content", "").takeIf { it.isNotEmpty() }?.let { textParts.add(it) }
                            "FILE" -> {
                                val farr = f.optJSONArray("files") ?: JSONArray()
                                for (j in 0 until farr.length()) {
                                    val fo = farr.optJSONObject(j) ?: continue
                                    val fname = fo.textOr("file_name", fo.textOr("name", "file"))
                                    val exportPath = if (fo.isNull("export_path")) null else fo.textOr("export_path", "").takeIf { it.isNotBlank() }
                                    val localName = exportPath?.let { lookupImage(ArchivePath.attachment(it, rawId)) }
                                    val isImg = fo.optBoolean("is_image", AttachmentStore.isImageFile(fname, ""))
                                    files.add(
                                        FileAttachment(
                                            id = fo.textOr("id", UUID.randomUUID().toString()),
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
                    m.textOr("content", "").takeIf { it.isNotEmpty() }?.let { textParts.add(it) }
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
                val statusRaw = m.textOr("status", "FINISHED").uppercase()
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
                    val t = frags.optJSONObject(it)?.textOr("type")?.uppercase()
                    t == "TOOL_OPEN" || t == "TOOL_FIND"
                }

                if (frags != null) {
                    for (i in 0 until frags.length()) {
                        val f = frags.optJSONObject(i) ?: continue
                        when (f.textOr("type").uppercase()) {
                            "THINK" -> {
                                val txt = f.textOr("content", "")
                                val secs = if (f.has("elapsed_secs") && !f.isNull("elapsed_secs")) f.optDouble("elapsed_secs").takeIf { !it.isNaN() } else null
                                if (secs != null) totalThinkSec = (totalThinkSec ?: 0.0) + secs
                                if (txt.isNotEmpty()) {
                                    if (thinkBuf.isNotEmpty()) thinkBuf.append("\n")
                                    thinkBuf.append(txt)
                                    blocks.add(ReplyBlock.Thinking(text = txt, elapsedSeconds = secs))
                                }
                            }
                            "RESPONSE", "TEMPLATE_RESPONSE" -> {
                                val txt = f.textOr("content", "")
                                val isTpl = f.textOr("type").equals("TEMPLATE_RESPONSE", true)
                                if (txt.isNotEmpty()) {
                                    contentBuf.append(txt)
                                    blocks.add(ReplyBlock.Text(text = txt, isTemplate = isTpl))
                                }
                            }
                            "TOOL_SEARCH" -> {
                                val tid = "imp_search_$i"
                                val qArr = f.optJSONArray("queries") ?: JSONArray()
                                val queries = List(qArr.length()) { qArr.textOr(it) }.filter { it.isNotBlank() }
                                val kind = if (hasDeepTool) "deep_search" else "search"
                                val provider = WebSearchProvider.fromId(f.optString(IndependentSearch.PROVIDER_FIELD))
                                blocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, IndependentSearch.name(provider), kind, "search", queries)))
                                val rArr = f.optJSONArray("results") ?: JSONArray()
                                val items = List(rArr.length()) { j ->
                                    rArr.optJSONObject(j)?.let { r ->
                                        val u = r.textOr("url", "").trim()
                                        if (u.isEmpty()) null else WebSearchResultItem(
                                            url = u,
                                            title = r.textOr("title", u).ifBlank { u },
                                            snippet = if (r.isNull("snippet")) null else r.textOr("snippet"),
                                            siteName = if (r.isNull("site_name")) null else r.textOr("site_name"),
                                            siteIcon = if (r.isNull("site_icon")) null else r.textOr("site_icon"),
                                            pageAge = if (r.isNull("published_at")) null else r.textOr("published_at"),
                                        )
                                    }
                                }.filterNotNull()
                                val err = if (f.textOr("status").equals("FAILED", true)) "failed" else null
                                blocks.add(ReplyBlock.WebSearchResult(toolUseId = tid, kind = kind, items = items, errorCode = err))
                            }
                            "TOOL_OPEN" -> {
                                val tid = "imp_open_$i"
                                val u = if (f.isNull("url")) null else f.textOr("url")
                                blocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", "deep_search", "open_page", url = u)))
                                val err = if (f.textOr("status").equals("FAILED", true)) "failed" else null
                                blocks.add(
                                    ReplyBlock.WebFetchResult(
                                        toolUseId = tid,
                                        kind = "open_page",
                                        result = WebFetchResultInfo(
                                            url = u,
                                            title = if (f.isNull("title")) null else f.textOr("title"),
                                            publishedAt = if (f.isNull("published_at")) null else f.textOr("published_at"),
                                            errorCode = err,
                                        ),
                                    )
                                )
                            }
                            "TOOL_FIND" -> {
                                val tid = "imp_find_$i"
                                val pat = f.textOr("pattern", "")
                                blocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_web_search", "deep_search", "find_in_page", pattern = pat)))
                                val err = if (f.textOr("status").equals("FAILED", true)) "failed" else null
                                blocks.add(ReplyBlock.WebFetchResult(toolUseId = tid, kind = "find_in_page", result = WebFetchResultInfo(errorCode = err)))
                            }
                            "READ_LINK" -> {
                                val rArr = f.optJSONArray("results") ?: JSONArray()
                                for (j in 0 until rArr.length()) {
                                    val r = rArr.optJSONObject(j) ?: continue
                                    val tid = "imp_rl_${i}_$j"
                                    val u = if (r.isNull("url")) null else r.textOr("url")
                                    blocks.add(ReplyBlock.ServerToolUse(info = ServerToolUseInfo(tid, "deepseek_read_url", "read_link", "read_link", url = u)))
                                    blocks.add(
                                        ReplyBlock.WebFetchResult(
                                            toolUseId = tid,
                                            kind = "read_link",
                                            signature = if (r.isNull("signature")) null else r.textOr("signature"),
                                            result = WebFetchResultInfo(url = u, title = if (r.isNull("title")) null else r.textOr("title")),
                                        )
                                    )
                                }
                            }
                        }
                    }
                } else {
                    m.textOr("content", "").let { contentBuf.append(it) }
                    m.textOr("reasoning_content", "").let { thinkBuf.append(it) }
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
                        replyEdit = ReplyEdit.parse(m.optJSONObject(ReplyEdit.ARCHIVE_KEY)),
                        prefixEnabled = false,
                        createdAt = msgTs,
                    )
                )
            }
        }

        // Link active branch from current_message_id back to root
        val curRaw = obj.textOr("current_message_id").ifBlank { obj.textOr("current_node") }
        val curUuid = resolveNode(curRaw) ?: parsedMsgs.lastOrNull()?.id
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

        val session = ChatSession(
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
        return ArchiveMemoryMetadata.restore(obj, session, uuidByRawKey)
    }
}
