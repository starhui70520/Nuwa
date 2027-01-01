package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FixedMemoryJson
import java.util.ArrayDeque
import org.json.JSONArray
import org.json.JSONObject

/**
 * 模块职责：Nuwa v3 本地备份归档中上下文压缩记忆（[CompactionSpan]）与自动压缩开关的序列化、校验恢复与增量合并。
 * 调用链与依赖：导出时由 [DeepSeekArchiveCodec]（仅当 `localBackup = true`）调用 [write]；导入时由 [ArchiveSessionReader] 调用 [restore]；
 * 增量合并/补全时由 [ArchiveSupplement] 与 [ArchiveTreeMerge] 调用 [merge]。
 * 核心约束与容错边界：
 * 1. 严禁在导出 JSON 中泄露本地 UUID、远端文件句柄或权限凭据；消息锚点一律映射为会话内单调递增序号 `1..N`。
 * 2. 恢复时通过基于前序区间（Preorder Range）的 [Branches] 校验 `startMessageId`（必须为 user 节点）确实是 `endMessageId`（非 user 节点）的祖先，且覆盖轮数 > 0，拒绝跨分支或倒置的脏摘要区间。
 * 3. 重复导入合并遵循本地优先原则：已存在的摘要 ID 或相同 `(start, end)` 锚点区间绝不被旧备份覆盖。
 */
internal object ArchiveMemoryMetadata {
    private val DOC_TYPE_VALUE = Regex("""^(?:rule_or_persona|reference|one_off|rule_replace:[^\s"']{1,200})$""")

    /**
     * 将会话的压缩摘要区间与 `autoCompact` 配置按导出消息序号表 [number] 写入 v3 会话 JSON 对象。
     */
    fun write(into: JSONObject, session: ChatSession, number: Map<String, Int>) {
        val revision = session.fixedMemoriesUpdatedAt ?: session.fixedMemories.maxOfOrNull { it.updatedAt }
        if (revision != null) {
            into.put("nuwa_fixed_memories", FixedMemoryJson.archive(session.fixedMemories, number))
            into.put("nuwa_fixed_memories_updated_at", revision)
        }
        val items = JSONArray()
        for (span in session.compactions.orEmpty()) {
            val start = number[span.startMessageId] ?: continue
            val end = number[span.endMessageId] ?: continue
            if (span.summary.isBlank()) continue
            items.put(JSONObject().apply {
                put("id", span.id)
                put("startMessageId", start.toString())
                put("endMessageId", end.toString())
                put("title", span.title)
                put("summary", span.summary)
                span.keywords?.let { put("keywords", JSONArray(it)) }
                span.docTypes?.takeIf { it.isNotEmpty() }?.let { types ->
                    val encoded = JSONObject()
                    for ((key, value) in types) {
                    if (key.isNotBlank() && value.isNotBlank() && DOC_TYPE_VALUE.matches(value.trim())) encoded.put(key.trim(), value.trim())
                    }
                    if (encoded.length() > 0) put("docTypes", encoded)
                }
                put("coveredRounds", span.coveredRounds)
                put("originalTokensEstimate", span.originalTokensEstimate)
                put("summaryTokensEstimate", span.summaryTokensEstimate)
                put("createdAt", span.createdAt)
                put("updatedAt", span.updatedAt)
                put("source", span.source.key)
                span.disabled?.let { put("disabled", it) }
                span.editedByUser?.let { put("editedByUser", it) }
            })
        }
        if (items.length() > 0) {
            into.put("nuwa_compactions", items)
            session.compactionsUpdatedAt?.let { into.put("nuwa_compactions_updated_at", it) }
        }
        session.autoCompact?.let { into.put("nuwa_auto_compact", it) }
    }

