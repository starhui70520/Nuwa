package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.FileAttachment

/**
 * 模块职责：重导入同一会话时本地缺失附件实体绑定与压缩记忆元数据的无损补全与冲突检测器。
 * 调用链与依赖：由 [ArchiveTreeMerge.mergeSessionBatch] 在路径集合比对阶段调用；下游委托 [ArchiveMemoryMetadata.merge] 合并新增压缩区间。
 * 核心约束与容错边界：
 * 1. 仅在路径哈希唯一命中同一消息节点（或同 ID 节点）且附件元数据（id、文件名、大小、图片标记）完全一致时，才用新导入包中的本地附件文件补齐原本仅有元数据的空缺引用；
 *    无论本地原件是否已存在，只要匹配到同 ID 附件，均按 `excludeFromMemory` 逻辑或同步“排除出记忆”标记（FL-27）。
 * 2. 若同一因果路径位置上的消息拥有不同 SHA-256 前缀摘要的本地附件文件，判定为附件冲突（[conflicts] 返回 `true`），触发分叉保护，绝不静默覆盖用户既有文件。
 */
    internal object ArchiveSupplement {
    private val localDigest = Regex("""^([a-f0-9]{64}|[a-f0-9]{24})(?:[._]|$)""")
    private fun FileAttachment.digest() = localFileName?.let { localDigest.find(it)?.groupValues?.get(1) }

    /**
     * 合并同一 ID 附件在本地保留条目 [local] 与重导入条目 [incoming] 之间的绑定与非破坏性标记：
     * - 本地尚无原件且元数据一致时补齐 `localFileName` / `mimeType`；
     * - `excludeFromMemory` 按逻辑或同步（用户在任一设备手动排除记忆的污染文档在重导后不得复活），
     *   绝不覆盖本地既有原件绑定（FL-27）。
     */
    fun mergeRetainedAttachment(local: FileAttachment, incoming: FileAttachment): FileAttachment {
        if (local.id != incoming.id) return local
        var next = local
        if (local.localFileName == null && incoming.localFileName != null &&
            local.name == incoming.name && local.size == incoming.size && local.isImage == incoming.isImage
        ) {
            next = next.copy(localFileName = incoming.localFileName, mimeType = incoming.mimeType)
        }
        val excluded = local.excludeFromMemory || incoming.excludeFromMemory
        if (excluded != next.excludeFromMemory) next = next.copy(excludeFromMemory = excluded)
        return next
    }

    /**
     * 检查 [incoming] 与 [local] 在相同路径签名节点上是否存在不兼容的附件数量或内容哈希冲突。
     */
    fun conflicts(
        local: ChatSession, incoming: ChatSession,
        localKeys: Map<String, String>, incomingKeys: Map<String, String>,
    ): Boolean {
        if (incoming.messages.none { it.files.isNotEmpty() }) return false
        val candidates = local.messages.filter { it.files.isNotEmpty() }.groupBy { localKeys[it.id] }
        return incoming.messages.any { node ->
            if (node.files.isEmpty()) return@any false
            val same = candidates[incomingKeys[node.id]] ?: return@any false
            same.none { retained ->
                retained.files.size == node.files.size && node.files.indices.all { i ->
                    val a = node.files[i].digest()
                    val b = retained.files[i].digest()
                    a == null || b == null || a.startsWith(b) || b.startsWith(a)
                }
            }
        }
    }

    /**
     * 在无分叉冲突前提下，利用较完整的 [incoming] 备份为 [local] 补齐缺失的 `localFileName` 附件绑定与增量压缩记忆摘要。
     */
    fun restore(
        local: ChatSession, incoming: ChatSession,
        localKeys: Map<String, String>, incomingKeys: Map<String, String>,
    ): ChatSession {
        if (incoming.compactions.isNullOrEmpty() && incoming.fixedMemoriesUpdatedAt == null && incoming.fixedMemories.isEmpty() &&
            incoming.messages.none { it.files.isNotEmpty() || it.replyEdit?.original != null }
        ) return local
        val byPath = local.messages.groupBy { localKeys[it.id] }
        val remap = mutableMapOf<String, String>()
        val fixed = mutableMapOf<String, List<FileAttachment>>()
        val edits = mutableMapOf<String, ChatMessage>()
        val safeRevisions = uniqueRevisionPaths(incoming, localKeys, incomingKeys)
        for (message in incoming.messages) {
            val matches = byPath[incomingKeys[message.id]] ?: continue
            val old = matches.singleOrNull() ?: matches.singleOrNull { it.id == message.id } ?: continue
            remap[message.id] = old.id
            if (message.id in safeRevisions) recoverOriginal(old, message)?.let { edits[old.id] = it }
            if (message.files.isEmpty() || old.files.isEmpty()) continue
            val incomingById = message.files.associateBy { it.id }
            val files = old.files.mapIndexed { index, file ->
                // 仅在匹配到同 ID 附件时合并；标记变更归档（本地已有原件、无需补全文件名）同样必须在此同步。
                val other = incomingById[file.id]
                    ?: message.files.getOrNull(index)?.takeIf { it.id == file.id }
                    ?: return@mapIndexed file
                mergeRetainedAttachment(file, other)
            }
            if (files != old.files) fixed[old.id] = files
        }
        val enriched = if (fixed.isEmpty() && edits.isEmpty()) local else local.copy(
            messages = local.messages.map { msg ->
                val enriched = edits[msg.id] ?: msg
                fixed[msg.id]?.let { enriched.copy(files = it) } ?: enriched
            },
        )
        return ArchiveMemoryMetadata.merge(enriched, incoming, remap)
    }

    /** Imported IDs may simply be positions in a ZIP. Equal text in sibling branches,
     * including a repeated ancestor, never authorizes transferring a private original. */
    fun uniqueRevisionPaths(incoming: ChatSession, localKeys: Map<String, String>,
                            incomingKeys: Map<String, String>): Set<String> {
        if (incoming.messages.none { it.replyEdit?.original != null }) return emptySet()
        val localCount = localKeys.values.groupingBy { it }.eachCount()
        val incomingCount = incomingKeys.values.groupingBy { it }.eachCount()
        val children = incoming.messages.groupBy { it.parentId }
        val pending = ArrayDeque(children[null].orEmpty())
        val matches = hashSetOf<String>()
        while (pending.isNotEmpty()) {
            val current = pending.removeLast()
            val path = incomingKeys[current.id] ?: continue
            if (localCount[path] != 1 || incomingCount[path] != 1 || !matches.add(current.id)) continue
            pending.addAll(children[current.id].orEmpty())
        }
        return matches
    }

    /** A subsequent private backup can fill in an omitted original for exactly the same revision. */
    fun recoverOriginal(old: ChatMessage, incoming: ChatMessage): ChatMessage? {
        val from = incoming.replyEdit ?: return null
        val to = old.replyEdit ?: return null
        if (to.editedAt != from.editedAt || to.original != null || from.original == null ||
            !ReplyEdits.eligible(old) || !ReplyEdits.eligible(incoming) ||
            old.fullTextContent != incoming.fullTextContent
        ) return null
        val restored = old.copy(replyEdit = from)
        if (old.fullThinkingContent.isNotEmpty() || incoming.fullThinkingContent.isEmpty()) return restored
        val thoughts = incoming.blocks.filterIsInstance<ReplyBlock.Thinking>()
        return restored.copy(
            reasoning = incoming.fullThinkingContent,
            thinkingSeconds = incoming.thinkingSeconds,
            blocks = if (old.blocks.isEmpty()) emptyList() else thoughts + old.blocks.filterNot { it is ReplyBlock.Thinking },
        )
    }
}
