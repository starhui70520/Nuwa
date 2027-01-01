package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent

/**
 * 模块职责：上下文压缩摘要流式响应完整性校验器（[CompactionResponse]）与会话并发修改乐观锁守卫（[CompactionGuard]）。
 * 调用链与依赖：由 [SponsoredSummarizer] 喂入流式事件，由 [CompactionBatch] 在每次请求前后执行乐观校验与增量合并；依赖 [ContextCompaction]。
 * 核心约束与容错边界：
 * 1. 半截/模板回复零容忍：[CompactionResponse.asSpan] 强制要求收到 `end_turn` 或 `stop` 正常结束信号、不含模板占位块、且剥离 `<!-- KEYWORDS: ... -->` 后摘要正文非空，任何异常流绝不替换原始对话轮次。
 * 2. 净节省硬门槛与乐观锁：[CompactionGuard.merge] 核对当前会话 ID、既有摘要列表与目标轮次消息快照均未被外部篡改，且新摘要+透传附件提示词的估算 Token 必须严格小于原轮次总 Token，否则拒绝采纳。
 * 3. 安全清理已禁用旧摘要：`purgeDisabled = true` 时仅清理在批次启动时已处于禁用态且其覆盖轮次现已被新生效摘要 100% 覆盖的旧记录，中途被打断的重整理绝不误删未触及区间的备份记忆。
 */
internal class CompactionResponse {
    private val text = StringBuilder()
    private var finished = false
    private var invalid = false
    var inputTokens: Int? = null
        private set
    var outputTokens: Int? = null
        private set

    companion object {
        /** 判断流异常是否属于非网关代理层面的请求体超限错误（HTTP 400/413/422 且标记 `sizeRejected`），可触发区间二分降级。 */
        fun isSizeError(error: AiStreamException) = error.sizeRejected &&
            error.gatewayStatus == null && error.httpStatus in setOf(400, 413, 422)

        /** 判断流异常是否属于网络传输中断、网关超时、429 限流或 5xx 服务端故障，应暂停后续区间派发。 */
        fun shouldPause(error: AiStreamException): Boolean =
            error.httpStatus <= 0 || error.gatewayStatus != null ||
                error.httpStatus == 408 || error.httpStatus == 429 || error.httpStatus in 500..599
    }

    /** 消费单条模型流式事件，累积文本增量、Token 用量并监控停止原因与模板块标记。 */
    fun accept(event: StreamEvent) {
        when (event) {
            is StreamEvent.BlockStart -> (event.block as? ReplyBlock.Text)?.let {
                if (it.isTemplate) invalid = true
                text.append(it.text)
            }
            is StreamEvent.TextDelta -> text.append(event.text)
            is StreamEvent.Meta -> event.stopReason?.let { reason ->
                if (reason == "end_turn" || reason == "stop") finished = true else invalid = true
            }
            is StreamEvent.Usage -> {
                inputTokens = event.inputTokens ?: inputTokens
                outputTokens = event.outputTokens ?: outputTokens
            }
            else -> Unit
        }
    }

    /** 校验流式摘要已完整合法结束，提取正文与尾部关键词并封装为 [CompactionSpan]。 */
    fun asSpan(target: CompactionTarget, source: CompactionSource, model: String): CompactionSpan {
        if (!finished && !invalid) throw AiStreamException("摘要流中断，已保留原文")
        check(finished && !invalid) { "摘要未正常结束，已保留原文" }
        val parsed = ContextCompaction.parseCompactionModelText(text.toString())
        check(parsed.summary.isNotBlank() && !parsed.summary.startsWith("<!-- KEYWORDS:", ignoreCase = true)) {
            "未收到摘要正文，已保留原文"
        }
        check(!ContextCompaction.requiresRuleLedger(target) || ContextCompaction.hasRuleLedger(parsed.summary)) {
            "规则摘要缺少硬性规则账本，已保留原文"
        }
        return CompactionSpan(
            startMessageId = target.rounds.first().question.id,
            endMessageId = target.rounds.last().reply.id,
            title = target.title,
            summary = parsed.summary,
            keywords = parsed.keywords.ifEmpty { null },
            source = source,
            coveredRounds = target.rounds.size,
            originalTokensEstimate = target.rounds.sumOf(ContextCompaction::estimateRoundTokens),
            summaryTokensEstimate = ContextCompaction.estimateTextTokens(parsed.summary),
            model = model,
            // Known resends did not go back through the classifier. Keep the original
            // role on the new IDs without passing on an old replacement instruction.
            docTypes = if (target.repeatedRuleIds.isEmpty()) parsed.docTypes
                else parsed.docTypes.orEmpty() + target.repeatedRuleIds.associateWith { "rule_or_persona" },
        )
    }
}

/** 压缩期间目标会话被切换、记忆被手动编辑或原始轮次发生变更时抛出的乐观锁冲突异常。 */
internal class StaleCompaction(message: String) : IllegalStateException(message)

/**
 * 批次级会话乐观锁校验与摘要合并器（在单线程宿主调度器上串行调用，保证并发模型请求按完成顺序安全合入）。
 */