    /**
     * 从会话 JSON 的 `nuwa_compactions` / `nuwa_auto_compact` 字段恢复压缩记忆元数据，并将外部消息键映射回本地消息 UUID [ids]。
     */
    fun restore(obj: JSONObject, session: ChatSession, ids: Map<String, String>): ChatSession {
        val auto = obj.opt("nuwa_auto_compact") as? Boolean
        val base = if (auto == null) session else session.copy(autoCompact = auto)
        val pins = obj.optJSONArray("nuwa_fixed_memories")?.let { FixedMemoryJson.decode(it, session.messages, ids) }
        val revision = FixedMemoryJson.timestamp(obj.opt("nuwa_fixed_memories_updated_at"))
            ?: pins?.maxOfOrNull { it.updatedAt }
        val result = if (pins == null || revision == null) base else base.copy(
            fixedMemories = pins, fixedMemoriesUpdatedAt = revision,
        )
        val items = obj.optJSONArray("nuwa_compactions") ?: return result
        if (items.length() == 0) return result
        val tree = Branches(session.messages)
        val used = HashSet<String>()
        val spans = mutableListOf<CompactionSpan>()
        for (index in 0 until items.length()) {
            val raw = items.optJSONObject(index) ?: continue
            val id = raw.textOr("id").takeIf { it.isNotBlank() && it.length <= 128 } ?: continue
            val start = ids[raw.textOr("startMessageId")] ?: continue
            val end = ids[raw.textOr("endMessageId")] ?: continue
            val rounds = tree.rounds(start, end) ?: continue
            val summary = (raw.opt("summary") as? String)?.takeIf { it.isNotBlank() } ?: continue
            val docTypes = raw.optJSONObject("docTypes")?.let { encoded ->
                val parsed = linkedMapOf<String, String>()
                val keys = encoded.keys()
                while (keys.hasNext()) {
                    val rawKey = keys.next()
                    val key = rawKey.trim()
                    val value = (encoded.opt(rawKey) as? String)?.trim().orEmpty()
                    if (key.isNotEmpty() && key.length <= 256 && DOC_TYPE_VALUE.matches(value)) parsed[key] = value
                }
                parsed.takeIf { it.isNotEmpty() }
            }
            if (!used.add(id)) continue
            val createdAt = raw.optLong("createdAt", session.updatedAt)
            spans += CompactionSpan(
                id = id,
                startMessageId = start,
                endMessageId = end,
                title = raw.textOr("title"),
                summary = summary,
                keywords = raw.optJSONArray("keywords")?.let { list ->
                    (0 until list.length()).mapNotNull { list.opt(it) as? String }
                },
                source = CompactionSource.fromKey(raw.textOr("source")),
                editedByUser = raw.opt("editedByUser") as? Boolean,
                disabled = raw.opt("disabled") as? Boolean,
                coveredRounds = rounds,
                originalTokensEstimate = raw.optInt("originalTokensEstimate", 0).coerceAtLeast(0),
                summaryTokensEstimate = raw.optInt("summaryTokensEstimate", 0).coerceAtLeast(0),
                createdAt = createdAt,
                updatedAt = raw.optLong("updatedAt", createdAt),
                docTypes = docTypes,
            )
        }
        if (spans.isEmpty()) return result
        return result.copy(
            compactions = spans,
            compactionsUpdatedAt = obj.optLong("nuwa_compactions_updated_at", spans.maxOf { it.updatedAt }),
        )
    }

    /**
     * 基于显式栈迭代构建整棵消息树（含非活跃分支）的 DFS 前序进入/退出时间戳（Euler/Preorder 区间），
     * 以 O(1) 时间判定任意起止节点是否处于同一因果祖先链并计算精确覆盖轮数。
     */
    private class Branches(messages: List<ChatMessage>) {
        private data class Position(val first: Int, val isQuestion: Boolean, val replies: Int, var last: Int = -1)
        private val positions = HashMap<String, Position>()

        init {
            val children = messages.groupBy { it.parentId }
            val stack = ArrayDeque<ChatMessage>()
            children[null]?.forEach(stack::push)
            while (stack.isNotEmpty()) {
                val node = checkNotNull(stack.peek())
                val current = positions[node.id]
                if (current == null) {
                    val replies = positions[node.parentId]?.replies ?: 0
                    val question = node.role == "user"
                    positions[node.id] = Position(positions.size, question, if (question) replies else replies + 1)
                    children[node.id]?.forEach(stack::push)
                } else {
                    current.last = positions.size - 1
                    stack.pop()
                }
            }
        }

        /**
         * 若 [start] 是 user 提问、[end] 是其子树内的助手回复且累计回复轮数 > 0，则返回区间覆盖轮数；否则返回 `null`。
         */
        fun rounds(start: String, end: String): Int? {
            val from = positions[start] ?: return null
            val to = positions[end] ?: return null
            if (!from.isQuestion || to.isQuestion || to.first !in from.first..from.last) return null
            return (to.replies - from.replies).takeIf { it > 0 }
        }
    }

    /**
     * 在增量导入或树扩展时合并远端备份中的补充摘要区间：保留本地全部既有摘要与用户手改内容，仅吸纳 ID 与起止锚点均不冲突的新区间。
     *
     * @param remap 导入会话消息 ID 到本地保留/重映射消息 ID 的映射表。
     */
    fun merge(local: ChatSession, other: ChatSession, remap: Map<String, String>): ChatSession {
        val current = local.compactions.orEmpty()
        val ids = current.mapTo(HashSet()) { it.id }
        val anchors = current.mapTo(HashSet()) { it.startMessageId to it.endMessageId }
        val extra = other.compactions.orEmpty().mapNotNull {
            val start = remap[it.startMessageId] ?: return@mapNotNull null
            val end = remap[it.endMessageId] ?: return@mapNotNull null
            if (!ids.add(it.id) || !anchors.add(start to end)) null
            else it.copy(startMessageId = start, endMessageId = end)
        }
        val result = if (extra.isEmpty()) local else local.copy(
            compactions = current + extra,
            compactionsUpdatedAt = maxOf(local.compactionsUpdatedAt ?: 0L, other.compactionsUpdatedAt ?: 0L),
        )
        // Older archives have no revision. Only a newer, fully remappable snapshot (including
        // an explicit clear) can replace the current collection. Never import a detached note.
        val incoming = other.fixedMemoriesUpdatedAt ?: other.fixedMemories.maxOfOrNull { it.updatedAt } ?: return result
        val previous = local.fixedMemoriesUpdatedAt ?: local.fixedMemories.maxOfOrNull { it.updatedAt } ?: 0L
        if (incoming <= previous) return result
        val pins = other.fixedMemories.map { it.remap(remap) ?: return result }
        if (pins.isNotEmpty()) {
            val index = result.messages.associateBy { it.id }
            if (pins.any { !it.validSource(index) }) return result
        }
        return result.copy(fixedMemories = pins, fixedMemoriesUpdatedAt = incoming)
    }
}
