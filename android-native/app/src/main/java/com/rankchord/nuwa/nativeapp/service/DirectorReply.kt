package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent

/**
 * 模块职责：多角色剧场导演（Director）两阶段（第一阶段输出开场叙事 + `<call_character>` 调度 XML；第二阶段融合角色真实回应合成正文）流式状态机与提示词安全封装器。
 * 调用链与依赖：由群聊导演回合控制器驱动；依赖 [CharacterCreationService]、[CharacterTurnPolicy]、[GeneratedTurnGuard] 与 [RequestUsage]。
 * 核心约束与容错边界：
 * 1. XML 调度指令零外泄：[DirectorReply.snapshot] 始终通过 `visibleDirectorStreamPrefix` 剥离 `<call_character>` 及其残缺前缀，确保流式预览与最终入库消息绝不出现导演内部调度 XML。
 * 2. 前置全量阵容校验与防递归调用：[DirectorPlan.parse] 在发起任何外部子调用前校验所有被点名角色（含超额部分）均存在于项目阵容中，截断保留前 3 个调用；第二阶段合成对角色回复做严格 XML 转义并在完成时断言未再次出现 `<call_character` 标签。
 * 3. 跨阶段累计计费：[beginSynthesis] 将第一阶段规划消耗的 Token 用量作为 `previous` 传入新的 [RequestUsage]，确保最终助手消息准确记录两阶段合计 Token 消耗。
 */
internal data class DirectorPlan(
    val narrative: String,
    val calls: List<Pair<ParsedCharacterCall, String>>,
    val omitted: Int,
) {
    companion object {
        /** 解析并验证导演第一阶段完整输出 [text]，匹配阵容角色 ID 并按单轮上限裁剪为 [DirectorPlan]。 */
        fun parse(text: String, cast: List<CharacterCard>): DirectorPlan {
            val (opening, commands) = CharacterCreationService.validatedDirectorCalls(text)
            // Validate all names up front, even beyond the cap. No external calls for malformed plans.
            val resolved = commands.map { call ->
                val actor = CharacterCreationService.matchCharacterInCast(call.characterName, cast)
                    ?: throw AiStreamException("未能匹配导演指定的角色，请检查项目角色后重试")
                call to actor.id
            }
            val allowed = resolved.take(CharacterTurnPolicy.MAX_CALLS)
            return DirectorPlan(opening.trim(), allowed, resolved.size - allowed.size)
        }
    }

    /** 将原始提问、第一阶段开场铺垫及 XML 转义后的各角色真实演绎回复组装为导演第二阶段正文合成提示词。 */
    fun synthesisPrompt(question: String, responses: List<Pair<CharacterCard, String>>): String {
        check(responses.isNotEmpty() && responses.size == calls.size)
        return buildString {
            append(question).append("\n\n")
            if (narrative.isNotBlank()) {
                append("【你已写出的开场铺垫（请自然续接其后，不要重复抄写这段开场）】\n")
                append(narrative).append("\n\n")
            }
            append("【角色对话接口真实返回结果】\n")
            responses.forEachIndexed { index, (card, reply) ->
                check(card.id == calls[index].second && reply.isNotBlank())
                append("<character_response name=\"").append(escape(card.name)).append("\">\n")
                append(escape(reply)).append("\n</character_response>\n\n")
            }
            append("请综合以上角色真实回应中的语气、口癖、神态动作与态度立场，直接输出完整连贯的最终正文内容（严禁再输出任何 `<call_character>` 或 `<character_response>` XML 标签）。")
        }
    }

    private fun escape(value: String) = value.replace("&", "&amp;").replace("<", "&lt;")
        .replace(">", "&gt;").replace("\"", "&quot;")
}

/**
 * 导演回合两阶段流式事件累加器（严格隐藏规划 XML，并在规划与合成两阶段之间衔接开场铺垫文本、思考耗时与累计 Token 用量）。
 */
