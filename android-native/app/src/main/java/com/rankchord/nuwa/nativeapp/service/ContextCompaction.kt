package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import java.lang.ref.WeakReference
import java.util.Locale
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min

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

object ContextCompaction {
    const val PROTECTED_TAIL_ROUNDS = 8
    const val AUTO_COMPACT_UNCOMPACTED_ROUNDS = 20
    const val AUTO_COMPACT_TOKEN_THRESHOLD = 28_000
    const val AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD = 24_000
    const val AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS = 64_000
    const val PROACTIVE_1M_TOKEN_THRESHOLD = 31_000
    const val PROACTIVE_1M_RELEASE_TOKEN_THRESHOLD = 27_000
    const val AUTO_MIN_COMPACTABLE_ROUNDS = 10
    const val AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS = 6
    const val MAX_COMPACT_ROUNDS_PER_SPAN = 25
    const val MAX_COMPACT_TOKENS_PER_SPAN = 26_000
    const val BATCH_MAX_ROUNDS_PER_SPAN = 40
    const val BATCH_MAX_TOKENS_PER_SPAN = 32_000
    const val MANUAL_MIN_TAIL_ROUNDS = 2
    const val MANUAL_MIN_COMPACTABLE_ROUNDS = 2
    const val DISPLAY_CONTEXT_WINDOW_TOKENS = 1_000_000
    const val BATCH_COMPACT_CONCURRENCY = 3
    const val MAX_PREVIOUS_SUMMARIES_IN_PROMPT = 3
    const val MAX_HANDOFF_CHARS = 36_000
    const val HANDOFF_TAIL_ROUNDS_WITH_MEMORY = 4
    const val HANDOFF_TAIL_ROUNDS_NO_MEMORY = 6
    const val STALE_USAGE_RATIO_THRESHOLD = 0.3
    const val MAX_CARRIED_COMPACTION_DOCS = 4
    const val MAX_CARRIED_COMPACTION_IMAGES = 6
    const val MAX_CARRIED_PLAIN_TEXT_DOC_BYTES = 40L * 1024L
    const val MAX_CARRIED_RULE_TEXT_DOC_BYTES = 80L * 1024L
    const val MAX_CARRIED_RICH_DOC_BYTES = 5L * 1024L * 1024L
    const val MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE = 6_000
    const val MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK = 16_000

    private val RULE_ATTACHMENT_SIGNAL_REGEX = Regex(
        """格式|规则|要求|设定|人设|模板|注意事项|禁忌|文风|字数|环境描写|对话|提示词|指令|世界观|角色卡|背景|大纲|禁止|必须|不要|切记|规范|遵守|strict|rule|format|prompt|style|guideline""",
        RegexOption.IGNORE_CASE,
    )
    private val RULE_REPLY_ACK_REGEX = Regex(
        """明白|收到|好的|严格遵守|严格按照|遵循|按照.{0,8}格式|记住|规则|要求|设定|环境描写|已了解"""
    )
    private val HASH_PREFIX_REGEX = Regex("""^([0-9a-fA-F]{24,64})(?:_|\.)""")
    private val PLAIN_TEXT_DOC_EXTS = setOf(
        "txt", "md", "markdown", "mkd", "json", "json5", "jsonl", "csv", "tsv",
        "yaml", "yml", "toml", "ini", "cfg", "conf", "log", "xml", "html", "htm",
        "srt", "vtt", "rst", "adoc", "org",
    )

    private val CREATIVE_SCENE_REGEX = Regex(
        """角色扮演|扮演|人设|世界观|小说|剧情|伏笔|口癖|第一章|第一卷|章节|主控|设定|修仙|穿越|重生|旁白|内心独白|叙事视角|续写|文学创作|散文|独白|对手戏|以.{1,12}的口吻|情感陪伴|陪我说说话|抱抱我|别离开我|陪在我身边|「[^」]{2,}」|『[^』]{2,}』|(?:他|她)[^。\n]{0,12}(?:说道|低声|轻笑|皱眉|冷声|问道)"""
    )
    private val KEYWORDS_TAIL_REGEX = Regex("""\n*<!--\s*KEYWORDS:\s*([^\n]+?)\s*-->\s*$""", RegexOption.IGNORE_CASE)
    private val RECALL_INTENT_REGEX = Regex(
        """记得|记不记得|来着|当初|之前|最早|上次|那次|那块|那半张|那个|刻着|写着|发誓|答应|说过|原话|临终|临走|叫什么|具体|背错|暗号|押的|真名|付出|失去|记得吗"""
    )
    private val ASCII_TERM_REGEX = Regex("""[A-Za-z0-9][A-Za-z0-9._-]{1,}""")
    private val QUOTED_TERM_REGEX = Regex("""[「『“"]([^「『“"」』”]{2,12})[」』”"]""")
    private val CJK_RUN_REGEX = Regex("""[\u4e00-\u9fff]{2,}""")

    private val RECALL_STOP_WORDS = setOf(
        "什么", "怎么", "为什么", "不是", "没有", "可以", "这个", "那个", "一个", "我们", "你们", "他们", "她们",
        "自己", "知道", "觉得", "现在", "时候", "因为", "所以", "但是", "如果", "就是", "还是", "已经", "一下",
        "一点", "这样", "那样", "这里", "那里", "大家", "其实", "应该", "需要", "可能", "一定", "非常", "比较",
        "然后", "接着", "继续", "开始", "之后", "以前", "记得", "来着",
    )

    fun contextRounds(visibleMessages: List<ChatMessage>): List<ContextRound> {
        val out = mutableListOf<ContextRound>()
        var i = 0
        while (i + 1 < visibleMessages.size) {
            val q = visibleMessages[i]
            val r = visibleMessages[i + 1]
            if (q.role == "user" &&
                r.role == "assistant" &&
                (r.status == ReplyStatus.DONE || r.status == ReplyStatus.STOPPED) &&
                r.stopReason != "refusal" &&
                !r.hasTemplateBlock &&
                r.fullTextContent.isNotEmpty()
            ) {
                out.add(ContextRound(q, r))
                i += 2
            } else {
                i += 1
            }
        }
        return out
    }

