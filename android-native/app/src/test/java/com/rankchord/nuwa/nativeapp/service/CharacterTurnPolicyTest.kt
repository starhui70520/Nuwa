package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import org.junit.Assert.*
import org.junit.Test

/**
 * 角色对话轮次策略、导演合成状态机与记忆数组解析测试套件（`CharacterTurnPolicyTest`）。
 *
 * - 模块职责：验证 `CharacterTurnPolicy`（1v1 模式本地模型降级、非官方中转域名别名隔离、首条独立开场白注入、子智能体私有对话历史裁剪）、
 *   `DirectorReply`（两阶段规划+合成中的流式标签遮罩、HTML 实体转义、引用合并与跨阶段 Token 累计），以及 `MemoryArrayReader` / `MemorySlotPolicy` 边界保护。
 * - 调用链与依赖：连接 `ChatViewModel` 角色轮次编排、`CharacterCreationService`、`ContextCompaction` 与 `DirectorReply`。
 * - 核心约束：
 *   1. 1v1 角色直聊强制关闭深度思考与联网搜索以保障响应即时性；仅官方 `api.deepseek.com` 默认端口允许将 `deepseek-reasoner` 映射为 `deepseek-chat`，第三方中转严禁篡改模型名。
 *   2. 角色尚未凑成问答对的独立首句已完成开场白必须注入系统提示词，但拒绝态（`refusal`）、流式中或非根消息除外。
 *   3. `DirectorReply` 在规划与合成两阶段之间保留联网搜索块与引用列表，隐藏内部 `<call_character>` 指令，将总输入 Token 累加计费而将最后一次单次输入记为 `contextInputTokens`。
 */
class CharacterTurnPolicyTest {
    private val card = CharacterCard(id = "alice", name = "小雨", persona = "天气记录员")

    /**
     * 验证 1v1 角色对话配置仅在本地副本上关闭思考与搜索而不污染全局 `AppSettings`，且模型别名映射严格限定于官方 DeepSeek Origin。
     */
    @Test fun directChoiceIsLocalAndModelAliasesRespectTheConfiguredOrigin() {
        val defaults = AppSettings(apiProtocol = ApiProtocol.OPENAI, apiBaseUrl = "https://api.deepseek.com/v1",
            apiModel = "deepseek-reasoner", thinkingEnabled = true, searchEnabled = true)
        val direct = CharacterTurnPolicy.settings(defaults, true)
        assertTrue(defaults.searchEnabled && defaults.thinkingEnabled)
        assertSame(defaults, CharacterTurnPolicy.settings(defaults, false))
        assertFalse(direct.thinkingEnabled || direct.searchEnabled)
        assertEquals("deepseek-chat", direct.effectiveModel())
        assertEquals("deepseek-chat", CharacterTurnPolicy.synthesisModel(defaults))
        for (origin in listOf("https://api.deepseek.com.invalid", "https://api.deepseek.com:8443", "https://unit.invalid/api.deepseek.com")) {
            val relay = defaults.copy(apiBaseUrl = origin)
            assertEquals(defaults.apiModel, CharacterTurnPolicy.synthesisModel(relay))
            assertEquals("deepseek-chat", relay.copy(apiModel = "deepseek-chat").effectiveModel(true))
        }
    }

