package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment

/**
 * 模块职责：已激活上下文压缩区间内历史附件的跨摘要透传状态清单构建与用户手动排除（`excludeFromMemory`）开关变更器。
 * 调用链与依赖：由会话记忆管理面板 UI 调用；下游依赖 [ContextCompaction]、[CompactionAttachmentPolicy.attachmentDedupKey] 与 [RequestUsage.contextVersion]。
 * 核心约束与容错边界：
 * 1. 仅作用于当前活跃分支上已生效的压缩摘要区间覆盖轮次；未压缩的近期尾部轮次与当前草稿提问中的附件始终完整保留，不受此开关影响。
 * 2. 按附件去重键聚合展示，优先锚定被透传策略选中的代表实例；切换排除标记时强制将 `compactionsUpdatedAt` 推进至 `max(now, contextVersion + 1)`，确保下游上下文缓存版本立即失效重算。
 */
internal object MemoryAttachments {
    /**
     * 供记忆管理 UI 渲染的单条已压缩轮次历史附件状态项。
     */
    data class Option(
        val key: String,
        val name: String,
        val round: Int,
        val bytes: Long?,
        val selected: Boolean,
        val excluded: Boolean,
    )

    private fun covered(session: ChatSession): Pair<List<ContextRound>, List<ResolvedCompactionSpan>> {
        val rounds = ContextCompaction.contextRounds(session.visibleMessages())
        return rounds to ContextCompaction.resolveActiveCompactions(rounds, session.compactions)
    }

    /** 列出会话当前生效压缩区间内涉及的所有去重附件及其自动透传选中态与用户排除态。 */
    fun list(session: ChatSession, resolveBytes: (FileAttachment) -> Long? = { null }): List<Option> {
        val (rounds, spans) = covered(session)
        val selected = ContextCompaction.selectCarriedAttachmentsBySpan(rounds, spans, resolveBytes)
            .values.flatten().associateBy(CompactionAttachmentPolicy::attachmentDedupKey)
        val options = LinkedHashMap<String, Option>()
        for (span in spans) for (index in span.startRoundIndex..span.endRoundIndex) {
            for (file in rounds[index].question.files) {
                val key = CompactionAttachmentPolicy.attachmentDedupKey(file)
                val chosen = selected[key]
                if (chosen != null && file !== chosen) continue
                val size = file.size.takeIf { it > 0L } ?: resolveBytes(file)?.takeIf { it > 0L }
                options[key] = Option(key, file.name, index + 1, size, chosen != null, file.excludeFromMemory)
            }
        }
        return options.values.sortedWith(compareByDescending<Option> { it.selected }
            .thenByDescending { it.excluded }.thenByDescending { it.round })
    }

    /**
     * 更新生效压缩区间内匹配去重键 [key] 的所有附件实例的 `excludeFromMemory` 标志，并单调递增会话上下文版本号。
     */
    fun setExcluded(session: ChatSession, key: String, excluded: Boolean, now: Long): ChatSession {
        val (rounds, spans) = covered(session)
        val targets = HashSet<String>()
        for (span in spans) for (index in span.startRoundIndex..span.endRoundIndex) {
            targets.add(rounds[index].question.id)
        }
        var changed = false
        val messages = session.messages.map { message ->
            if (message.id !in targets || message.files.isEmpty()) return@map message
            val files = message.files.map { file ->
                if (file.excludeFromMemory != excluded && CompactionAttachmentPolicy.attachmentDedupKey(file) == key) {
                    changed = true
                    file.copy(excludeFromMemory = excluded)
                } else file
            }
            if (files == message.files) message else message.copy(files = files)
        }
        if (!changed) return session
        val revision = RequestUsage.contextVersion(session)
        return session.copy(messages = messages, compactionsUpdatedAt = maxOf(now, revision + 1L))
    }
}