internal class CompactionGuard(initial: ChatSession, private val purgeDisabled: Boolean) {
    private val sessionId = initial.id
    /** 投影期额外注入的静态规则原文 Token 估算器，由批次在启动时注入；默认不计入。 */
    var anchoredRuleTokenEstimator: ((List<ContextRound>, List<ResolvedCompactionSpan>) -> Int)? = null
    /** 按文件拆分的静态锚定 Token 估算器，用于同步计量本段原件原有成本，避免左右口径不对称。 */
    var anchoredRuleTokenBreakdown: ((List<ContextRound>, List<ResolvedCompactionSpan>) -> Map<String, Int>)? = null
    private var expected = initial.compactions.orEmpty()
    private val disabledAtStart = expected.filter { it.disabled == true }.mapTo(HashSet()) { it.id }

    /** 返回当前已提交的预期摘要列表，供 [CompactionBatch] 在锁外 IO 线程预热规则原文缓存使用。 */
    internal fun currentExpectedCompactions(): List<CompactionSpan> = expected

    /** 校验最新会话状态 [latest] 与本批次预期快照及目标轮次原文完全一致；不一致时抛出 [StaleCompaction]。 */
    fun requireCurrent(latest: ChatSession?, target: CompactionTarget): ChatSession {
        if (latest == null || latest.id != sessionId || !latest.hasLoadedMessages)
            throw StaleCompaction("会话已切换，已保留原文")
        if (latest.compactions.orEmpty() != expected)
            throw StaleCompaction("记忆已被修改，已保留原文")
        val rounds = ContextCompaction.contextRounds(latest.visibleMessages())
        val start = target.startRoundIndex
        val end = target.endRoundIndex
        if (start < 0 || end !in start until rounds.size || rounds.subList(start, end + 1) != target.rounds)
            throw StaleCompaction("原文已变更，已放弃过期摘要")
        return latest
    }

    /** 校验新生成的 [span] 不重叠、确实生效且实现正向 Token 节省后，将其合入会话并按需清理已被完全覆盖的旧禁用记忆。 */
    fun merge(latest: ChatSession?, target: CompactionTarget, span: CompactionSpan): ChatSession {
        val session = requireCurrent(latest, target)
        val rounds = ContextCompaction.contextRounds(session.visibleMessages())
        val start = target.startRoundIndex
        val end = target.endRoundIndex
        check(span.startMessageId == rounds[start].question.id && span.endMessageId == rounds[end].reply.id) {
            "摘要与原文不匹配，已保留原文"
        }
        val before = ContextCompaction.resolveActiveCompactions(rounds, expected)
        if (before.any { it.startRoundIndex <= end && it.endRoundIndex >= start })
            throw StaleCompaction("该段已被整理")
        val previousAnchorBreakdown = anchoredRuleTokenBreakdown?.invoke(rounds, before).orEmpty()
        val next = expected + span
        val active = ContextCompaction.resolveActiveCompactions(rounds, next)
        val index = active.indexOfFirst { it.span.id == span.id }
        check(index >= 0) { "摘要未生效，已保留原文" }
        val files = ContextCompaction.selectCarriedAttachmentsBySpan(rounds, active)[index].orEmpty()
        val (user, assistant) = ContextCompaction.toCompactionMessagePair(span, files)
        // 比较“压缩后总投影（摘要提示 + 全部现存锚定）”与“压缩前实际基线（原轮次 + 既有锚定 + 本段原件原本的规则文本）”。
        // 规则被更短新版替换或预算淘汰时锚定集合会缩小，必须保留这部分真实收益，不能把负增量截成 0。
        val currentAnchorBreakdown = anchoredRuleTokenBreakdown?.invoke(rounds, active).orEmpty()
        // 右侧原始成本同步计入本段原件里原本就随轮次发送、此次才迁入顶部锚定的规则文档 Token，保证首次引入大规则仍能正确判定净节省。
        val targetFileIds = target.rounds.flatMap { it.question.files }.mapTo(HashSet()) { it.id }
        val originalRuleCost = currentAnchorBreakdown.filterKeys { it in targetFileIds && it !in previousAnchorBreakdown }.values.sum()
        val summaryCost = ContextCompaction.estimateTextTokens(user) + ContextCompaction.estimateTextTokens(assistant) + 16
        val projectedAfter = summaryCost + currentAnchorBreakdown.values.sum()
        val originalCost = target.rounds.sumOf(ContextCompaction::estimateRoundTokens) +
            previousAnchorBreakdown.values.sum() + originalRuleCost
        check(projectedAfter < originalCost) { "摘要未节省上下文，已保留原文" }
        // An interrupted re-compaction must not discard disabled memories for untouched ranges.
        expected = if (purgeDisabled && disabledAtStart.isNotEmpty()) {
            val covered = BooleanArray(rounds.size)
            active.forEach { a -> for (i in a.startRoundIndex..a.endRoundIndex) covered[i] = true }
            val starts = rounds.indices.associateBy { rounds[it].question.id }
            val ends = rounds.indices.associateBy { rounds[it].reply.id }
            next.filterNot { old ->
                if (old.id !in disabledAtStart) return@filterNot false
                val first = starts[old.startMessageId] ?: return@filterNot false
                val last = ends[old.endMessageId] ?: return@filterNot false
                first <= last && (first..last).all { covered[it] }
            }
        } else next
        return session.copy(
            compactions = expected,
            compactionsUpdatedAt = maxOf(System.currentTimeMillis(), (session.compactionsUpdatedAt ?: 0L) + 1L),
        )
    }
}
