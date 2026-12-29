package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.FixedMemory
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import org.json.JSONObject
import java.lang.ref.WeakReference
import java.util.Locale
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min

/**
 * 模块职责：上下文压缩（Context Compaction）核心引擎——负责有效轮次提取、BPE 近似 Token 估算、摘要区间解析、上下文压力与自动触发判定、分块规划、消息流投影、跨会话承接提示词生成及纯本地 0ms IDF 历史原文细节召回。
 * 调用链与依赖：被聊天主流程、[CompactionBatch]、[CompactionGuard]、[ContextRouting]、[MemoryAttachments]、[CharacterTurnPolicy]、[KnowledgeRetrieval] 广泛调用；
 * 下游委托 [CompactionScenes]、[CompactionPrompt]、[CompactionAttachmentPolicy]。
 * 核心约束与容错边界：
 * 1. 无内存泄漏 Token 缓存：`tokenEstimateCache`（LRU 上限 4096）以 `String.hashCode()` 为引子并用 [WeakReference] 核对原串相等性，既消除哈希碰撞误命中，又绝不钉死已退出长会话的大文本。
 * 2. 无重叠贪心区间解析（[resolveActiveCompactions]）：按起始轮次升序、覆盖跨度降序、更新时间降序选取互不重叠且锚点仍存在于当前活跃分支的未禁用摘要。
 * 3. 1M 长上下文迟滞释放：进入阈值 31k Token、退出释放阈值 27k Token（且投影中无富文档/超 40 KiB 文本），形成施密特触发器防抖动。
 * 4. 纯本地 IDF 召回（[recallRelevantHistory]）：仅当用户提问含回忆意图词或命中未出现在尾部原文中的摘要关键词时，按逆文档频率（IDF）对已压缩历史轮次打分，召回最多 2 轮聚焦段落切片且排除近期已召回过的轮次防重复注入。
 */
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
    const val MAX_CARRIED_COMPACTION_DOCS = CompactionAttachmentPolicy.MAX_CARRIED_COMPACTION_DOCS
    const val MAX_CARRIED_COMPACTION_IMAGES = CompactionAttachmentPolicy.MAX_CARRIED_COMPACTION_IMAGES
    const val MAX_CARRIED_PLAIN_TEXT_DOC_BYTES = CompactionAttachmentPolicy.MAX_CARRIED_PLAIN_TEXT_DOC_BYTES
    const val MAX_CARRIED_RULE_TEXT_DOC_BYTES = CompactionAttachmentPolicy.MAX_CARRIED_RULE_TEXT_DOC_BYTES
    const val MAX_CARRIED_RICH_DOC_BYTES = CompactionAttachmentPolicy.MAX_CARRIED_RICH_DOC_BYTES
    const val MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE = CompactionAttachmentPolicy.MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE
    const val MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK = CompactionAttachmentPolicy.MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK
    const val MAX_COMPACTION_CLASSIFICATION_CHARS = 16_000
    const val MAX_VERBATIM_RULE_ANCHOR_DOCS = 4
    const val MAX_VERBATIM_RULE_ANCHOR_CHARS = 16_000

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

    /**
     * 从当前分支可见消息序列中配对提取已完成（`DONE`/`STOPPED`）、非安全拒答、非模板占位且回复正文非空的有效问答轮次。
     */
    fun contextRounds(
        visibleMessages: List<ChatMessage>,
        attachOpeningGreeting: Boolean = true,
    ): List<ContextRound> {
        val out = mutableListOf<ContextRound>()
        // 根节点真实展示的已完成角色开场白不构成问答对；一次性挂载到第 1 轮历史 user 上，
        // 使其随上下文投影与首段压缩自然收束，而不是每轮重复注入最新提问。
        // 记忆提炼等仅消费问答对文本的调用方可传 false 保持原始用户提问，不把助手开场白误标为用户发言。
        val opening = if (attachOpeningGreeting) CharacterTurnPolicy.openingGreeting(visibleMessages.firstOrNull()) else null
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
                val question = if (out.isEmpty() && opening != null) {
                    val prefix = CharacterTurnPolicy.openingContextPrefix(opening)
                    q.copy(content = if (q.content.isBlank()) prefix else "$prefix\n\n${q.content}")
                } else q
                val projected = if (q.files.isNotEmpty() && DocumentRecall.originalDeclined(q.content)) {
                    question.copy(files = emptyList())
                } else question
                out.add(ContextRound(projected, r))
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

    /**
     * 针对 DeepSeek BPE 分词特性校准的快速本地 Token 估算器（中日韩字符按 0.65 token/char、其余字符按 0.3 token/char 估算，>= 64 字符启用弱引用 LRU 缓存）。
     */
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

    /** 估算单轮问答（提问文本 + 回复纯文本 + 16 token 消息帧开销）的 Token 数。 */
    fun estimateRoundTokens(round: ContextRound): Int =
        estimateTextTokens(round.question.content) + estimateTextTokens(round.reply.fullTextContent) + 16

    /** 将 Token 整数格式化为人类可读的 `1.2k` / `1.00M` 紧凑字符串。 */
    fun formatTokens(n: Int): String = when {
        n >= 1_000_000 -> String.format(Locale.US, "%.2fM", n / 1_000_000.0)
        n >= 1_000 -> String.format(Locale.US, "%.1fk", n / 1_000.0)
        else -> n.toString()
    }

    /** 识别待压缩轮次所属的对话场景（创作陪伴或通用问答）。 */
    fun detectScene(
        rounds: List<ContextRound>,
        sessionRounds: List<ContextRound>? = null,
        activeCompactions: List<ResolvedCompactionSpan>? = null,
    ): CompactionScene = CompactionScenes.detect(rounds, sessionRounds, activeCompactions)

    /**
     * 选取位于 [beforeRoundIndex] 之前的最多 3 段生效摘要供新摘要衔接：超 3 段时固定保留首段开场设定锚点 + 最近 2 段摘要。
     */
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

    /**
     * 将持久化的 [compactions] 列表锚定到当前可见轮次列表 [rounds]，过滤掉已禁用、空白、锚点失效（处于其他分支）或重叠冲突的条目。
     */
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

    /** 返回所有处于禁用状态（若传入 [rounds] 则同时要求起止锚点位于当前活跃分支上）的压缩记忆列表。 */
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

    /**
     * 全面评估当前可见分支的上下文统计状态：计算投影估算 Token、结合服务端最近一次同版本实测输入 Token 得出 `effectiveTokens`，并判定手动/自动压缩就绪条件与附件透传清点。
     */
    fun inspectContextStats(
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        compactionsUpdatedAt: Long?,
        resolveMissingSize: ((FileAttachment) -> Long?)? = null,
        fixedMemories: List<FixedMemory> = emptyList(),
        readRuleText: ((FileAttachment) -> String?)? = null,
    ): ContextStats {
        val rounds = contextRounds(visibleMessages)
        val active = resolveActiveCompactions(rounds, compactions)
        val disabled = disabledCompactions(compactions, rounds)

        val coveredFlags = BooleanArray(rounds.size)
        var compactedCount = 0
        var projectedTokens = if (fixedMemories.isEmpty()) 0 else
            estimateTextTokens(FixedMemories.render(fixedMemories, visibleMessages, ""))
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
        if (readRuleText != null) {
            projectedTokens += estimatedAnchoredRuleTokens(rounds, active, readRuleText)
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
        val inventory = CompactionAttachmentPolicy.MemoryInventory()
        val carried = CompactionAttachmentPolicy.retainedFiles(rounds, active, resolveMissingSize, inventory)
            .values.flatten()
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

    /**
     * 为手动一键整理或后台自动压缩规划连续未覆盖轮次的分块目标列表 [CompactionTarget]：
     * 自动保护近期尾部轮次（常规保留 8 轮，小对话二段手动整理保留 2 轮），避免末尾留下 1 轮孤儿切片，并在自动模式下满足减压阈值后提前停止切分。
     */
    fun selectBatchCompactionTargets(
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        isAuto: Boolean,
        compactionsUpdatedAt: Long? = null,
        fixedMemories: List<FixedMemory> = emptyList(),
        readRuleText: ((FileAttachment) -> String?)? = null,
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
        val statsForAuto = if (isAuto) inspectContextStats(
            visibleMessages, compactions, compactionsUpdatedAt, fixedMemories = fixedMemories, readRuleText = readRuleText,
        ) else null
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

    /** 当单个压缩目标请求体超出服务端字节限制时，将 `>= 4` 轮的目标从中间一分为二以便降级重试。 */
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
            byteLimitExclusive = target.byteLimitExclusive,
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
            byteLimitExclusive = target.byteLimitExclusive,
        )
        return left to right
    }

    fun makeSpanTitle(scene: CompactionScene, startRound1Based: Int, endRound1Based: Int): String =
        if (scene == CompactionScene.CREATIVE) {
            "第 $startRound1Based–$endRound1Based 轮剧情记忆"
        } else {
            "第 $startRound1Based–$endRound1Based 轮对话记忆"
        }

    fun compactionSystemPrompt(scene: CompactionScene): String = CompactionPrompt.system(scene)

    fun buildCompactionUserPrompt(
        scene: CompactionScene,
        target: CompactionTarget,
        attachmentTextResolver: ((FileAttachment) -> String?)? = null,
    ): String = CompactionPrompt.user(scene, target, attachmentTextResolver)

    /**
     * Rule-bearing targets need a durable ledger in the persisted summary. The check is
     * based on explicit user text or a named rule attachment, so ordinary conversations
     * keep the existing compact format.
     */
    internal fun requiresRuleLedger(target: CompactionTarget): Boolean = target.rounds.any { round ->
        CompactionAttachmentPolicy.hasRuleSignal(round.question.content) ||
            round.question.files.any { file ->
                !file.isImage && !file.excludeFromMemory && CompactionAttachmentPolicy.hasRuleSignal(file.name)
            }
    }

    internal fun hasRuleLedger(summary: String): Boolean =
        HARD_RULE_LEDGER_HEADING.containsMatchIn(summary)

    private val DOC_TYPE_VALUE = Regex(
        """^(?:rule_or_persona|reference|one_off|rule_replace:[^\s"']{1,200})$"""
    )
    private val CONTEXT_MEMORY_CLOSE = Regex("""</\s*context_memory\s*>""", RegexOption.IGNORE_CASE)
    private val DOC_CLASSIFY_EXCLUDED_EXTS = setOf("xlsx", "xls", "csv", "tsv", "jsonl", "log")
    private val LEADING_THINK_BLOCK = Regex("""^\s*<(think|thinking)>[\s\S]*?</\1>\s*""", RegexOption.IGNORE_CASE)
    private val ORAL_RULE_HEADING = Regex("""^#{2,4}\s+0\s*[.、:：)\-]?\s*""")
    private val HARD_RULE_LEDGER_HEADING = Regex(
        """(?m)^(?:\*{0,2})#{2,4}\s*0\s*[.、:：)\-]?\s*(?:硬性规则账本|硬性格式[^\n]*|规则账本)(?:[（(][^\n）)]*[）)])?(?:\*{0,2})\s*$"""
    )
    private val MARKDOWN_HEADING = Regex("""^###\s+""")
    private val ORAL_RULE_BULLET = Regex("""^(?:[-*•]\s+|\d+[.)、]\s+)""")

    /** 模型摘要拆开后的正文、关键词，以及首行 `doc_types` 分类。分类缺失时为 null。 */
    internal data class CompactionModelText(
        val summary: String,
        val keywords: List<String>,
        val docTypes: Map<String, String>?,
    )

    /**
     * 剥掉摘要开头的单行 `{"doc_types":...}`（含 ```json 围栏），再解析尾部关键词。
     * JSON 不合法或分类值不在约定集合里时，整段原文保持不动，避免误删用户正文。
     */
    internal fun parseCompactionModelText(raw: String): CompactionModelText {
        val withoutThink = LEADING_THINK_BLOCK.replace(raw.trim(), "").trim()
        val stripped = stripLeadingDocTypes(withoutThink)
        val (body, keywords) = extractSummaryAndKeywords(stripped.body)
        return CompactionModelText(body, keywords, stripped.docTypes)
    }

    private data class StrippedDocTypes(val body: String, val docTypes: Map<String, String>?)

    private fun stripLeadingDocTypes(trimmed: String): StrippedDocTypes {
        if (trimmed.isEmpty()) return StrippedDocTypes(trimmed, null)
        val fenced = Regex(
            """^```(?:json)?[ \t]*\r?\n(\{[^\r\n]*"doc_types"[^\r\n]*\})\r?\n(?:[ \t]*\r?\n)*[ \t]*```[ \t]*(?:\r?\n|$)""",
            RegexOption.IGNORE_CASE,
        ).find(trimmed)
        val candidate: String
        val rest: String
        if (fenced != null) {
            candidate = fenced.groupValues[1].trim()
            rest = trimmed.substring(fenced.range.last + 1).trim()
        } else {
            val newline = trimmed.indexOf('\n')
            val first = (if (newline >= 0) trimmed.substring(0, newline) else trimmed)
                .trim().trim('`').trim()
            if (!(first.startsWith("{") && first.endsWith("}") && first.contains("\"doc_types\""))) {
                return StrippedDocTypes(trimmed, null)
            }
            candidate = first
            rest = if (newline >= 0) trimmed.substring(newline + 1).trim() else ""
        }
        val parsed = runCatching { JSONObject(candidate) }.getOrNull()
            ?: return StrippedDocTypes(trimmed, null)
        val rawMap = parsed.optJSONObject("doc_types") ?: return StrippedDocTypes(trimmed, null)
        val docTypes = linkedMapOf<String, String>()
        val keys = rawMap.keys()
        while (keys.hasNext()) {
            val key = keys.next().trim()
            if (key.isEmpty() || key.length > 256 || rawMap.isNull(key)) {
                // A partially accepted classification can silently remove the model's own
                // protocol line and leave the span without a reliable attachment mapping.
                return StrippedDocTypes(trimmed, null)
            }
            val value = rawMap.optString(key, "").trim()
            if (value == "null" || !DOC_TYPE_VALUE.matches(value)) {
                return StrippedDocTypes(trimmed, null)
            }
            docTypes[key] = value
        }
        return if (docTypes.isEmpty()) StrippedDocTypes(trimmed, null)
        else StrippedDocTypes(rest, docTypes)
    }

    /** 从模型生成的摘要文本末尾剥离并解析 `<!-- KEYWORDS: ... -->` 注释标签，返回 `(纯净摘要正文, 去重关键词列表)`。 */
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

    internal fun attachmentDedupKey(file: FileAttachment): String =
        CompactionAttachmentPolicy.attachmentDedupKey(file)

    internal fun isOversizedRuleText(file: FileAttachment, bytes: Long): Boolean =
        CompactionAttachmentPolicy.isOversizedRuleText(file, bytes)

    fun selectCarriedAttachmentsBySpan(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        resolveMissingSize: ((FileAttachment) -> Long?)? = null,
    ): Map<Int, List<FileAttachment>> =
        CompactionAttachmentPolicy.retainedFiles(rounds, active, resolveMissingSize, null)

    /** 判断原先已进入 1M 长上下文模式的会话在压缩后是否满足安全回落常规上下文窗口的滞回条件（< 27k Token 且无长文档依赖）。 */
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
            if (files.any(CompactionAttachmentPolicy::requiresLongContext)) return false
        }
        return true
    }

    /**
     * 将当前可见消息序列与生效压缩区间投影为发送给大模型的混合序列。
     * 已覆盖区间换成带透传附件的压缩块，未覆盖轮次保留原文。
     * [readRuleText] 有值时，把未失效的规则原文挂到顶部静态锚定块，不再要求模型抄写长文档。
     * 尾随 lambda 仍然是文件大小解析，已有调用点不用改。
     */
    fun projectContextItems(
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        readRuleText: ((FileAttachment) -> String?)? = null,
        documentQuery: String = "",
        currentFiles: List<FileAttachment> = emptyList(),
        canSendImage: ((FileAttachment) -> Boolean)? = null,
        resolveMissingSize: ((FileAttachment) -> Long?)? = null,
    ): List<ProjectedContextItem> {
        val rounds = contextRounds(visibleMessages)
        val rawActive = resolveActiveCompactions(rounds, compactions)
        val request = DocumentRecall.resolve(documentQuery, rounds, visibleMessages, currentFiles)
        if (rawActive.isEmpty() && request == DocumentRecall.Selection()) {
            return rounds.map { ProjectedContextItem.Round(it) }
        }
        val active = deduplicateOralRuleSections(rawActive)
        val ruleProjection = if (readRuleText == null || active.isEmpty() || request.declined) {
            null
        } else {
            resolveRuleProjection(rounds, active, readRuleText, excludeExplicitTail = true)
        }
        val anchored = ruleProjection?.anchored.orEmpty().filterNot { request.hidesAnchor(it.name) }
        val anchoredIds = anchored.mapTo(HashSet()) { it.fileId }
        val supersededFileIds = ruleProjection?.supersededFileIds.orEmpty()
        val explicitTailRuleFileIds = ruleProjection?.explicitTailRuleFileIds.orEmpty()
        val deliverableRuleFileIds = ruleProjection?.deliverableRuleFileIds.orEmpty()
        val unreadableRuleFileIds = ruleProjection?.unreadableRuleFileIds.orEmpty()
        val readableNonAnchoredRuleFileIds = ruleProjection?.readableNonAnchoredRuleFileIds.orEmpty()
        val isReplacerAvailable: ((FileAttachment) -> Boolean)? = if (readRuleText == null) null else { file ->
            when {
                file.id in deliverableRuleFileIds -> true
                file.id in unreadableRuleFileIds -> false
                file.id in readableNonAnchoredRuleFileIds -> true
                CompactionAttachmentPolicy.isTextExtractableDoc(file) -> {
                    !runCatching { readRuleText(file) }.getOrNull().isNullOrBlank()
                }
                else -> {
                    val size = file.size.takeIf { it > 0L } ?: resolveMissingSize?.invoke(file)
                    size != null && size > 0L
                }
            }
        }
        // A model's one_off classification is not an opt-out by the author. An explicit
        // follow-up can select that original, still respecting exclusion and replacement.
        val selected = request.hit
        val document = when (selected?.file?.id) {
            null -> request
            in supersededFileIds -> request.copy(hit = null, unavailable = true)
            in anchoredIds -> request.copy(hit = null)
            in explicitTailRuleFileIds -> DocumentRecall.Selection()
            else -> if (selected.replacedIn(rounds, active, isReplacerAvailable)) {
                request.copy(hit = null, unavailable = true)
            } else request
        }
        val reserveSlot = document.hit?.let { hit ->
            active.any { hit.contextIndex in it.startRoundIndex..it.endRoundIndex }
        } == true
        val carriedBySpanIdx = CompactionAttachmentPolicy.retainedFiles(
            rounds, active, resolveMissingSize, null, isReplacerAvailable, document, reserveSlot, canSendImage,
        )
        val byStart = HashMap<Int, Pair<ResolvedCompactionSpan, Int>>(active.size * 2)
        active.forEachIndexed { sIdx, resolved ->
            byStart[resolved.startRoundIndex] = resolved to sIdx
        }
        val items = mutableListOf<ProjectedContextItem>()
        if (anchored.isNotEmpty()) {
            val summary = ruleSummary(anchored, request.hit)
            val tokens = estimateTextTokens(summary)
            val first = active.first().span
            items.add(
                ProjectedContextItem.Compaction(
                    first.copy(
                        id = "rule-anchor-${first.id}",
                        title = "全局规则与设定原文锚定",
                        summary = summary,
                        coveredRounds = 0,
                        originalTokensEstimate = tokens,
                        summaryTokensEstimate = tokens,
                        docTypes = null,
                    ),
                    anchoredFileIds = anchored.mapTo(hashSetOf()) { it.fileId },
                ),
            )
        }
        var i = 0
        while (i < rounds.size) {
            val hit = byStart[i]
            if (hit != null) {
                val (resolved, sIdx) = hit
                val carried = carriedBySpanIdx[sIdx].orEmpty()
                    .filter { it.id !in anchoredIds && it.id !in supersededFileIds && it.id !in explicitTailRuleFileIds }
                if (resolved.span.summary.isNotBlank() || carried.isNotEmpty()) {
                    items.add(ProjectedContextItem.Compaction(resolved.span, carried))
                }
                i = resolved.endRoundIndex + 1
            } else {
                val original = rounds[i]
                val files = original.question.files
                val keepRules = document.focusOnOne && files.isNotEmpty() &&
                    CompactionAttachmentPolicy.hasRuleSignal(original.question.content)
                val kept = if (files.isEmpty()) files else files.filterNot { file ->
                    val standingRule = document.focusOnOne && (keepRules || file.id in explicitTailRuleFileIds ||
                        CompactionAttachmentPolicy.hasRuleSignal(file.name))
                    document.omit(file, rule = standingRule)
                }
                val projected = if (kept.size == files.size) original else {
                    val question = original.question
                    val label = if (kept.isEmpty() && question.content.isBlank()) "（历史附件已省略）" else question.content
                    original.copy(question = question.copy(content = label, files = kept))
                }
                items.add(ProjectedContextItem.Round(projected))
                i += 1
            }
        }
        document.hit?.let { items.add(it.asItem()) }
        if (document.unavailable) {
            items.add(ProjectedContextItem.Round(ContextRound(
                ChatMessage(role = "user", content = "【未能唯一定位可用的历史文档原件，请勿用同名文件代替】"),
                ChatMessage(role = "assistant", content = "我会说明原件不可用或需要明确所指。"),
            )))
        }
        return items
    }

    private data class AnchoredRuleDoc(val fileId: String, val name: String, val text: String, val keys: Set<String>)

    private fun ruleSummary(anchored: List<AnchoredRuleDoc>, hit: DocumentRecall.Hit?) =
        anchored.joinToString("\n\n") {
            val position = if (hit?.file?.id == it.fileId) {
                "【历史文档 · 原对话第${hit.round}轮第${hit.slot}份 · 全程第${hit.ordinal}份】\n"
            } else ""
            "${position}【《${it.name}》原文】\n${it.text.trim()}"
        }


    private data class TailRuleFile(
        val file: FileAttachment,
        val dedupKey: String,
        val text: String,
    )

    private data class ResolvedRuleProjection(
        val anchored: List<AnchoredRuleDoc>,
        val supersededFileIds: Set<String>,
        val explicitTailRuleFileIds: Set<String>,
        val deliverableRuleFileIds: Set<String>,
        val unreadableRuleFileIds: Set<String>,
        val readableNonAnchoredRuleFileIds: Set<String>,
    )

    /** 收集生效压缩段内规则分类文档及其在未压缩尾部可能匹配的同源副本，供 [CompactionBatch] 在锁外 IO 线程预热缓存。 */
    internal fun collectRuleAnchorCandidateFiles(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
    ): List<FileAttachment> {
        if (active.isEmpty()) return emptyList()
        val covered = BooleanArray(rounds.size)
        val ruleFiles = ArrayList<FileAttachment>()
        val ruleIds = HashSet<String>()
        val ruleDedupKeys = HashSet<String>()
        val ruleNames = HashSet<String>()
        for (resolved in active) {
            val end = min(resolved.endRoundIndex, rounds.lastIndex)
            if (resolved.startRoundIndex > end) continue
            val docTypes = resolved.span.docTypes
            for (roundIndex in resolved.startRoundIndex..end) {
                covered[roundIndex] = true
                for (file in rounds[roundIndex].question.files) {
                    if (file.isImage || file.excludeFromMemory) continue
                    val cls = docTypes?.let { lookupDocType(it, file) } ?: fallbackRuleType(file)
                    if (cls == null) continue
                    if (cls != "rule_or_persona" && !cls.startsWith("rule_replace:")) continue
                    ruleFiles.add(file)
                    ruleIds.add(file.id)
                    ruleDedupKeys.add(attachmentDedupKey(file))
                    if (file.name.isNotBlank()) ruleNames.add(file.name)
                }
            }
        }
        if (ruleFiles.isEmpty()) return emptyList()
        for (index in rounds.indices) {
            if (covered[index]) continue
            for (file in rounds[index].question.files) {
                if (file.isImage || file.excludeFromMemory) continue
                if (file.id in ruleIds || attachmentDedupKey(file) in ruleDedupKeys ||
                    (file.name.isNotBlank() && file.name in ruleNames)
                ) {
                    ruleFiles.add(file)
                }
            }
        }
        return ruleFiles
    }

    /** 估算当前生效压缩段经静态锚定后额外注入的规则原文 Token，供统计、路由与净节省守卫统一计入。 */
    internal fun estimatedAnchoredRuleTokens(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        readRuleText: (FileAttachment) -> String?,
    ): Int {
        return estimatedAnchoredRuleTokensByFile(rounds, active, readRuleText).values.sum()
    }

    /** 按被锚定文件 ID 拆分静态原文 Token，供净节省守卫精确区分本段首次新增与既有沉没锚定。 */
    internal fun estimatedAnchoredRuleTokensByFile(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        readRuleText: (FileAttachment) -> String?,
    ): Map<String, Int> {
        val anchored = collectAnchoredRuleDocs(rounds, deduplicateOralRuleSections(active), readRuleText)
        if (anchored.isEmpty()) return emptyMap()
        return anchored.associateTo(LinkedHashMap()) { doc ->
            doc.fileId to estimateTextTokens("【《${doc.name}》原文】\n${doc.text.trim()}")
        }
    }

    internal fun lookupDocType(docTypes: Map<String, String>, file: FileAttachment): String? =
        docTypes[file.id]
            ?: docTypes[attachmentDedupKey(file)]
            ?: docTypes[file.name]

    /**
     * Deterministic fallback for a named rule document when the summarizer omitted the optional
     * `doc_types` line or used an id from an earlier upload.  The fallback is intentionally based
     * only on the filename signal and never promotes ordinary novels, images, or opt-out files.
     */
    private fun fallbackRuleType(file: FileAttachment): String? =
        if (!file.isImage && !file.excludeFromMemory && CompactionAttachmentPolicy.hasRuleSignal(file.name)) {
            "rule_or_persona"
        } else {
            null
        }

    private fun isEligibleRuleOriginal(file: FileAttachment, text: String): Boolean {
        if (file.isImage || file.excludeFromMemory) return false
        val ext = file.name.substringAfterLast('.', "").lowercase(Locale.ROOT)
        if (ext in DOC_CLASSIFY_EXCLUDED_EXTS) return false
        if (text.contains("...[已截断") || text.contains("[...中间内容已省略...]")) return false
        val nonWs = text.count { !it.isWhitespace() }
        return nonWs in 50..15_000
    }

    /**
     * 按最终协议真实投递结果（[isTailFileDelivered]）重新构建顶部「全局规则与设定原文锚定」跨度。
     * 当未压缩尾部规则副本因协议内联预算耗尽、被截断或代理不支持内联该格式而未能完整进入请求体时，
     * 自动恢复至顶部静态锚定，确保规则文档在最终消息体中至少存在一种完整投递方式。
     */
    internal fun buildAnchoredRuleSpan(
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        readRuleText: (FileAttachment) -> String?,
        documentQuery: String = "",
        currentFiles: List<FileAttachment> = emptyList(),
        isTailFileDelivered: (FileAttachment) -> Boolean,
    ): CompactionSpan? {
        val rounds = contextRounds(visibleMessages)
        val rawActive = resolveActiveCompactions(rounds, compactions)
        if (rawActive.isEmpty()) return null
        val active = deduplicateOralRuleSections(rawActive)
        val projection = resolveRuleProjection(
            rounds = rounds,
            active = active,
            readRuleText = readRuleText,
            excludeExplicitTail = true,
            isTailFileDeliverable = isTailFileDelivered,
        )
        if (projection.anchored.isEmpty()) return null
        val request = DocumentRecall.resolve(documentQuery, rounds, visibleMessages, currentFiles)
        val anchored = projection.anchored.filterNot { request.hidesAnchor(it.name) }
        if (anchored.isEmpty()) return null
        val summary = ruleSummary(anchored, request.hit)
        val tokens = estimateTextTokens(summary)
        val first = active.first().span
        return first.copy(
            id = "rule-anchor-${first.id}",
            title = "全局规则与设定原文锚定",
            summary = summary,
            coveredRounds = 0,
            originalTokensEstimate = tokens,
            summaryTokensEstimate = tokens,
            docTypes = null,
        )
    }

    /**
     * Don't turn an incremental summary into another copy of a standing document.
     * Require a managed content identity AND the full text. Never rely on a filename,
     * a similar excerpt, a later uncompressed source or a superseded rule.
     */
    internal fun repeatedAnchoredRules(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        target: CompactionTarget,
        read: (FileAttachment) -> String?,
    ): Set<String> {
        if (target.startRoundIndex < 1 || active.isEmpty()) return emptySet()
        val candidates = target.rounds.flatMap { round ->
            round.question.files.filter { file ->
                !file.isImage && !file.excludeFromMemory && attachmentDedupKey(file).startsWith("hash:")
            }
        }.groupBy(::attachmentDedupKey)
        if (candidates.isEmpty()) return emptySet()
        // A copy in the tail must not vouch for its own availability once compacted.
        val anchors = resolveRuleProjection(rounds, active, read, excludeExplicitTail = false,
            isTailFileDeliverable = { false }).anchored.associateBy { it.fileId }
        if (anchors.isEmpty()) return emptySet()
        val liveRules = ContextTransmission.standingRules(rounds.asSequence().map { it.question })
        val verified = hashSetOf<String>()
        for (part in active) {
            if (part.endRoundIndex >= target.startRoundIndex || part.span.editedByUser == true) continue
            for (index in part.startRoundIndex..part.endRoundIndex) {
                for (old in rounds[index].question.files) {
                    if (old.isImage || old.excludeFromMemory) continue
                    if (old.id !in liveRules.fileIds) continue
                    val anchor = anchors[old.id] ?: continue
                    for (file in candidates[attachmentDedupKey(old)].orEmpty()) {
                        if (file.id !in liveRules.fileIds || file.size != old.size || file.mimeType != old.mimeType) continue
                        val text = read(file)?.trim() ?: continue
                        if (text == anchor.text.trim() && isEligibleRuleOriginal(file, text)) verified.add(file.id)
                    }
                }
            }
        }
        return verified
    }

    private fun collectAnchoredRuleDocs(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        readRuleText: (FileAttachment) -> String?,
        excludeExplicitTail: Boolean = true,
    ): List<AnchoredRuleDoc> =
        resolveRuleProjection(rounds, active, readRuleText, excludeExplicitTail).anchored

    private fun resolveRuleProjection(
        rounds: List<ContextRound>,
        active: List<ResolvedCompactionSpan>,
        readRuleText: (FileAttachment) -> String?,
        excludeExplicitTail: Boolean,
        isTailFileDeliverable: (FileAttachment) -> Boolean = { true },
    ): ResolvedRuleProjection {
        val empty = ResolvedRuleProjection(
            anchored = emptyList(),
            supersededFileIds = emptySet(),
            explicitTailRuleFileIds = emptySet(),
            deliverableRuleFileIds = emptySet(),
            unreadableRuleFileIds = emptySet(),
            readableNonAnchoredRuleFileIds = emptySet(),
        )
        if (active.isEmpty()) return empty
        val covered = BooleanArray(rounds.size)
        val ruleIds = HashSet<String>()
        val ruleDedupKeys = HashSet<String>()
        val ruleNames = HashSet<String>()
        for (item in active) {
            val end = min(item.endRoundIndex, rounds.lastIndex)
            if (item.startRoundIndex > end) continue
            val docTypes = item.span.docTypes
            for (index in item.startRoundIndex..end) {
                covered[index] = true
                for (file in rounds[index].question.files) {
                    if (file.isImage || file.excludeFromMemory) continue
                    val cls = docTypes?.let { lookupDocType(it, file) } ?: fallbackRuleType(file)
                    if (cls == null) continue
                    if (cls != "rule_or_persona" && !cls.startsWith("rule_replace:")) continue
                    ruleIds.add(file.id)
                    ruleDedupKeys.add(attachmentDedupKey(file))
                    if (file.name.isNotBlank()) ruleNames.add(file.name)
                }
            }
        }
        if (ruleIds.isEmpty()) return empty

        // 先独立识别未压缩尾部真正可用且将投递的规则副本（排除图片、excludeFromMemory 与不可读/截断原件）。
        val tailRules = ArrayList<TailRuleFile>()
        for (index in rounds.indices) {
            if (covered[index]) continue
            for (file in rounds[index].question.files) {
                if (file.isImage || file.excludeFromMemory) continue
                val dedup = attachmentDedupKey(file)
                val matchesCandidate = file.id in ruleIds || dedup in ruleDedupKeys ||
                    (file.name.isNotBlank() && file.name in ruleNames)
                if (!matchesCandidate) continue
                if (!isTailFileDeliverable(file)) continue
                val text = runCatching { readRuleText(file) }.getOrNull()?.trim().orEmpty()
                if (!isEligibleRuleOriginal(file, text)) continue
                tailRules.add(TailRuleFile(file, dedup, text))
            }
        }

        val anchored = linkedMapOf<String, AnchoredRuleDoc>()
        val seenCompacted = ArrayList<FileAttachment>()
        val supersededFileIds = HashSet<String>()
        val explicitTailRuleFileIds = HashSet<String>()
        val deliverableRuleFileIds = HashSet<String>()
        val unreadableRuleFileIds = HashSet<String>()
        val readableNonAnchoredRuleFileIds = HashSet<String>()

        fun removeReplaced(target: String, replacerId: String) {
            val clean = target.trim()
            if (clean.isEmpty()) return
            val stale = anchored.filterValues { doc ->
                doc.fileId != replacerId && (doc.fileId == clean || doc.name == clean || clean in doc.keys)
            }.keys
            stale.forEach { anchored.remove(it) }
            for (earlier in seenCompacted) {
                if (earlier.id != replacerId &&
                    (earlier.id == clean || attachmentDedupKey(earlier) == clean || earlier.name == clean)
                ) {
                    supersededFileIds.add(earlier.id)
                }
            }
        }

        for (resolved in active) {
            val docTypes = resolved.span.docTypes
            val end = min(resolved.endRoundIndex, rounds.lastIndex)
            if (resolved.startRoundIndex > end) continue
            for (roundIndex in resolved.startRoundIndex..end) {
                for (file in rounds[roundIndex].question.files) {
                    if (file.isImage || file.excludeFromMemory) continue
                    val dedup = attachmentDedupKey(file)
                    val cls = docTypes?.let { lookupDocType(it, file) } ?: fallbackRuleType(file)
                    if (cls == "rule_or_persona" || (cls != null && cls.startsWith("rule_replace:"))) {
                        val matchedTailByKey = tailRules.lastOrNull { it.file.id == file.id || it.dedupKey == dedup }
                        val matchedTail: TailRuleFile?
                        val effectiveText: String?
                        if (matchedTailByKey != null) {
                            matchedTail = matchedTailByKey
                            effectiveText = matchedTailByKey.text
                        } else {
                            val rawText = runCatching { readRuleText(file) }.getOrNull()?.trim().orEmpty()
                            if (isEligibleRuleOriginal(file, rawText)) {
                                effectiveText = rawText
                                matchedTail = tailRules.lastOrNull {
                                    it.file.name.isNotBlank() && it.file.name == file.name && it.text == rawText
                                }
                            } else {
                                if (rawText.isEmpty()) unreadableRuleFileIds.add(file.id)
                                else {
                                    readableNonAnchoredRuleFileIds.add(file.id)
                                    // Short replacements travel as attachments. Their length alone
                                    // must not keep the superseded full-text anchor alive.
                                    if (cls.startsWith("rule_replace:") && rawText.count { !it.isWhitespace() } in 1..49 &&
                                        file.size in 1L..CompactionAttachmentPolicy.MAX_CARRIED_PLAIN_TEXT_DOC_BYTES &&
                                        !rawText.contains("...[已截断") && !rawText.contains("[...中间内容已省略...]")) {
                                        removeReplaced(cls.removePrefix("rule_replace:"), file.id)
                                    }
                                }
                                matchedTail = null
                                effectiveText = null
                            }
                        }
                        if (effectiveText != null) {
                            deliverableRuleFileIds.add(file.id)
                            // 只要新版规则实际可用并会投递（无论在顶部锚定还是未压缩尾部重发），都必须废止被替换的旧规则。
                            if (cls.startsWith("rule_replace:")) {
                                removeReplaced(cls.removePrefix("rule_replace:"), file.id)
                            }
                            val existingKey = anchored.entries.firstOrNull { (_, doc) ->
                                doc.fileId == file.id || dedup in doc.keys
                            }?.key
                            if (excludeExplicitTail && matchedTail != null) {
                                if (existingKey != null) anchored.remove(existingKey)
                                explicitTailRuleFileIds.add(file.id)
                                for (earlier in seenCompacted) {
                                    if (earlier.id == file.id || attachmentDedupKey(earlier) == dedup) {
                                        explicitTailRuleFileIds.add(earlier.id)
                                    }
                                }
                            } else {
                                if (existingKey != null) anchored.remove(existingKey)
                                anchored[file.id] = AnchoredRuleDoc(
                                    fileId = file.id,
                                    name = file.name,
                                    text = effectiveText,
                                    keys = setOf(file.id, dedup, file.name),
                                )
                            }
                        }
                    }
                    seenCompacted.add(file)
                }
            }
        }
        // 先完成全部 rule_replace 归并，再按最新优先挑选有限预算内的文档，最后恢复时间顺序注入。
        val selected = ArrayList<AnchoredRuleDoc>(MAX_VERBATIM_RULE_ANCHOR_DOCS)
        var usedChars = 0
        for (doc in anchored.values.toList().asReversed()) {
            if (selected.size >= MAX_VERBATIM_RULE_ANCHOR_DOCS) break
            val chars = doc.text.count { !it.isWhitespace() }
            if (usedChars + chars > MAX_VERBATIM_RULE_ANCHOR_CHARS) continue
            selected.add(doc)
            usedChars += chars
        }
        selected.reverse()
        return ResolvedRuleProjection(
            anchored = selected,
            supersededFileIds = supersededFileIds,
            explicitTailRuleFileIds = explicitTailRuleFileIds,
            deliverableRuleFileIds = deliverableRuleFileIds,
            unreadableRuleFileIds = unreadableRuleFileIds,
            readableNonAnchoredRuleFileIds = readableNonAnchoredRuleFileIds,
        )
    }

    private fun normalizeOralRuleLine(line: String): String =
        ORAL_RULE_BULLET.replace(line.trim(), "").replace(Regex("""\s+"""), " ").trim()

    /** 投影时只保留最新一份重复的 `### 0.` 口头规则，不改已经落盘的摘要；从最新块向旧块扫描以认领唯一副本。 */
    private fun deduplicateOralRuleSections(active: List<ResolvedCompactionSpan>): List<ResolvedCompactionSpan> {
        if (active.size <= 1) return active
        val seen = HashSet<String>()
        val deduplicatedNewestFirst = active.asReversed().map { resolved ->
            val summary = resolved.span.summary
            if (!summary.contains("###")) return@map resolved
            val lines = summary.split('\n')
            if (lines.none { ORAL_RULE_HEADING.containsMatchIn(it.trim()) }) return@map resolved
            val out = mutableListOf<String>()
            var changed = false
            var index = 0
            while (index < lines.size) {
                val line = lines[index]
                if (!ORAL_RULE_HEADING.containsMatchIn(line.trim())) {
                    out.add(line)
                    index += 1
                    continue
                }
                val heading = line
                index += 1
                val kept = mutableListOf<String>()
                var hadContent = false
                while (index < lines.size && !MARKDOWN_HEADING.containsMatchIn(lines[index].trim())) {
                    val body = lines[index]
                    val norm = normalizeOralRuleLine(body)
                    if (norm.isEmpty()) {
                        if (kept.lastOrNull() != "") kept.add("")
                    } else {
                        hadContent = true
                        if (norm in seen) {
                            changed = true
                        } else {
                            seen.add(norm)
                            kept.add(body)
                        }
                    }
                    index += 1
                }
                while (kept.lastOrNull() == "") kept.removeAt(kept.lastIndex)
                if (!hadContent) {
                    out.add(heading)
                } else if (kept.isNotEmpty()) {
                    out.add(heading)
                    out.addAll(kept)
                } else {
                    changed = true
                }
            }
            if (!changed) resolved else resolved.copy(
                span = resolved.span.copy(summary = out.joinToString("\n").replace(Regex("""\n{3,}"""), "\n\n").trim()),
            )
        }
        return deduplicatedNewestFirst.asReversed()
    }

    /** 将单段压缩记忆 [span] 及绑定透传附件清单包装为注入模型上下文的一对合成 `(userMessage, assistantAck)` 文本。 */
    fun toCompactionMessagePair(
        span: CompactionSpan,
        carriedFiles: List<FileAttachment> = emptyList(),
    ): Pair<String, String> {
        val safeTitle = buildString(span.title.length) {
            for (ch in span.title) {
                when (ch) {
                    '&' -> append("&amp;")
                    '"' -> append("&quot;")
                    '<' -> append("&lt;")
                    '>' -> append("&gt;")
                    else -> append(ch)
                }
            }
        }
        val safeBody = CONTEXT_MEMORY_CLOSE.replace(span.summary.trim(), "&lt;/context_memory&gt;")
        val isRuleAnchor = span.title == "全局规则与设定原文锚定" && span.coveredRounds == 0
        val footer = when {
            isRuleAnchor -> "以上是对话全程生效的全局规则与设定原文，请严格逐条遵循其中的人设、世界观、格式与禁忌要求。"
            carriedFiles.isEmpty() -> "按用户当前要求自然承接已确认的事实、设定和约束，偏好和示例只作参考。"
            else -> {
                val names = carriedFiles.joinToString("、") { it.name }
                "本段附有此前的规则或参考资料（$names）。请在用户指定的范围内严格遵循记忆与附件中的格式规范、篇幅要求、设定和禁忌，偏好和示例只作参考。"
            }
        }
        val openTag = if (isRuleAnchor) {
            "<context_memory title=\"$safeTitle\">"
        } else {
            "<context_memory title=\"$safeTitle\" rounds=\"${span.coveredRounds}\">"
        }
        val user = "$openTag\n$safeBody\n</context_memory>\n$footer"
        val assistant = "已载入此前记忆，我将保持上下文与设定连贯继续。"
        return user to assistant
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

    /**
     * 生成跨新开会话承接记忆的完整首轮提示词（上限 36000 字符）：
     * 1. 优先注入当前活跃压缩段锚定的静态规则原文（`rule_or_persona` / `rule_replace`，经 [readRuleText] 读取）与去重后的口头规则摘要
     *    （多跨度重复 `### 0.` 仅保留最新一份，避免吃光 36k 字符预算，FL-28）；
     * 2. 按 covered 集合而非单一最大终点下标挑选未压缩轮次：压缩空洞中的真实轮次与近期原话同样必须交接，绝不静默丢弃；
     * 3. 预算紧张时按轮均分衔接段字符预算，保证所有选中的未覆盖轮次都有内容保留。
     */
    fun buildHandoffPrompt(
        title: String,
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        readRuleText: ((FileAttachment) -> String?)? = null,
    ): String {
        val rounds = contextRounds(visibleMessages)
        val rawActive = resolveActiveCompactions(rounds, compactions)
        val active = deduplicateOralRuleSections(rawActive)
        val anchored = if (readRuleText == null) {
            emptyList()
        } else {
            // 跨会话交接为纯文本提示词（尾部不附带原件实体），因此既必须执行 rule_replace 淘汰旧规则，也要保留尾部重发的新版规则原文。
            collectAnchoredRuleDocs(rounds, active, readRuleText, excludeExplicitTail = false)
        }
        val header = buildString {
            append("以下是来自前序对话")
            if (title.isNotBlank()) append("「$title」")
            append("的承接记忆，请在此基础上继续与我对话：\n\n")
        }
        val footer = "请确认已承接上述记忆，并等待我的下一步指示。"

        // 1. Anchored verbatim rule documents have top priority: they are still-active global rules the new session must obey.
        val anchoredSection = if (anchored.isEmpty()) "" else buildString {
            append("【生效规则原文锚定（请继续严格遵守）】\n")
            for (doc in anchored) {
                append("《").append(doc.name).append("》原文：\n").append(doc.text.trim()).append("\n\n")
            }
        }

        // 2. Use the covered set to select every real uncovered round: holes left by a failed middle compaction span
        //    plus the recent tail must all be handed off (a single `lastCompactedEnd` dropped gap rounds).
        val covered = BooleanArray(rounds.size)
        for (a in active) {
            val end = min(a.endRoundIndex, rounds.lastIndex)
            if (a.startRoundIndex > end) continue
            for (i in a.startRoundIndex..end) covered[i] = true
        }
        val lastCovered = active.maxOfOrNull { it.endRoundIndex } ?: -1
        val tailCount = if (active.isNotEmpty()) HANDOFF_TAIL_ROUNDS_WITH_MEMORY else HANDOFF_TAIL_ROUNDS_NO_MEMORY
        val uncovered = rounds.indices.filter { !covered[it] }
        val gapRounds = uncovered.filter { it <= lastCovered }
        val recentTailRounds = uncovered.filter { it > lastCovered }.takeLast(tailCount)
        val tailIndices = (gapRounds + recentTailRounds).distinct().sorted()
        val tailSection = buildHandoffTailSection(rounds, tailIndices)

        // 3. Summaries from active spans (already oral-rule deduplicated) within the remaining budget.
        val summaryBudget = (MAX_HANDOFF_CHARS - header.length - anchoredSection.length - tailSection.length - footer.length - 32)
            .coerceAtLeast(1200)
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

        val full = header + anchoredSection + summarySection + tailSection + footer
        return if (full.length > MAX_HANDOFF_CHARS) full.take(MAX_HANDOFF_CHARS) else full
    }

    /**
     * 组装交接提示词的【近期对话衔接】段：按 [indices] 顺序保留所有选中的未覆盖轮次；
     * 当逐轮默认截断（问 1200 / 答 1600 字符）总和超过 14,000 字符时，按轮数均分预算重排而非从头部截掉整轮。
     */
    private fun buildHandoffTailSection(rounds: List<ContextRound>, indices: List<Int>): String {
        if (indices.isEmpty()) return ""
        val sectionHead = "【近期对话衔接】\n"
        val sectionLimit = 14_000
        fun render(contentPerRound: Int?): String = buildString {
            append(sectionHead)
            for (i in indices) {
                val r = rounds.getOrNull(i) ?: continue
                val qLimit: Int
                val aLimit: Int
                if (contentPerRound == null) {
                    qLimit = 1200
                    aLimit = 1600
                } else {
                    qLimit = (contentPerRound * 42 / 100).coerceAtLeast(48)
                    aLimit = (contentPerRound - qLimit).coerceAtLeast(48)
                }
                append("用户：").append(r.question.content.trim().take(qLimit)).append('\n')
                append("助手：").append(r.reply.fullTextContent.trim().take(aLimit)).append("\n\n")
            }
        }
        val full = render(null)
        if (full.length <= sectionLimit) return full
        // Each round renders 9 framing chars ("用户：" + "\n" + "助手：" + "\n\n") plus the allocated content budget.
        val available = sectionLimit - sectionHead.length - 32 - indices.size * 9
        val perRound = (available / indices.size).coerceAtLeast(96)
        val compact = render(perRound)
        return if (compact.length <= sectionLimit) compact else compact.take(sectionLimit)
    }

    /**
     * 纯本地零延迟 IDF 历史细节召回引擎：当用户当前提问 [query] 触发回忆意图或命中已压缩区间专有关键词时，
     * 对已压缩原始轮次按逆文档频率与关键词权重检索并提取最多 2 段聚焦原文切片注入 `<recalled_memory>`。
     */
    fun recallRelevantHistory(
        query: String,
        visibleMessages: List<ChatMessage>,
        compactions: List<CompactionSpan>?,
        pairedImageRounds: Set<Int> = emptySet(),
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
            if (roundNum in alreadyRecalled || roundNum in pairedImageRounds) return@forEachIndexed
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