internal class DirectorReply(
    private val draft: ChatMessage,
    session: ChatSession?,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val tools = linkedMapOf<String, ReplyBlock>()
    init { draft.blocks.forEach(::addTool) }
    private val citations = linkedSetOf<TextCitation>()
    private val raw = StringBuilder()
    private val thinking = StringBuilder()
    private var thinkingIndex: Int? = null
    private var startedAt: Long? = null
    private var endedAt: Long? = null
    private var guard = GeneratedTurnGuard()
    private var usageCounter = RequestUsage(session)
    private var intro = ""
    private var synthesis = false
    private var stop: String? = null
    var usage: MessageTokenUsage? = null
        private set
    var title: String? = null
        private set

    /** 已累计的规划/合成正文与思考字符数，供导演回合沿用标准流式检查点的字符增量节流门槛。 */
    val characters: Int get() = raw.length + thinking.length

    /** 消费规划或合成阶段的单条流式事件。 */
    fun accept(event: StreamEvent) {
        guard.accept(event)
        when (event) {
            is StreamEvent.BlockStart -> when (val block = event.block) {
                is ReplyBlock.Text -> {
                    if (block.text.isNotEmpty()) closeThinking()
                    raw.append(block.text)
                    citations.addAll(block.citations)
                }
                is ReplyBlock.Thinking -> appendThinking(event.index, block.text)
                else -> addTool(block)
            }
            is StreamEvent.TextDelta -> {
                if (event.text.isNotEmpty()) closeThinking()
                raw.append(event.text)
            }
            is StreamEvent.ThinkingDelta -> appendThinking(event.index, event.text)
            is StreamEvent.BlockStop -> if (!synthesis && event.index == thinkingIndex) closeThinking()
            is StreamEvent.PrependToolBlocks -> event.blocks.forEach(::addTool)
            is StreamEvent.CitationDelta -> citations.add(event.citation)
            is StreamEvent.Meta -> {
                if (!event.stopReason.isNullOrBlank()) stop = event.stopReason
                if (!event.title.isNullOrBlank()) title = event.title
            }
            is StreamEvent.Usage -> usage = usageCounter.accept(event)
            else -> Unit
        }
    }

    private fun addTool(block: ReplyBlock) {
        if (block is ReplyBlock.WebSearchResult || block is ReplyBlock.WebFetchResult ||
            block is ReplyBlock.ServerToolUse
        ) tools[block.id] = block
    }

    private fun appendThinking(index: Int, text: String) {
        if (synthesis) return
        if (startedAt == null) startedAt = clock()
        thinkingIndex = index
        thinking.append(text)
    }

    private fun closeThinking() {
        if (startedAt != null && endedAt == null) endedAt = clock()
    }

    /** 结束第一阶段导演规划流，校验回复完整性并解析返回 [DirectorPlan]。 */
    fun finishPlan(cast: List<CharacterCard>): DirectorPlan {
        check(!synthesis)
        guard.requireComplete(raw)
        closeThinking()
        return DirectorPlan.parse(raw.toString(), cast)
    }

    /** 切入第二阶段导演合成模式：锁定开场叙事前缀 `intro`，重置流完整性守卫并继承第一阶段 Token 计数。 */
    fun beginSynthesis(plan: DirectorPlan, session: ChatSession?) {
        check(!synthesis && plan.calls.isNotEmpty())
        synthesis = true
        intro = plan.narrative.takeIf { it.isNotBlank() }?.plus("\n\n").orEmpty()
        raw.clear()
        stop = null
        guard = GeneratedTurnGuard()
        usageCounter = RequestUsage(session, usage)
        usage = usageCounter.snapshot()
    }

    /** 生成当前流式预览或终态（`done = true` 时强制校验完整性与无残留调度标签）的不可变 [ChatMessage] 快照。 */
    fun snapshot(done: Boolean = false): ChatMessage {
        if (done) {
            guard.requireComplete(raw)
            check(!synthesis || !raw.contains("<call_character", ignoreCase = true)) { "导演合成再次请求角色，请重试" }
        }
        val visible = intro + CharacterCreationService.visibleDirectorStreamPrefix(raw.toString())
        val body = if (done) visible.trim() else visible
        check(!done || body.isNotBlank()) { "导演未返回可用内容" }
        val seconds = endedAt?.let { end -> startedAt?.let { ((end - it) / 1000.0).coerceAtLeast(0.1) } }
        val blocks = buildList {
            if (thinking.isNotEmpty()) add(ReplyBlock.Thinking(
                text = thinking.toString(), startedAtMs = startedAt, endedAtMs = endedAt, elapsedSeconds = seconds,
            ))
            addAll(tools.values)
            if (body.isNotBlank()) add(ReplyBlock.Text(text = body, citations = citations.toList()))
        }
        return draft.copy(
            content = body,
            reasoning = thinking.toString(),
            thinkingSeconds = seconds,
            blocks = blocks,
            usage = usage ?: draft.usage,
            stopReason = stop,
            status = if (done) ReplyStatus.DONE else ReplyStatus.STREAMING,
        )
    }
}
