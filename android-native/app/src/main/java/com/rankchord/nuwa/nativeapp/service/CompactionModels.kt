package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment

enum class CompactionScene { CREATIVE, GENERAL }

data class ContextRound(
    val question: ChatMessage,
    val reply: ChatMessage,
)

data class ResolvedCompactionSpan(
    val span: CompactionSpan,
    val startRoundIndex: Int,
    val endRoundIndex: Int,
)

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
)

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

sealed class ProjectedContextItem {
    data class Compaction(
        val span: CompactionSpan,
        val carriedFiles: List<FileAttachment> = emptyList(),
    ) : ProjectedContextItem()
    data class Round(val round: ContextRound) : ProjectedContextItem()
}

data class RecallResult(
    val roundNumbers: List<Int>,
    val spanTitles: List<String>,
    val blockText: String,
)

data class CompactionProgress(
    val done: Int,
    val total: Int,
)
