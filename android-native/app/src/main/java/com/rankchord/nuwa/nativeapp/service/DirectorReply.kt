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

internal data class DirectorPlan(
    val narrative: String,
    val calls: List<Pair<ParsedCharacterCall, String>>,
    val omitted: Int,
) {
    companion object {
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

/** Turn-local accumulator. Planning XML is never placed in the live or committed message. */
internal class DirectorReply(
    private val draft: ChatMessage,
    session: ChatSession?,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val tools = linkedMapOf<String, ReplyBlock>()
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

    fun accept(event: StreamEvent) {
        guard.accept(event)
        when (event) {
            is StreamEvent.BlockStart -> when (val block = event.block) {
                is ReplyBlock.Text -> {
                    raw.append(block.text)
                    citations.addAll(block.citations)
                }
                is ReplyBlock.Thinking -> appendThinking(event.index, block.text)
                else -> addTool(block)
            }
            is StreamEvent.TextDelta -> raw.append(event.text)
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

    fun finishPlan(cast: List<CharacterCard>): DirectorPlan {
        check(!synthesis)
        guard.requireComplete(raw)
        closeThinking()
        return DirectorPlan.parse(raw.toString(), cast)
    }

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