    /**
     * 验证角色开场白仅在真正首轮（尚无历史用户轮次）注入当前提问，且第 2 轮起由 `contextRounds` 一次性挂载到第 1 轮历史 user 上；
     * 用户首句、子分支、未完成或拒答消息不被误当开场白，也绝不每轮重复顶在最新提问上方（FL-30）。
     */
    @Test fun openingIsInjectedOnlyOnFirstTurnAndRidesFirstHistoricalRoundThereafter() {
        val greeting = ChatMessage(role = "assistant", content = "图书证放在窗台")
        val question = ChatMessage(id = "q1", role = "user", content = "图书证在哪里")
        val answer = ChatMessage(id = "a1", role = "assistant", content = "在窗台")
        assertEquals(0, ContextCompaction.contextRounds(listOf(greeting)).size)
        // 首轮 history 仅含根开场白：一次性注入当前提问
        assertEquals("【本会话中角色已经说过的开场白】\n图书证放在窗台\n\n天气",
            CharacterTurnPolicy.withOpening(listOf(greeting), "天气"))
        // 第 2 轮起已有历史用户轮次：不再注入最新提问
        assertEquals("天气", CharacterTurnPolicy.withOpening(listOf(greeting, question, answer), "天气"))
        assertEquals("天气", CharacterTurnPolicy.withOpening(listOf(greeting, question), "天气"))
        // 开场白只挂载到第 1 轮历史 user，后续轮次保持原样
        val visible = listOf(greeting, question, answer,
            ChatMessage(id = "q2", role = "user", content = "谢谢"), ChatMessage(id = "a2", role = "assistant", content = "不客气"))
        val rounds = ContextCompaction.contextRounds(visible)
        assertEquals(2, rounds.size)
        assertEquals("【本会话中角色已经说过的开场白】\n图书证放在窗台\n\n图书证在哪里", rounds[0].question.content)
        assertEquals("谢谢", rounds[1].question.content)
        // 上下文投影中开场白只出现一次（随第 1 轮历史），不会每轮重复
        val projected = ContextCompaction.projectContextItems(visible, null)
        val roundQuestions = projected.filterIsInstance<ProjectedContextItem.Round>().map { it.round.question.content }
        assertEquals(2, roundQuestions.size)
        assertEquals(rounds[0].question.content, roundQuestions[0])
        assertEquals(1, roundQuestions.count { it.contains("【本会话中角色已经说过的开场白】") })
        for (first in listOf(question, greeting.copy(parentId = "other"), greeting.copy(status = ReplyStatus.STREAMING),
            greeting.copy(stopReason = "refusal"))) {
            assertEquals("天气", CharacterTurnPolicy.withOpening(listOf(first), "天气"))
        }
    }

    /**
     * 验证纯日常长段倾诉（不含显式文体指令）不会误触文风让路，且行尾空格加列表项在流式分气泡时不会卡死在输入指示器后。
     */
    @Test fun casualLengthAndTrailingSpacesDoNotSwitchStyleOrHideTheNextBubble() {
        val service = CharacterCreationService
        assertFalse(service.hasExplicitStyleOrFormatOverride("", "讲讲我今天的事情。".repeat(32) + "（有一点紧张）"))
        assertTrue(service.hasExplicitStyleOrFormatOverride("", "这次用书信体"))
        val b = service.splitStreamingCharacterBubbles("看一下 \n- 记住这件事", true)
        assertFalse(b.showTypingIndicator)
        assertTrue(b.activeBubble.orEmpty().contains("记住这件事"))
    }

    /**
     * 验证 `CharacterTurnPolicy.actorHistory` 构建角色私有上下文时自动剔除其他角色、其他会话、失败调用以及已被 `CompactionSpan` 摘要覆盖的历史轮次。
     */
    @Test fun actorContextExcludesForeignFailedAndAlreadySummarizedCalls() {
        val turns = (1..5).flatMap {
            listOf(ChatMessage(id = "q$it", role = "user", content = "全局"),
                ChatMessage(id = "a$it", role = "assistant", content = "旁白"))
        }
        fun record(n: Int) = CharacterInvocationRecord(sessionId = "s", assistantMessageId = "a$n",
            characterId = card.id, characterName = card.name, status = CharacterCallStatus.DONE,
            characterReply = "答$n", promptToCharacter = "问$n")
        val records = (1..5).associate { "a$it" to listOf(record(it), record(it).copy(characterId = "bob"),
            record(it).copy(sessionId = "other"), record(it).copy(status = CharacterCallStatus.ERROR)) }
        val span = CompactionSpan(startMessageId = "q4", endMessageId = "a4", title = "标题", summary = "摘要",
            coveredRounds = 1, originalTokensEstimate = 30, summaryTokensEstimate = 10)
        val messages = CharacterTurnPolicy.actorHistory("s", card.id, turns, listOf(span), records)
        assertEquals(listOf("问3", "答3", "问5", "答5"), messages.map { it.content })
        assertTrue(CharacterTurnPolicy.actorHistory("z", card.id, turns, null, records).isEmpty())
    }

