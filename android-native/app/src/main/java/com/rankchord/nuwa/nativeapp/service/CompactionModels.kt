package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment

/**
 * 模块职责：上下文压缩子系统的核心领域数据模型（场景枚举、有效问答轮次、已解析摘要区间、待压缩目标、上下文统计快照、投影项与本地召回结果）。
 * 调用链与依赖：贯穿 [ContextCompaction]、[CompactionBatch]、[CompactionPrompt]、[CompactionAttachmentPolicy]、[ContextRouting] 及聊天 UI 状态层。
 * 核心约束与容错边界：所有模型均为不可变值语义数据类；轮次下标（`startRoundIndex` / `endRoundIndex`）均为基于当前可见有效轮次列表的 0-based 闭区间。
 */
enum class CompactionScene { CREATIVE, GENERAL }

/** 一对已完成且非拒答、非模板的有效「用户提问 + 助手回复」对话轮次。 */
data class ContextRound(
    val question: ChatMessage,
    val reply: ChatMessage,
)

/** 已成功锚定到当前可见分支轮次下标闭区间 `[startRoundIndex..endRoundIndex]` 的生效压缩摘要。 */
data class ResolvedCompactionSpan(
    val span: CompactionSpan,
    val startRoundIndex: Int,
    val endRoundIndex: Int,
)

/** 单个待提交给摘要模型处理的连续未压缩轮次分块目标（支持二分降级与请求字节上限约束）。 */
data class CompactionTarget(
    val startRoundIndex: Int,
    val endRoundIndex: Int, // inclusive
    val rounds: List<ContextRound>,
    val scene: CompactionScene,
    val title: String,
    val originalTokensEstimate: Int,
    val previousSummaries: List<CompactionSpan>,
    val strippedPreviousSummaries: Boolean = false,
    val byteLimitExclusive: Long = Long.MAX_VALUE,
    // Only complete, earlier, still-anchored originals qualify. Recompute per retry.
    val repeatedRuleIds: Set<String> = emptySet(),
)

/** 当前会话可见分支的上下文容量、压缩覆盖率、实测/估算 Token、手动/自动触发条件及透传附件清点快照。 */
data class ContextStats(
    val totalRounds: Int,
    val compactedRounds: Int,
    val uncompactedRounds: Int,
    val estimatedProjectedTokens: Int,
    val effectiveTokens: Int,
    val pressure: Double,
    val activeCompactions: List<ResolvedCompactionSpan>,
    val disabledCompactions: List<CompactionSpan>,
    val canManualCompact: Boolean,
    val shouldAutoCompact: Boolean,
    val lastMeasuredInputTokens: Int? = null,
    val lastMeasuredRound: Int? = null,
    val measuredBeforeChange: Boolean = false,
    val recentOriginalRounds: Int = 0,
    val uncoveredRoundRanges: List<IntRange> = emptyList(),
    val carriedDocs: Int = 0,
    val carriedImages: Int = 0,
    val omittedDocuments: Int = 0,
    val omittedImages: Int = 0,
    val oversizedRuleDocuments: Int = 0,
)

/** 向底层模型请求构造器投影出的单条上下文元素：一段压缩记忆（附带跨区间透传文件）或一轮原始对话。 */
sealed class ProjectedContextItem {
    data class Compaction(
        val span: CompactionSpan,
        val carriedFiles: List<FileAttachment> = emptyList(),
        // Internal provenance only. Never infer a rule source from a matching display name.
        val anchoredFileIds: Set<String> = emptySet(),
    ) : ProjectedContextItem()
    data class Round(
        val round: ContextRound,
        val requestedDocument: Boolean = false,
    ) : ProjectedContextItem()
}

/** 本地 IDF 历史细节召回命中的原始轮次编号（1-based）、所属摘要标题与注入提示词的 `<recalled_memory>` 文本块。 */
data class RecallResult(
    val roundNumbers: List<Int>,
    val spanTitles: List<String>,
    val blockText: String,
)

/** 批量上下文整理进度快照（已完成区间数 / 总区间数）。 */
data class CompactionProgress(
    val done: Int,
    val total: Int,
)
