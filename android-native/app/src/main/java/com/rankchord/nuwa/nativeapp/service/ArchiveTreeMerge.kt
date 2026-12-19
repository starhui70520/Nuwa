package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.SessionImportOutcome
import java.util.UUID

/**
 * 模块职责：对话消息树四规则保护式增量合并引擎（Dual FNV-1a 64-bit 路径签名 + 无损树扩展 + 冲突双分支隔离）。
 * 调用链与依赖：由 [DeepSeekArchiveCodec.mergeSessions] / [DeepSeekArchiveCodec.mergeSessionBatch] 及流式导入事务调用；
 * 下游依赖 [ArchiveSupplement]、[ArchiveMemoryMetadata]、[ArchiveSessionIdentity]。
 * 核心约束与容错边界：
 * 1. 规则 1 & 2（幂等跳过与元数据补全）：若导入树路径多重集是本地子集且附件无冲突，仅补齐缺失附件/摘要后跳过，绝不回退本地新消息。
 * 2. 规则 3（原地扩展）：若本地树是导入树的严格前缀子树且父子映射唯一，则完全复用本地既有消息 UUID（保护摘要锚点与计费引用），仅追加新增节点。
 * 3. 规则 4（双分支隔离）：若双方各自存在独有分支或附件冲突，将本地会话标记为 `N分支·`、导入会话以确定性派生 ID 另存为 `D分支·`，并校验历史已落盘分支以防重复导入无限裂变。
 */
internal object ArchiveTreeMerge {
    private const val MAX_BRANCH_RESOLUTION_ATTEMPTS = 1024
    /**
     * 批量将 [incoming] 导入会话与本地 [existing] 会话列表执行保护式四规则合并，按需通过 [loadExisting] 惰性加载本地消息正文。
     *
     * @param previousBranch 查询当前批次外已持久化历史 `D分支` 会话的回调，用于分叉重导幂等去重。
     */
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

            val conflictingFiles = ArchiveSupplement.conflicts(local, item, localKeys, incomingKeys)
            if (!incomingHasExtra && !conflictingFiles) {
                // A richer backup can fill missing bytes/anchors on a previously imported metadata-only row.
                val enriched = ArchiveSupplement.restore(local, item, localKeys, incomingKeys)
                if (enriched !== local) {
                    merged[idx] = enriched
                    updated++
                    changed.add(local.id)
                    focusId = local.id
                    continue
                }
                // Rules 1 & 2: Local identical or strictly ahead -> skip without overwriting
                skipped += 1
                if (focusId == null) focusId = local.id
                continue
            }

            val extended = if (!localHasExtra && !conflictingFiles) extendLocalTree(local, item, localKeys, incomingKeys) else null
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
                check(attempt < MAX_BRANCH_RESOLUTION_ATTEMPTS) { "分支数量超出上限，已取消合并" }
                branchId = ArchiveSessionIdentity.branch(item, attempt++)
                val candidate = existingById[branchId]?.let { merged[it] } ?: previousBranch(branchId) ?: break
                check(candidate.id == branchId) { "分支标识与本地正文不匹配" }
                val recorded = materialize(candidate)
                val keys = messagePathKeys(recorded)
                val paths = keys.values.groupingBy { it }.eachCount()
                if (incomingPaths.all { (key, count) -> (paths[key] ?: 0) >= count } &&
                    !ArchiveSupplement.conflicts(recorded, item, keys, incomingKeys)
                ) {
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

    /** 计算会话内所有消息节点从根到自身的累积路径签名集合，供外部快速做内容等价性比对。 */
    fun buildSessionPathSignatures(session: ChatSession): Set<String> = messagePathKeys(session).values.toHashSet()

    /**
     * 以非递归记忆化链式回溯计算会话中每条消息（`messageId -> pathHash`）的因果路径哈希，避免深层对话栈溢出。
     */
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

    /**
     * 双路 32-bit FNV-1a 变体组合哈希步进函数（输出 16 位小写十六进制串），跨平台位级一致且零 `Formatter` 临时对象分配。
     */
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

    /** 生成单条消息的内容指纹（区分 user 文本+附件三元组与 assistant 文本块拼接）。 */
    private fun messageSignature(msg: ChatMessage): String = if (msg.role == "user") {
        val files = msg.files.joinToString(",") { "${it.name.length}:${it.name}:${it.size}" }
        "U:${msg.content.length}:${msg.content}|$files"
    } else {
        val joined = msg.blocks.filterIsInstance<ReplyBlock.Text>().joinToString("\n") { it.text }.ifEmpty { msg.content }
        "${msg.role}:$joined"
    }

    /** 为分叉会话标题规范化添加 `N分支·` 或 `D分支·` 前缀（自动剥离旧前缀以防叠加）。 */
    private fun withBranchPrefix(title: String, prefix: String): String {
        val clean = title.trim()
            .removePrefix("N分支·")
            .removePrefix("D分支·")
            .trim()
            .ifEmpty { "未命名对话" }
        return "$prefix$clean"
    }

    /**
     * 尝试将 [local] 作为前缀子树无歧义嵌入 [incoming]：保留所有本地节点原有 UUID 与本地文件绑定，仅追加新增后代并合并压缩摘要。
     * 若存在同签名多候选歧义或父指针不一致则返回 `null`，交由外层走分支隔离规则。
     */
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
                // 同 ID 附件优先匹配；兼容旧归档按顺序对应。无论本地原件是否已存在，都同步 excludeFromMemory 标记（FL-27）。
                val restored = node.files.firstOrNull { it.id == file.id }
                    ?: node.files.getOrNull(index)?.takeIf { it.id == file.id }
                if (restored == null) file else ArchiveSupplement.mergeRetainedAttachment(file, restored)
            }
            source.copy(
                id = remap.getValue(node.id), parentId = parent,
                selectedChildId = node.selectedChildId?.let { remap[it] ?: return null }, files = files,
            )
        }
        val extended = local.copy(rootMessageId = incoming.rootMessageId?.let(remap::get), messages = messages)
        return ArchiveMemoryMetadata.merge(extended, incoming, remap)
    }
}
