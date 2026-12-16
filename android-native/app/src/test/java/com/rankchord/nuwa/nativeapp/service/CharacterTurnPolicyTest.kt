package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import org.junit.Assert.*
import org.junit.Test

class CharacterTurnPolicyTest {
    private val card = CharacterCard(id = "alice", name = "小雨", persona = "天气记录员")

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

    @Test fun firstDisplayedAssistantLineIsVisibleEvenWhenThereAreNoPairedTurns() {
        val greeting = ChatMessage(role = "assistant", content = "图书证放在窗台")
        val question = ChatMessage(role = "user", content = "图书证在哪里")
        assertEquals(0, ContextCompaction.contextRounds(listOf(greeting)).size)
        assertEquals("【本会话中角色已经说过的开场白】\n图书证放在窗台\n\n天气",
            CharacterTurnPolicy.withOpening(listOf(greeting, question), "天气"))
        for (first in listOf(question, greeting.copy(parentId = "other"), greeting.copy(status = ReplyStatus.STREAMING),
            greeting.copy(stopReason = "refusal"))) {
            assertEquals("天气", CharacterTurnPolicy.withOpening(listOf(first), "天气"))
        }
    }

    @Test fun casualLengthAndTrailingSpacesDoNotSwitchStyleOrHideTheNextBubble() {
        val service = CharacterCreationService
        assertFalse(service.hasExplicitStyleOrFormatOverride("", "讲讲我今天的事情。".repeat(32) + "（有一点紧张）"))
        assertTrue(service.hasExplicitStyleOrFormatOverride("", "这次用书信体"))
        val b = service.splitStreamingCharacterBubbles("看一下 \n- 记住这件事", true)
        assertFalse(b.showTypingIndicator)
        assertTrue(b.activeBubble.orEmpty().contains("记住这件事"))
    }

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

    @Test fun parseUnambiguousArrayAndResolveLegacyAliasesWithoutErasingText() {
        val old = CharacterMemoryEntry(id = "old", characterId = card.id, content = "旧的条目",
            slotKey = "关系阶段", updatedAt = 5)
        val current = old.copy(id = "cur", content = "当前关系信息", slotKey = "当前关系阶段", updatedAt = 10)
        val all = listOf(current, old)
        val records = """[{"slot_key":"关系阶段","content":"新的关系[合伙人]","keywords":["关系","伙伴"]}]"""
        val changes = CharacterCreationService.parseMemoryMutationsJson("根据[近期对话]整理如下：\n$records", card.id, all, "s")
        assertEquals(current.id, changes.single().id)
        assertTrue(CharacterCreationService.canApplyExtractedMemories(card.copy(memories = all), all, changes))
        assertNull(MemoryArrayReader.find("$records\n$records"))
        assertNull(MemoryArrayReader.find(records.dropLast(1)))
        assertNull(MemoryArrayReader.find("[".repeat(33) + records + "]".repeat(33)))
        val saved = MemorySlotPolicy.forSnapshot(all)
        assertEquals(setOf(current.content, old.content), saved.map { it.content }.toSet())
        assertEquals(current.id, saved.single { it.slotKey.isNotBlank() }.id)
        assertFalse(MemorySlotPolicy.matches("与小雨的关系", "与雨的关系"))
    }
}