    // A String hash is only a lookup hint. Confirm equality without pinning old
    // conversation content in the process after the user leaves a long chat.
    private class TokenEstimate(val text: WeakReference<String>, val tokens: Int)
    private val tokenEstimateCache = object : LinkedHashMap<Int, TokenEstimate>(512, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Int, TokenEstimate>?): Boolean = size > 4096
    }

    fun estimateTextTokens(text: String): Int {
        if (text.isEmpty()) return 0
        val cacheKey = if (text.length >= 64) text.hashCode() else null
        if (cacheKey != null) {
            val entry = synchronized(tokenEstimateCache) { tokenEstimateCache[cacheKey] }
            if (entry != null && entry.text.get() == text) return entry.tokens
        }
        var cjk = 0
        var other = 0
        for (ch in text) {
            val code = ch.code
            if (code in 0x4E00..0x9FFF || code in 0x3400..0x4DBF || code in 0x3000..0x303F || code in 0xFF00..0xFFEF) {
                cjk += 1
            } else {
                other += 1
            }
        }
        // DeepSeek BPE tokenizer encodes Chinese at ~0.6-0.65 tokens/char; avoids 2.5x overestimation prematurely triggering 1M channel
        val est = max(1, ceil(cjk * 0.65 + other * 0.3).toInt())
        if (cacheKey != null) {
            synchronized(tokenEstimateCache) {
                tokenEstimateCache[cacheKey] = TokenEstimate(WeakReference(text), est)
            }
        }
        return est
    }

    fun estimateRoundTokens(round: ContextRound): Int =
        estimateTextTokens(round.question.content) + estimateTextTokens(round.reply.fullTextContent) + 16

    fun formatTokens(n: Int): String = when {
        n >= 1_000_000 -> String.format(Locale.US, "%.2fM", n / 1_000_000.0)
        n >= 1_000 -> String.format(Locale.US, "%.1fk", n / 1_000.0)
        else -> n.toString()
    }

    fun detectScene(
        rounds: List<ContextRound>,
        sessionRounds: List<ContextRound>? = null,
        activeCompactions: List<ResolvedCompactionSpan>? = null,
    ): CompactionScene {
        fun scoreSample(sampleRounds: List<ContextRound>): Int {
            var score = 0
            val headCount = min(sampleRounds.size, 6)
            for (i in 0 until headCount) {
                val r = sampleRounds[i]
                score += CREATIVE_SCENE_REGEX.findAll("${r.question.content}\n${r.reply.fullTextContent}").count()
                if (score >= 3) return score
            }
            if (sampleRounds.size > headCount) {
                val tailStart = max(headCount, sampleRounds.size - 4)
                for (i in tailStart until sampleRounds.size) {
                    val r = sampleRounds[i]
                    score += CREATIVE_SCENE_REGEX.findAll("${r.question.content}\n${r.reply.fullTextContent}").count()
                    if (score >= 3) return score
                }
            }
            return score
        }

        if (scoreSample(rounds) >= 3) return CompactionScene.CREATIVE
        if (activeCompactions?.any { it.span.title.contains("剧情记忆") } == true) {
            return CompactionScene.CREATIVE
        }
        if (sessionRounds != null && sessionRounds !== rounds && scoreSample(sessionRounds) >= 3) {
            return CompactionScene.CREATIVE
        }
        return CompactionScene.GENERAL
    }

    fun recentPreviousSummaries(
        active: List<ResolvedCompactionSpan>,
        beforeRoundIndex: Int,
    ): List<CompactionSpan> {
        val preceding = active.filter { it.endRoundIndex < beforeRoundIndex }.map { it.span }
        if (preceding.size <= MAX_PREVIOUS_SUMMARIES_IN_PROMPT) return preceding
        // Always retain the opening Round 1..N persona/style/worldview anchor + most recent blocks
        return listOf(preceding.first()) + preceding.takeLast(MAX_PREVIOUS_SUMMARIES_IN_PROMPT - 1)
    }

    fun recentPreviousSummariesForMessages(
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        beforeRoundIndex: Int,
    ): List<CompactionSpan> {
        val rounds = contextRounds(visibleMessages)
        val active = resolveActiveCompactions(rounds, compactions)
        return recentPreviousSummaries(active, beforeRoundIndex)
    }

    fun resolveActiveCompactions(
        rounds: List<ContextRound>,
        compactions: List<CompactionSpan>?,
    ): List<ResolvedCompactionSpan> {
        if (compactions.isNullOrEmpty() || rounds.isEmpty()) return emptyList()
        val startIndexById = HashMap<String, Int>(rounds.size * 2)
        val endIndexById = HashMap<String, Int>(rounds.size * 2)
        rounds.forEachIndexed { idx, r ->
            startIndexById[r.question.id] = idx
            endIndexById[r.reply.id] = idx
        }
        val candidates = compactions.mapNotNull { span ->
            if (span.disabled == true || span.summary.isBlank()) return@mapNotNull null
            val s = startIndexById[span.startMessageId] ?: return@mapNotNull null
            val e = endIndexById[span.endMessageId] ?: return@mapNotNull null
            if (s > e) return@mapNotNull null
            ResolvedCompactionSpan(span, s, e)
        }.sortedWith(
            compareBy<ResolvedCompactionSpan> { it.startRoundIndex }
                .thenByDescending { it.endRoundIndex - it.startRoundIndex }
                .thenByDescending { it.span.updatedAt }
        )

        val accepted = mutableListOf<ResolvedCompactionSpan>()
        var coveredUntil = -1
        for (c in candidates) {
            if (c.startRoundIndex > coveredUntil) {
                accepted.add(c)
                coveredUntil = c.endRoundIndex
            }
        }
        return accepted
    }

    fun disabledCompactions(
        compactions: List<CompactionSpan>?,
        rounds: List<ContextRound>? = null,
    ): List<CompactionSpan> {
        val raw = compactions.orEmpty().filter { it.disabled == true }
        if (rounds == null || raw.isEmpty()) return raw
        val startIds = rounds.map { it.question.id }.toHashSet()
        val endIds = rounds.map { it.reply.id }.toHashSet()
        return raw.filter { it.startMessageId in startIds && it.endMessageId in endIds }
    }

    fun inspectContextStats(
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        compactionsUpdatedAt: Long?,
        resolveMissingSize: ((FileAttachment) -> Long?)? = null,
    ): ContextStats {
        val rounds = contextRounds(visibleMessages)
        val active = resolveActiveCompactions(rounds, compactions)
        val disabled = disabledCompactions(compactions, rounds)

        val coveredFlags = BooleanArray(rounds.size)
        var compactedCount = 0
        var projectedTokens = 0
        for (a in active) {
            // Saved estimates can come from a different tokenizer or a previous edit.
            projectedTokens += estimateTextTokens(a.span.summary)
            for (i in a.startRoundIndex..a.endRoundIndex) {
                if (!coveredFlags[i]) {
                    coveredFlags[i] = true
                    compactedCount += 1
                }
            }
        }
        var uncompactedTokens = 0
        for (i in rounds.indices) {
            if (!coveredFlags[i]) {
                val rt = estimateRoundTokens(rounds[i])
                projectedTokens += rt
                uncompactedTokens += rt
            }
        }

        val latestCompactionTs = max(
            compactionsUpdatedAt ?: 0L,
            compactions?.maxOfOrNull { it.updatedAt } ?: 0L,
        )
        var latestUsageInput: Int? = null
        var measured: Int? = null
        var measuredRound: Int? = null
        var beforeChange = false
        for (i in rounds.indices.reversed()) {
            val reply = rounds[i].reply
            val usage = reply.usage ?: continue
            val inp = usage.measuredInput ?: continue
            if (inp <= 0) continue
            measured = inp
            measuredRound = i + 1
            beforeChange = usage.contextVersion?.let { it != latestCompactionTs }
                ?: (reply.createdAt <= latestCompactionTs)
            if (!beforeChange &&
                (projectedTokens == 0 || inp >= projectedTokens * STALE_USAGE_RATIO_THRESHOLD)
            ) {
                latestUsageInput = inp
            }
            break
        }

        val effectiveTokens = latestUsageInput ?: projectedTokens
        // Both the label and gauge always describe the same local estimate.
        val pressure = min(1.0, projectedTokens.toDouble() / DISPLAY_CONTEXT_WINDOW_TOKENS.toDouble())
        val uncompactedCount = rounds.size - compactedCount

        val manualTailKeep = if (uncompactedCount >= 10) PROTECTED_TAIL_ROUNDS else MANUAL_MIN_TAIL_ROUNDS
        val manualRanges = uncoveredRanges(rounds.size, coveredFlags, manualTailKeep)
        // The manual button can intentionally shrink the last eight turns to two on a
        // second pass. Those six turns are still recent, not failures from the prior pass.
        val olderRanges = uncoveredRanges(rounds.size, coveredFlags, PROTECTED_TAIL_ROUNDS)
        val olderOriginalRounds = olderRanges.sumOf { (start, end) -> end - start + 1 }
        val inventory = MemoryInventory()
        val carried = retainedFiles(rounds, active, resolveMissingSize, inventory).values.flatten()
        val canManual = manualRanges.any { (s, e) -> (e - s + 1) >= MANUAL_MIN_COMPACTABLE_ROUNDS }

        val autoRanges = uncoveredRanges(rounds.size, coveredFlags, PROTECTED_TAIL_ROUNDS)
            .filter { (s, e) -> (e - s + 1) >= MANUAL_MIN_COMPACTABLE_ROUNDS }
        val autoCompactableTotal = autoRanges.sumOf { (s, e) -> e - s + 1 }
        val autoTokenTriggered = if (active.isEmpty()) {
            effectiveTokens >= AUTO_COMPACT_TOKEN_THRESHOLD
        } else {
            uncompactedTokens >= AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD
        }
        val shouldAuto = (
            (uncompactedCount >= AUTO_COMPACT_UNCOMPACTED_ROUNDS || autoTokenTriggered) &&
                autoCompactableTotal >= AUTO_MIN_COMPACTABLE_ROUNDS
            ) || (
            effectiveTokens >= AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS &&
                autoCompactableTotal >= AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS
            )

        return ContextStats(
            totalRounds = rounds.size,
            compactedRounds = compactedCount,
            uncompactedRounds = uncompactedCount,
            estimatedProjectedTokens = projectedTokens,
            effectiveTokens = effectiveTokens,
            pressure = pressure,
            activeCompactions = active,
            disabledCompactions = disabled,
            canManualCompact = canManual,
            shouldAutoCompact = shouldAuto,
            lastMeasuredInputTokens = measured,
            lastMeasuredRound = measuredRound,
            measuredBeforeChange = beforeChange,
            recentOriginalRounds = uncompactedCount - olderOriginalRounds,
            uncoveredRoundRanges = olderRanges.map { (start, end) -> (start + 1)..(end + 1) },
            carriedDocs = carried.count { !it.isImage },
            carriedImages = carried.count { it.isImage },
            omittedDocuments = inventory.docs.size - carried.count { !it.isImage },
            omittedImages = inventory.images.size - carried.count { it.isImage },
            oversizedRuleDocuments = inventory.largeRules.size,
        )
    }

    private fun uncoveredRanges(total: Int, covered: BooleanArray, tailKeep: Int): List<Pair<Int, Int>> {
        val limit = total - tailKeep
        if (limit <= 0) return emptyList()
        val out = mutableListOf<Pair<Int, Int>>()
        var start = -1
        for (i in 0 until limit) {
            if (!covered[i]) {
                if (start == -1) start = i
            } else if (start != -1) {
                out.add(start to (i - 1))
                start = -1
            }
        }
        if (start != -1) out.add(start to (limit - 1))
        return out
    }

    fun selectBatchCompactionTargets(
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        isAuto: Boolean,
        compactionsUpdatedAt: Long? = null,
    ): List<CompactionTarget> {
        val rounds = contextRounds(visibleMessages)
        val active = resolveActiveCompactions(rounds, compactions)
        val covered = BooleanArray(rounds.size)
        var compactedCount = 0
        for (a in active) {
            for (i in a.startRoundIndex..a.endRoundIndex) {
                if (!covered[i]) {
                    covered[i] = true
                    compactedCount += 1
                }
            }
        }
        val uncompactedCount = rounds.size - compactedCount
        var remainingUncompacted = uncompactedCount
        var remainingUncompactedTokens = rounds.indices.sumOf { idx -> if (!covered[idx]) estimateRoundTokens(rounds[idx]) else 0 }
        var remainingProjectedTokens = active.sumOf { estimateTextTokens(it.span.summary) } + remainingUncompactedTokens
        val statsForAuto = if (isAuto) inspectContextStats(visibleMessages, compactions, compactionsUpdatedAt) else null
        if (isAuto && statsForAuto?.shouldAutoCompact != true) {
            return emptyList()
        }
        var remainingEffectiveTokens = statsForAuto?.effectiveTokens ?: remainingProjectedTokens

        val tailKeep = if (isAuto || uncompactedCount >= 10) PROTECTED_TAIL_ROUNDS else MANUAL_MIN_TAIL_ROUNDS
        val ranges = uncoveredRanges(rounds.size, covered, tailKeep)
            .filter { (s, e) -> (e - s + 1) >= MANUAL_MIN_COMPACTABLE_ROUNDS }
        val maxRounds = if (isAuto) MAX_COMPACT_ROUNDS_PER_SPAN else BATCH_MAX_ROUNDS_PER_SPAN
        val maxTokens = if (isAuto) MAX_COMPACT_TOKENS_PER_SPAN else BATCH_MAX_TOKENS_PER_SPAN

        val targets = mutableListOf<CompactionTarget>()
        outer@ for ((rangeStart, rangeEnd) in ranges) {
            var cursor = rangeStart
            while (cursor <= rangeEnd) {
                if (rangeEnd - cursor + 1 < MANUAL_MIN_COMPACTABLE_ROUNDS) break
                var end = cursor
                var tokens = estimateRoundTokens(rounds[cursor])
                while (end + 1 <= rangeEnd) {
                    val nextCount = (end + 1) - cursor + 1
                    val nextTok = tokens + estimateRoundTokens(rounds[end + 1])
                    if (nextCount > maxRounds || (nextTok > maxTokens && nextCount > MANUAL_MIN_COMPACTABLE_ROUNDS)) {
                        break
                    }
                    end += 1
                    tokens = nextTok
                }
                // Avoid stranding a 1-round orphan at tail of range
                val remaining = rangeEnd - end
                if (!isAuto && remaining in 1..5 && end - cursor + 1 >= 8) {
                    // Borrow from the preceding range only while both ranges remain within the
                    // current limits. The protected recent turns are never part of this range.
                    var rightTokens = (end + 1..rangeEnd).sumOf { estimateRoundTokens(rounds[it]) }
                    val desired = (rangeEnd - cursor + 1) / 2
                    while (rangeEnd - end < desired && end - cursor + 1 > MANUAL_MIN_COMPACTABLE_ROUNDS) {
                        val moved = estimateRoundTokens(rounds[end])
                        if (rightTokens.toLong() + moved > maxTokens) break
                        rightTokens += moved
                        tokens -= moved
                        end--
                    }
                }
                if (rangeEnd - end == 1 && (end - cursor + 1) > MANUAL_MIN_COMPACTABLE_ROUNDS) {
                    tokens -= estimateRoundTokens(rounds[end])
                    end -= 1
                }
                val slice = rounds.subList(cursor, end + 1)
                val chunkScene = detectScene(slice, sessionRounds = rounds, activeCompactions = active)
                val chunkTitle = makeSpanTitle(chunkScene, cursor + 1, end + 1)
                val prevSummaries = recentPreviousSummaries(active, cursor)
                targets.add(
                    CompactionTarget(
                        startRoundIndex = cursor,
                        endRoundIndex = end,
                        rounds = slice,
                        scene = chunkScene,
                        title = chunkTitle,
                        originalTokensEstimate = tokens,
                        previousSummaries = prevSummaries,
                    )
                )
                remainingUncompacted = (remainingUncompacted - slice.size).coerceAtLeast(0)
                remainingUncompactedTokens = (remainingUncompactedTokens - tokens).coerceAtLeast(0)
                remainingProjectedTokens = (remainingProjectedTokens - tokens + 900).coerceAtLeast(0)
                remainingEffectiveTokens = (remainingEffectiveTokens - tokens + 900).coerceAtLeast(0)
                val stillNeedsAutoTokens =
                    remainingUncompactedTokens >= AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD ||
                        remainingEffectiveTokens >= AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS
                if (isAuto &&
                    remainingUncompacted < AUTO_COMPACT_UNCOMPACTED_ROUNDS &&
                    !stillNeedsAutoTokens
                ) {
                    break@outer
                }
                cursor = end + 1
            }
        }
        return targets
    }

    fun splitCompactionTarget(target: CompactionTarget): Pair<CompactionTarget, CompactionTarget>? {
        if (target.rounds.size < 4) return null
        val mid = target.rounds.size / 2
        val leftRounds = target.rounds.subList(0, mid)
        val rightRounds = target.rounds.subList(mid, target.rounds.size)
        val leftEnd = target.startRoundIndex + mid - 1
        val rightStart = target.startRoundIndex + mid
        val left = CompactionTarget(
            startRoundIndex = target.startRoundIndex,
            endRoundIndex = leftEnd,
            rounds = leftRounds,
            scene = target.scene,
            title = makeSpanTitle(target.scene, target.startRoundIndex + 1, leftEnd + 1),
            originalTokensEstimate = leftRounds.sumOf { estimateRoundTokens(it) },
            previousSummaries = target.previousSummaries,
            strippedPreviousSummaries = target.strippedPreviousSummaries,
        )
        val right = CompactionTarget(
            startRoundIndex = rightStart,
            endRoundIndex = target.endRoundIndex,
            rounds = rightRounds,
            scene = target.scene,
            title = makeSpanTitle(target.scene, rightStart + 1, target.endRoundIndex + 1),
            originalTokensEstimate = rightRounds.sumOf { estimateRoundTokens(it) },
            previousSummaries = target.previousSummaries,
            strippedPreviousSummaries = target.strippedPreviousSummaries,
        )
        return left to right
    }

    fun makeSpanTitle(scene: CompactionScene, startRound1Based: Int, endRound1Based: Int): String =
        if (scene == CompactionScene.CREATIVE) {
            "第 $startRound1Based–$endRound1Based 轮剧情记忆"
        } else {
            "第 $startRound1Based–$endRound1Based 轮对话记忆"
        }

    fun compactionSystemPrompt(scene: CompactionScene): String = if (scene == CompactionScene.CREATIVE) {
        """
        你是一位专业的小说编辑与剧情档案员，擅长为长篇写作与角色扮演整理高保真、低幻觉的记忆档案。
        你必须严格遵守以下规则：
        1. 忠实原文：严禁编造、脑补对话中未发生的事件、台词或心理活动。
        2. 保留专有名词：所有人名、昵称、地名、组织、招式、道具、特定称呼与角色口癖必须原样保留。未明确的性别或关系保持未知，不根据名字猜测代词。
        3. 硬性规则零损耗：用户提出的任何格式规范、对话排版、环境/心理描写要求、字数或次数限制、人称视角、写作禁忌及附件中的规则，无论出现在开篇还是对话中途，必须逐条原样保留，严禁省略、合并或模糊概括。
        4. 增量不重复（硬性规则除外）：若提供了既有记忆，剧情与状态仅总结本次新增片段，不要重复抄写未变化剧情；但本段出现或重申的任何格式、篇幅、禁忌等硬性写作约束仍须完整保留。
        5. 直接输出记忆档案正文，不要输出任何开场白或元解释。
        """.trimIndent()
    } else {
        """
        你是一位严谨的对话上下文整理助手，擅长为长对话（日常咨询、学习、分析、技术协作等）提炼高保真、低冗余的阶段记忆。
        你必须严格遵守以下规则：
        1. 忠实原文：严禁编造对话中未出现的结论、数字、参数或事实。
        2. 硬性规则零损耗：人名、项目名、文件路径、代码标识、明确的数字/日期、输出格式规范、字数/次数约束及附件里的要求，无论出现在开篇还是中途，必须逐条原样保留。
        3. 增量不重复（硬性规范除外）：若提供了既有记忆，仅总结本次新增片段，不要重复抄写未变化内容；但本段出现或重申的输出格式与硬性约束必须完整保留。
        4. 高信息密度：删去客套寒暄与重复解释，保留目标、已定结论、关键依据与待办事项。
        5. 直接输出整理后的正文，不要输出任何开场白或元解释。
        """.trimIndent()
    }

    fun buildCompactionUserPrompt(
        scene: CompactionScene,
        target: CompactionTarget,
        attachmentTextResolver: ((FileAttachment) -> String?)? = null,
    ): String {
        val sections = mutableListOf<String>()
        if (target.previousSummaries.isNotEmpty()) {
            val prev = target.previousSummaries.joinToString("\n\n") { "[${it.title}]\n${it.summary}" }
            sections.add("【既有记忆（仅供参考，请勿重复抄写未变化剧情；若本段重申或补充了硬性格式/写作规则仍须完整记录）】\n$prev")
        }
        val start1 = target.startRoundIndex + 1
        val end1 = target.endRoundIndex + 1
        val isOpeningBlock = start1 == 1
        var remainingAttachmentBudget = MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK
        val transcript = target.rounds.mapIndexed { idx, r ->
            val rawUserText = r.question.content.trim()
            val attachmentNotes = buildList {
                for (f in r.question.files) {
                    if (f.excludeFromMemory) continue
                    if (!f.isImage && attachmentTextResolver != null && remainingAttachmentBudget > 256) {
                        val extracted = runCatching { attachmentTextResolver(f) }.getOrNull()?.trim().orEmpty()
                        if (extracted.isNotEmpty()) {
                            val cap = min(MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE, remainingAttachmentBudget)
                            val clamped = DocumentExcerpt.fit(extracted, cap)
                            remainingAttachmentBudget = (remainingAttachmentBudget - clamped.length).coerceAtLeast(0)
                            add("【附带文档：《${f.name}》内容】\n$clamped")
                            continue
                        }
                    }
                    if (f.isImage) {
                        add("【附带图片：《${f.name}》（仅依据对话文字记录已提及的要点，不猜测图片内容）】")
                    } else {
                        add("【附带文档：《${f.name}》（仅依据对话文字记录已提及的要点，不猜测文档内容）】")
                    }
                }
            }
            val userText = buildString {
                if (rawUserText.isNotEmpty()) append(rawUserText)
                if (attachmentNotes.isNotEmpty()) {
                    if (isNotEmpty()) append("\n\n")
                    append(attachmentNotes.joinToString("\n\n"))
                }
            }.ifEmpty { "（附件消息）" }
            val replyText = r.reply.fullTextContent.trim()
            "--- 第 ${start1 + idx} 轮 ---\n【用户】\n$userText\n\n【助手】\n$replyText"
        }.joinToString("\n\n")
        sections.add("【本次需要整理的对话片段（第 $start1–$end1 轮）】\n$transcript")

        val instructions = if (scene == CompactionScene.CREATIVE) {
            val anchorHint = if (isOpeningBlock) {
                "（完整提炼角色性格、称呼、口癖、文风要求与世界观规则）"
            } else {
                "（仅记录本段新增或变更的设定）"
            }
            """
            只输出本段有依据的内容。明确规定的硬性约束保留原文，风格偏好用简短原句或例句记录语气，不要把示例和临时情节升级为永久指令。未提出硬性约束时省略第 0 节。
            ### 0. 硬性格式、篇幅与写作约束（逐条原样保留对话及附件中的对话格式、环境描写、字数/次数限制、视角与禁忌，无论首段或中途补发均禁止省略或改写）
            - ...
            ### 1. 核心设定与人设锚点$anchorHint
            - ...
            ### 2. 剧情脉络
            - ...
            ### 3. 人物状态与关系变化
            - 角色名：当前位置 / 状态 / 关系变化 / 秘密
            ### 4. 关键物品、约定与未回收伏笔
            - ...
            ### 5. 尾声衔接锚点
            - （本片段结束时的精确时间、地点、在场人物与动作）

            最后另起一行，列出 5–12 个本段最核心的专有名词、人名、地点或道具关键词（用顿号分隔）：
            <!-- KEYWORDS: 关键词1、关键词2、关键词3 -->
            """.trimIndent()
        } else {
            val goalHint = if (isOpeningBlock) {
                "（提炼用户背景、核心需求、格式或风格要求）"
            } else {
                "（仅记录本段新增或变更的要求）"
            }
            """
            请按以下结构输出整理后的阶段记忆（无内容的条目可省略）：
            ### 0. 硬性格式、输出规范与约束（逐条原样保留对话及附件中的格式模板、字数/次数限制与禁止项，无论首段或中途补发均禁止省略或改写）
            - ...
            ### 1. 核心目标与约束偏好$goalHint
            - ...
            ### 2. 已确认的结论与关键事实
            - ...
            ### 3. 重要细节（数据 / 专有名词 / 路径 / 决策依据）
            - ...
            ### 4. 未决问题与后续衔接点
            - ...

            最后另起一行，列出 5–12 个本段最核心的专有名词、主题或实体关键词（用顿号分隔）：
            <!-- KEYWORDS: 关键词1、关键词2、关键词3 -->
            """.trimIndent()
        }
        sections.add(instructions)
        return sections.joinToString("\n\n")
    }

    fun extractSummaryAndKeywords(raw: String): Pair<String, List<String>> {
        val trimmed = raw.trim()
        val match = KEYWORDS_TAIL_REGEX.find(trimmed) ?: return trimmed to emptyList()
        val kwRaw = match.groupValues[1]
        val keywords = kwRaw.split(Regex("""[、,，/｜|]"""))
            .map { it.trim() }
            .filter { it.length in 2..24 }
            .distinct()
        val cleanSummary = trimmed.removeRange(match.range).trim()
        return cleanSummary to keywords
    }

    private data class CarriedAttachmentCandidate(
        val spanIndex: Int,
        val roundIndex: Int,
        val fileOrder: Int,
        val priority: Int,
        val file: FileAttachment,
    )

    internal fun attachmentDedupKey(file: FileAttachment): String {
        val local = file.localFileName?.trim().orEmpty()
        if (local.isNotEmpty()) {
            val hashMatch = HASH_PREFIX_REGEX.find(local)
            if (hashMatch != null) {
                return "hash:${hashMatch.groupValues[1].lowercase(Locale.ROOT)}"
            }
        }
        return when {
            local.isNotEmpty() -> "local:$local"
            !file.serverId.isNullOrBlank() && !file.serverIdScope.isNullOrBlank() ->
                "remote:${file.serverIdScope}:${file.serverId}"
            else -> "id:${file.id}"
        }
    }

    private fun isEligibleCarriedDoc(file: FileAttachment, priority: Int, bytes: Long): Boolean {
        if (bytes <= 0L) return false
        val ext = file.name.substringAfterLast('.', "").lowercase(Locale.ROOT)
        if (ext in PLAIN_TEXT_DOC_EXTS) {
            val limit = if (priority >= 3) MAX_CARRIED_RULE_TEXT_DOC_BYTES else MAX_CARRIED_PLAIN_TEXT_DOC_BYTES
            return bytes <= limit
        }
        return bytes <= MAX_CARRIED_RICH_DOC_BYTES
    }

    private class MemoryInventory {
        val docs = hashSetOf<String>()
        val images = hashSetOf<String>()
        val largeRules = hashSetOf<String>()
    }

    /**
     * Deterministically selects bounded rule/reference attachments (files + images) from active
     * compacted spans. Keep selection independent of the tail. Suppress repeated references
     * only when constructing the final request, after checking which files can be sent.
     */
    fun selectCarriedAttachmentsBySpan(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        resolveMissingSize: ((FileAttachment) -> Long?)? = null,
    ): Map<Int, List<FileAttachment>> = retainedFiles(rounds, active, resolveMissingSize, null)

    private fun retainedFiles(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        resolveMissingSize: ((FileAttachment) -> Long?)?,
        inventory: MemoryInventory?,
    ): Map<Int, List<FileAttachment>> {
        if (active.isEmpty() || rounds.isEmpty()) return emptyMap()
        val dedupedDocs = LinkedHashMap<String, CarriedAttachmentCandidate>()
        val dedupedImgs = LinkedHashMap<String, CarriedAttachmentCandidate>()

        for (spanIdx in active.indices) {
            val resolved = active[spanIdx]
            for (rIdx in resolved.startRoundIndex..resolved.endRoundIndex) {
                val round = rounds.getOrNull(rIdx) ?: continue
                val files = round.question.files
                if (files.isEmpty()) continue
                val qTrim = round.question.content.trim()
                val replyHead = round.reply.fullTextContent.trim().take(320)
                val roundPriority = when {
                    RULE_ATTACHMENT_SIGNAL_REGEX.containsMatchIn(qTrim) -> 3
                    rIdx < 3 -> 2
                    qTrim.length <= 40 && RULE_REPLY_ACK_REGEX.containsMatchIn(replyHead) -> 2
                    else -> 1
                }
                for (fIdx in files.indices) {
                    val f = files[fIdx]
                    if (f.excludeFromMemory) continue
                    val filePriority = if (RULE_ATTACHMENT_SIGNAL_REGEX.containsMatchIn(f.name)) 3 else roundPriority
                    val key = attachmentDedupKey(f)
                    if (f.isImage) {
                        inventory?.images?.add(key)
                    } else {
                        inventory?.docs?.add(key)
                        val size = f.size.takeIf { it > 0L } ?: resolveMissingSize?.invoke(f) ?: continue
                        if (filePriority >= 3 && size > MAX_CARRIED_RULE_TEXT_DOC_BYTES &&
                            f.name.substringAfterLast('.', "").lowercase(Locale.ROOT) in PLAIN_TEXT_DOC_EXTS
                        ) inventory?.largeRules?.add(key)
                        if (!isEligibleCarriedDoc(f, filePriority, size)) continue
                    }
                    val map = if (f.isImage) dedupedImgs else dedupedDocs
                    val prev = map[key]
                    val mergedPriority = if (prev != null) max(prev.priority, filePriority) else filePriority
                    // Keep the LATEST occurrence so updated/resent rules sit closest to the tail
                    map[key] = CarriedAttachmentCandidate(
                        spanIndex = spanIdx,
                        roundIndex = rIdx,
                        fileOrder = fIdx,
                        priority = mergedPriority,
                        file = f,
                    )
                }
            }
        }

        if (dedupedDocs.isEmpty() && dedupedImgs.isEmpty()) return emptyMap()

        val rankComparator = compareByDescending<CarriedAttachmentCandidate> { it.priority }
            .thenByDescending { it.roundIndex }
            .thenByDescending { it.fileOrder }
        val chosenDocs = dedupedDocs.values.sortedWith(rankComparator).take(MAX_CARRIED_COMPACTION_DOCS)
        val images = dedupedImgs.values.sortedWith(rankComparator)
        // Reserve one slot for an opening instruction when later images tie its priority.
        // Duplicates still use their latest source. Casual photos cannot displace a rule.
        val opening = images.filter { it.roundIndex < 3 && it.priority >= 2 }
            .minWithOrNull(compareByDescending<CarriedAttachmentCandidate> { it.priority }
                .thenBy { it.roundIndex }.thenBy { it.fileOrder })
        val chosenImgs = images.take(MAX_CARRIED_COMPACTION_IMAGES).toMutableList()
        if (opening != null && opening !in chosenImgs && opening.priority >= chosenImgs.last().priority) {
            chosenImgs[chosenImgs.lastIndex] = opening
        }

        val buckets = HashMap<Int, MutableList<CarriedAttachmentCandidate>>()
        for (c in chosenDocs) buckets.getOrPut(c.spanIndex) { mutableListOf() }.add(c)
        for (c in chosenImgs) buckets.getOrPut(c.spanIndex) { mutableListOf() }.add(c)

        val result = HashMap<Int, List<FileAttachment>>(buckets.size)
        for ((sIdx, list) in buckets) {
            list.sortWith(compareBy<CarriedAttachmentCandidate> { it.roundIndex }.thenBy { it.fileOrder })
            result[sIdx] = list.map { it.file }
        }
        return result
    }

    fun shouldRelease1MMode(
        effectiveTokens: Int,
        questionTokens: Int,
        projectedItems: List<ProjectedContextItem>,
    ): Boolean {
        if (effectiveTokens.toLong() + questionTokens >= PROACTIVE_1M_RELEASE_TOKEN_THRESHOLD) return false
        for (item in projectedItems) {
            val files = when (item) {
                is ProjectedContextItem.Compaction -> item.carriedFiles
                is ProjectedContextItem.Round -> item.round.question.files
            }
            // Encoded or compressed size cannot bound the extracted text of a rich document.
            if (files.any { file ->
                !file.isImage && (file.size !in 1L..MAX_CARRIED_PLAIN_TEXT_DOC_BYTES ||
                    file.name.substringAfterLast('.', "").lowercase(Locale.ROOT) !in PLAIN_TEXT_DOC_EXTS)
            }) return false
        }
        return true
    }

    fun projectContextItems(
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        resolveMissingSize: ((FileAttachment) -> Long?)? = null,
    ): List<ProjectedContextItem> {
        val rounds = contextRounds(visibleMessages)
        val active = resolveActiveCompactions(rounds, compactions)
        if (active.isEmpty()) {
            return rounds.map { ProjectedContextItem.Round(it) }
        }
        val carriedBySpanIdx = selectCarriedAttachmentsBySpan(rounds, active, resolveMissingSize)
        val byStart = HashMap<Int, Pair<ResolvedCompactionSpan, Int>>(active.size * 2)
        active.forEachIndexed { sIdx, resolved ->
            byStart[resolved.startRoundIndex] = resolved to sIdx
        }
        val items = mutableListOf<ProjectedContextItem>()
        var i = 0
        while (i < rounds.size) {
            val hit = byStart[i]
            if (hit != null) {
                val (resolved, sIdx) = hit
                items.add(ProjectedContextItem.Compaction(resolved.span, carriedBySpanIdx[sIdx].orEmpty()))
                i = resolved.endRoundIndex + 1
            } else {
                items.add(ProjectedContextItem.Round(rounds[i]))
                i += 1
            }
        }
        return items
    }

    fun toCompactionMessagePair(
        span: CompactionSpan,
        carriedFiles: List<FileAttachment> = emptyList(),
    ): Pair<String, String> {
        val footer = if (carriedFiles.isEmpty()) {
            "以上是此前已整理的对话记忆，请严格遵循其中的设定、事实、约束与上下文状态，自然承接后续对话。"
        } else {
            val names = carriedFiles.joinToString("、") { it.name }
            "以上是此前已整理的对话记忆，并随本段原样保留了此前发送的规则/参考附件（$names）。请严格遵循记忆与附件中的格式规范、字数/篇幅要求、设定、禁忌与上下文状态，自然承接后续对话。"
        }
        val user = "<context_memory title=\"${span.title}\" rounds=\"${span.coveredRounds}\">\n${span.summary.trim()}\n</context_memory>\n$footer"
        val assistant = "已载入此前记忆，我将保持上下文与设定连贯继续。"
        return user to assistant
    }

    fun upsertSpan(
        span: CompactionSpan,
        existing: List<CompactionSpan>?,
        purgeDisabled: Boolean = false,
    ): List<CompactionSpan> {
        val base = existing.orEmpty().filterNot { (purgeDisabled && it.disabled == true) || it.id == span.id }
        return base + span
    }

    fun disableSpan(spanId: String, existing: List<CompactionSpan>?): Pair<List<CompactionSpan>, Boolean> {
        var changed = false
        val now = System.currentTimeMillis()
        val next = existing.orEmpty().map { sp ->
            if (sp.id == spanId && sp.disabled != true) {
                changed = true
                sp.copy(disabled = true, updatedAt = now)
            } else sp
        }
        return next to changed
    }

    fun disableAllSpans(existing: List<CompactionSpan>?): Pair<List<CompactionSpan>, Int> {
        var count = 0
        val now = System.currentTimeMillis()
        val next = existing.orEmpty().map { sp ->
            if (sp.disabled != true) {
                count += 1
                sp.copy(disabled = true, updatedAt = now)
            } else sp
        }
        return next to count
    }

    fun enableDisabledSpans(existing: List<CompactionSpan>?): Pair<List<CompactionSpan>, Int> {
        var count = 0
        val now = System.currentTimeMillis()
        val next = existing.orEmpty().map { sp ->
            if (sp.disabled == true) {
                count += 1
                sp.copy(disabled = false, updatedAt = now)
            } else sp
        }
        return next to count
    }

    fun buildHandoffPrompt(
        title: String,
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
    ): String {
        val rounds = contextRounds(visibleMessages)
        val active = resolveActiveCompactions(rounds, compactions)
        val header = buildString {
            append("以下是来自前序对话")
            if (title.isNotBlank()) append("「$title」")
            append("的承接记忆，请在此基础上继续与我对话：\n\n")
        }
        val footer = "请确认已承接上述记忆，并等待我的下一步指示。"

        // Reserve budget for recent verbatim turns FIRST so the latest conversation context is never cut off
        val tailCount = if (active.isNotEmpty()) HANDOFF_TAIL_ROUNDS_WITH_MEMORY else HANDOFF_TAIL_ROUNDS_NO_MEMORY
        val lastCompactedEnd = active.maxOfOrNull { it.endRoundIndex } ?: -1
        val tailStart = max(lastCompactedEnd + 1, rounds.size - tailCount).coerceAtLeast(0)
        val tailSection = if (tailStart < rounds.size) {
            buildString {
                append("【近期对话衔接】\n")
                for (i in tailStart until rounds.size) {
                    val r = rounds[i]
                    append("用户：${r.question.content.trim().take(1200)}\n")
                    append("助手：${r.reply.fullTextContent.trim().take(1600)}\n\n")
                }
            }.let { if (it.length > 14_000) "【近期对话衔接】\n…" + it.takeLast(13_980) else it }
        } else ""

        val summaryBudget = (MAX_HANDOFF_CHARS - header.length - tailSection.length - footer.length - 32).coerceAtLeast(1200)
        val summarySection = if (active.isNotEmpty()) {
            val formatted = active.map { "【${it.span.title}】\n${it.span.summary}\n\n" }
            val totalLen = formatted.sumOf { it.length }
            if (totalLen <= summaryBudget) {
                formatted.joinToString("")
            } else {
                // Keep earliest anchor + most recent summaries within budget (1:1 iOS ContextCompaction.swift)
                val headBlock = formatted.first().take(summaryBudget / 3)
                val tailBlocks = ArrayList<String>()
                var used = headBlock.length + 32
                for (i in formatted.lastIndex downTo 1) {
                    val b = formatted[i]
                    if (used + b.length > summaryBudget) break
                    tailBlocks.add(0, b)
                    used += b.length
                }
                buildString {
                    append(headBlock)
                    if (!headBlock.endsWith("\n\n")) append("\n\n")
                    if (tailBlocks.size < formatted.size - 1) {
                        append("（…中间早期摘要已折叠…）\n\n")
                    }
                    tailBlocks.forEach { append(it) }
                }
            }
        } else ""

        val full = header + summarySection + tailSection + footer
        return if (full.length > MAX_HANDOFF_CHARS) full.take(MAX_HANDOFF_CHARS) else full
    }

    /**
     * Pure-local 0ms IDF historical detail recall over compacted rounds.
     */
    fun recallRelevantHistory(
        query: String,
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
    ): RecallResult? {
        if (query.isBlank() || compactions.isNullOrEmpty()) return null
        val rounds = contextRounds(visibleMessages)
        val active = resolveActiveCompactions(rounds, compactions)
        if (active.isEmpty()) return null

        val coveredIndices = mutableListOf<Pair<Int, CompactionSpan>>()
        val coveredSet = HashSet<Int>()
        val allKeywords = LinkedHashSet<String>()
        for (a in active) {
            a.span.keywords.orEmpty().take(32).forEach {
                val word = it.trim().lowercase()
                if (word.length in 2..24 && word !in RECALL_STOP_WORDS) allKeywords.add(word)
            }
            for (i in a.startRoundIndex..a.endRoundIndex) {
                if (coveredSet.add(i)) {
                    coveredIndices.add(i to a.span)
                }
            }
        }
        if (coveredIndices.isEmpty()) return null

        val tailTextBuilder = StringBuilder()
        val alreadyRecalled = HashSet<Int>()
        for (i in rounds.indices) {
            if (i !in coveredSet) {
                tailTextBuilder.append(rounds[i].question.content).append('\n')
                tailTextBuilder.append(rounds[i].reply.fullTextContent).append('\n')
                val rec = rounds[i].reply.recalledMemory
                if (!rec?.blockText.isNullOrBlank()) {
                    rec?.roundNumbers?.forEach { alreadyRecalled.add(it) }
                }
            }
        }
        val tailLower = tailTextBuilder.toString().lowercase()

        val terms = extractRecallTerms(query, allKeywords)
        if (terms.isEmpty()) return null
        val hasIntent = RECALL_INTENT_REGEX.containsMatchIn(query)
        val hitIndexKeyword = terms.any { it in allKeywords && it !in tailLower }
        if (!hasIntent && !hitIndexKeyword) return null

        val totalCovered = coveredIndices.size
        val roundLowerTexts = coveredIndices.map { (idx, _) ->
            "${rounds[idx].question.content}\n${rounds[idx].reply.fullTextContent}".lowercase()
        }

        val maxDf = max(3, floor(totalCovered * 0.12).toInt())
        val weightedTerms = mutableListOf<Pair<String, Double>>()
        for (term in terms) {
            var df = 0
            for (txt in roundLowerTexts) {
                if (txt.contains(term)) df += 1
            }
            if (df in 1..maxDf) {
                val idf = ln((totalCovered + 1.0) / (df + 0.5)) + 0.5
                val lenMul = if (term.length >= 3) 1.5 else 1.0
                val kwMul = if (term in allKeywords) 1.6 else 1.0
                val tailMul = if (tailLower.contains(term)) 0.35 else 1.0
                weightedTerms.add(term to (idf * lenMul * kwMul * tailMul))
            }
        }
        if (weightedTerms.isEmpty()) return null

        val threshold = if (totalCovered >= 30) 8.0 else 4.2
        val scored = mutableListOf<Triple<Int, CompactionSpan, Double>>()
        coveredIndices.forEachIndexed { listPos, (roundIdx, span) ->
            val roundNum = roundIdx + 1
            if (roundNum in alreadyRecalled) return@forEachIndexed
            val txt = roundLowerTexts[listPos]
            var score = 0.0
            for ((term, weight) in weightedTerms) {
                if (txt.contains(term)) score += weight
            }
            if (score >= threshold) {
                scored.add(Triple(roundIdx, span, score))
            }
        }
        if (scored.isEmpty()) return null

        val picked = scored.sortedByDescending { it.third }.take(2).sortedBy { it.first }
        val roundNums = mutableListOf<Int>()
        val spanTitles = mutableListOf<String>()
        val blocks = mutableListOf<String>()
        for ((roundIdx, span, _) in picked) {
            val roundNum = roundIdx + 1
            roundNums.add(roundNum)
            if (span.title !in spanTitles) spanTitles.add(span.title)
            val r = rounds[roundIdx]
            val userSnip = focusedSnippet(r.question.content, terms, 700)
            val replySnip = focusedSnippet(r.reply.fullTextContent, terms, 700)
            blocks.add("[第 $roundNum 轮原始片段 · ${span.title}]\n用户：$userSnip\n助手：$replySnip")
        }
        val blockText = "<recalled_memory note=\"以下仅是较早时间点的历史原文切片，仅供核对具体细节；人物当前关系与场景状态请严格以近期对话为准\">\n" +
            blocks.joinToString("\n\n") +
            "\n</recalled_memory>"
        return RecallResult(roundNumbers = roundNums, spanTitles = spanTitles, blockText = blockText)
    }

    private const val MAX_RECALL_QUERY_SAMPLE_CHARS = 800
    private const val MAX_RECALL_TERMS = 96

    private fun sampleQueryForRecall(raw: String): String {
        if (raw.length <= MAX_RECALL_QUERY_SAMPLE_CHARS) return raw
        val head = raw.take(500)
        val tail = raw.takeLast(MAX_RECALL_QUERY_SAMPLE_CHARS - 500)
        return "$head\n$tail"
    }

    private fun extractRecallTerms(rawQuery: String, keywords: Set<String>): List<String> {
        val query = sampleQueryForRecall(rawQuery)
        val lower = query.lowercase()
        val out = LinkedHashSet<String>()
        // Match complete indexed phrases before n-gram expansion consumes the term budget.
        fun Char.wordPart() = this in 'a'..'z' || this in '0'..'9' || this == '_'
        for (phrase in keywords) {
            if (out.size >= MAX_RECALL_TERMS) break
            var at = lower.indexOf(phrase)
            while (at >= 0) {
                val end = at + phrase.length
                if ((!phrase.first().wordPart() || at == 0 || !lower[at - 1].wordPart()) &&
                    (!phrase.last().wordPart() || end == lower.length || !lower[end].wordPart())
                ) {
                    out.add(phrase)
                    break
                }
                at = lower.indexOf(phrase, at + 1)
            }
        }
        for (m in QUOTED_TERM_REGEX.findAll(query)) {
            if (out.size >= MAX_RECALL_TERMS) break
            val inner = m.groupValues[1].trim().lowercase()
            if (inner.length >= 2 && inner !in RECALL_STOP_WORDS) out.add(inner)
        }
        for (m in ASCII_TERM_REGEX.findAll(query)) {
            if (out.size >= MAX_RECALL_TERMS) break
            out.add(m.value.lowercase())
        }
        for (m in CJK_RUN_REGEX.findAll(query)) {
            if (out.size >= MAX_RECALL_TERMS) break
            val run = m.value
            // Prioritize 3-grams before 2-grams so 3-char proper nouns are never evicted by MAX_RECALL_TERMS
            for (len in 3 downTo 2) {
                if (run.length < len || out.size >= MAX_RECALL_TERMS) continue
                for (i in 0..(run.length - len)) {
                    if (out.size >= MAX_RECALL_TERMS) break
                    val sub = run.substring(i, i + len)
                    if (sub !in RECALL_STOP_WORDS) out.add(sub)
                }
            }
        }
        return out.toList()
    }

    private fun cropAroundHit(text: String, lowerTerms: List<String>, maxLen: Int): String {
        if (text.length <= maxLen) return text
        val lower = text.lowercase()
        var earliestHit = -1
        for (term in lowerTerms) {
            val pos = lower.indexOf(term)
            if (pos >= 0 && (earliestHit == -1 || pos < earliestHit)) {
                earliestHit = pos
            }
        }
        if (earliestHit <= maxLen / 2) {
            return text.take(maxLen) + "…"
        }
        val start = (earliestHit - maxLen / 3).coerceIn(0, text.length - maxLen)
        val end = min(text.length, start + maxLen)
        val prefix = if (start > 0) "…" else ""
        val suffix = if (end < text.length) "…" else ""
        return prefix + text.substring(start, end) + suffix
    }

    private fun focusedSnippet(text: String, terms: List<String>, maxLen: Int): String {
        val trimmed = text.trim()
        if (trimmed.length <= maxLen) return trimmed
        val lowerTerms = terms.map { it.lowercase() }
        // Split on single OR multiple newlines so single-newline Chinese novels/dialogues never fall back to head-700 truncation
        val paras = trimmed.split(Regex("""\r?\n+""")).filter { it.isNotBlank() }
        if (paras.size <= 1) return cropAroundHit(trimmed, lowerTerms, maxLen)
        var bestIdx = paras.lastIndex
        var bestHits = -1
        paras.forEachIndexed { idx, p ->
            val low = p.lowercase()
            val hits = lowerTerms.count { low.contains(it) }
            if (hits >= bestHits) {
                bestHits = hits
                bestIdx = idx
            }
        }
        val slice = paras.subList(max(0, bestIdx - 1), min(paras.size, bestIdx + 2)).joinToString("\n")
        return cropAroundHit(slice, lowerTerms, maxLen)
    }
}
