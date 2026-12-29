package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment

/**
 * 模块职责：单轮对话请求的长上下文（1M 通道）主动切入、滞回保持与扩展功能裁剪路由决策器。
 * 调用链与依赖：由普通单聊发送流程与群聊导演（Director）请求流程共同调用；下游依赖 [ContextCompaction.inspectContextStats]、[ContextCompaction.shouldRelease1MMode] 与 [ContextCompaction.projectContextItems]。
 * 核心约束与容错边界：
 * 1. 单轮文件大小查询记忆化（`sizes`）：确保上下文统计与附件投影评估复用完全一致的磁盘体积快照，避免重复 `File.length()` 系统调用或状态漂移。
 * 2. 联网搜索与 URL 互斥保护：开启联网搜索或用户提问中包含 `http(s)://` 链接时禁止主动新切入 1M 通道（保留网页阅读工具能力），且开启搜索时始终设置 `omitExtended = false`。
 */
internal object ContextRouting {
    private val url = Regex("https?://", RegexOption.IGNORE_CASE)
    /** 单轮上下文路由判定结果：包含统计快照、是否驻留 1M 长上下文模式以及是否省略扩展搜索/链接工具。 */
    data class Selection(val stats: ContextStats, val keepLongContext: Boolean, val omitExtended: Boolean)

    /** 评估当前历史 [history]、会话记忆 [session] 与新提问 [question]，输出本轮上下文路由策略 [Selection]。 */
    fun select(
        history: List<ChatMessage>,
        session: ChatSession?,
        question: ChatMessage,
        previouslyLong: Boolean,
        search: Boolean,
        resolveSize: (FileAttachment) -> Long?,
    ): Selection = selectWithRuleText(history, session, question, previouslyLong, search, resolveSize, null)

    /** 与 [select] 相同，但额外读取静态锚定规则原文，使压缩统计、1M 路由与附件释放判断看见真实注入体积。 */
    fun selectWithRuleText(
        history: List<ChatMessage>,
        session: ChatSession?,
        question: ChatMessage,
        previouslyLong: Boolean,
        search: Boolean,
        resolveSize: (FileAttachment) -> Long?,
        readRuleText: ((FileAttachment) -> String?)?,
        documentQuery: String = question.content,
    ): Selection {
        val sizes = mutableMapOf<String, Long?>()
        fun size(file: FileAttachment): Long? {
            val key = file.localFileName ?: return resolveSize(file)
            if (!sizes.containsKey(key)) sizes[key] = resolveSize(file)
            return sizes[key]
        }
        val stats = ContextCompaction.inspectContextStats(
            history, session?.compactions, RequestUsage.contextVersion(session), ::size,
            fixedMemories = session?.fixedMemories.orEmpty(), readRuleText = readRuleText,
        )
        val cost = ContextCompaction.estimateTextTokens(question.content)
        val keep = previouslyLong && !ContextCompaction.shouldRelease1MMode(
            stats.effectiveTokens, cost,
            ContextCompaction.projectContextItems(
                history, session?.compactions, readRuleText = readRuleText, documentQuery = documentQuery,
                currentFiles = question.files, resolveMissingSize = ::size,
            ),
        )
        val enter = !search && !url.containsMatchIn(question.content) &&
            stats.effectiveTokens.toLong() + cost >= ContextCompaction.PROACTIVE_1M_TOKEN_THRESHOLD
        return Selection(stats, keep || enter, !search && (keep || enter))
    }
}