    /**
     * 验证 `DirectorReply` 从导演规划流式过渡到正文合成阶段时，隐藏 `<call_character>` 指令、对角色台词做 `&lt;` 转义、去重保留工具块与双阶段引用，并在未收到终态 `Meta` 前拒绝提前标记完成。
     */
    @Test fun citationsAndUsageRemainAcrossSynthesisButInternalDirectivesStayHidden() {
        val reply = DirectorReply(ChatMessage(role = "assistant"), null)
        val citation = TextCitation("https://unit.invalid/a")
        val other = TextCitation("https://unit.invalid/b")
        val search = ReplyBlock.WebSearchResult(toolUseId = "tool")
        reply.accept(StreamEvent.BlockStart(0, search))
        reply.accept(StreamEvent.PrependToolBlocks(listOf(search)))
        reply.accept(StreamEvent.BlockStart(1, ReplyBlock.Text(text = "清晨", citations = listOf(citation))))
        reply.accept(StreamEvent.TextDelta(1, "<call_char"))
        assertEquals("清晨", reply.snapshot().content)
        reply.accept(StreamEvent.TextDelta(1, """acter name="小雨"><prompt>气温</prompt></call_character>"""))
        reply.accept(StreamEvent.Meta("stop", "天气"))
        reply.accept(StreamEvent.Usage(200, 30))
        val plan = reply.finishPlan(listOf(card))
        assertEquals(1, plan.calls.size)
        assertTrue(plan.synthesisPrompt("q", listOf(card to "20 < 30")).contains("20 &lt; 30"))
        reply.beginSynthesis(plan, null)
        reply.accept(StreamEvent.CitationDelta(2, other))
        reply.accept(StreamEvent.TextDelta(2, "晴"))
        assertTrue(runCatching { reply.snapshot(done = true) }.isFailure)
        reply.accept(StreamEvent.Usage(250, 50))
        reply.accept(StreamEvent.Meta("end_turn"))
        val done = reply.snapshot(done = true)
        assertEquals("清晨\n\n晴", done.content)
        assertEquals("天气", reply.title)
        assertEquals(1, done.blocks.filterIsInstance<ReplyBlock.WebSearchResult>().size)
        assertEquals(listOf(citation, other), done.blocks.filterIsInstance<ReplyBlock.Text>().single().citations)
        assertEquals(450, done.usage?.inputTokens)
        assertEquals(250, done.usage?.contextInputTokens)
    }

    /**
     * 验证 `MemoryArrayReader` 在带方括号的说明文本后精准定位唯一合法 JSON 数组（拒绝双数组歧义、未闭合数组及超 32 层嵌套炸弹），且 `MemorySlotPolicy` 正确归并旧版槽位别名并防止子串误匹配。
     */
    @Test fun parseUnambiguousArrayAndResolveLegacyAliasesWithoutErasingText() {
        val old = CharacterMemoryEntry(id = "old", characterId = card.id, content = "旧的条目",
            slotKey = "关系阶段", updatedAt = 5)
        val current = old.copy(id = "cur", content = "当前关系信息", slotKey = "当前关系阶段", updatedAt = 10)
        val all = listOf(current, old)
        val records = """[{"slot_key":"关系阶段","content":"新的关系[合伙人]","keywords":["关系","伙伴"]}]"""
        val changes = CharacterCreationService.parseMemoryMutationsJson("根据[近期对话]整理如下：\n$records", card.id, all, "s")
        assertEquals(current.id, changes.single().id)
        assertTrue(MemorySlotPolicy.canApplyExtractedMemories(card.copy(memories = all), all, changes))
        assertNull(MemoryArrayReader.find("$records\n$records"))
        assertNull(MemoryArrayReader.find(records.dropLast(1)))
        assertNull(MemoryArrayReader.find("[".repeat(33) + records + "]".repeat(33)))
        val saved = MemorySlotPolicy.forSnapshot(all)
        assertEquals(setOf(current.content, old.content), saved.map { it.content }.toSet())
        assertEquals(current.id, saved.single { it.slotKey.isNotBlank() }.id)
        assertFalse(MemorySlotPolicy.matches("与小雨的关系", "与雨的关系"))
    }
}
