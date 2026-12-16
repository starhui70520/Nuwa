package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import org.junit.Assert.*
import org.junit.Test

class GeneratedTurnGuardTest {
    private val call = """<call_character name="青"><prompt>出发</prompt></call_character>"""

    @Test fun templateTruncatedAndMixedStopsCannotDriveDependentRequests() {
        for (reason in listOf(null, "max_tokens", "refusal", "tool_use", "pause_turn", "unknown")) {
            val guard = GeneratedTurnGuard()
            if (reason != null) {
                guard.accept(StreamEvent.Meta(reason))
                guard.accept(StreamEvent.Meta("end_turn"))
            }
            assertTrue(runCatching { guard.requireComplete(call) }.isFailure)
        }
        val guard = GeneratedTurnGuard()
        guard.accept(StreamEvent.BlockStart(0, ReplyBlock.Text("正文", isTemplate = true)))
        guard.accept(StreamEvent.Meta("end_turn"))
        assertTrue(runCatching { guard.requireComplete("正文") }.isFailure)
    }

    @Test fun explicitAnthropicCompletionIsRequiredAndNeverOverwritesAnEarlierStop() {
        val client = AiStreamClient()
        fun reasons(sse: String): List<String?> {
            val events = mutableListOf<StreamEvent>()
            client.parseAnthropicSse((sse + "data: [DONE]\n\n").byteInputStream(), false) { events += it }
            return events.filterIsInstance<StreamEvent.Meta>().map { it.stopReason }
        }
        assertEquals(listOf("end_turn"), reasons(""))
        val paused = """data: {"type":"message_delta","delta":{"stop_reason":"pause_turn"}}""" + "\n\n"
        assertEquals(listOf("pause_turn"), reasons(paused))
    }

    @Test fun callTagBeforeStreamFailureCannotBeExecuted() {
        val body = """data: {"choices":[{"delta":{"content":"<call_character name=\"青\"><prompt>出发</prompt></call_character>"}}]}""" + "\n\n"
        val failure = """data: {"error":{"message":"interrupted"}}""" + "\n\n"
        fun executionCount(sse: String): Int {
            val guard = GeneratedTurnGuard()
            val raw = StringBuilder()
            var requests = 0
            runCatching {
                AiStreamClient().parseOpenAISse(sse.byteInputStream()) { event ->
                    guard.accept(event)
                    if (event is StreamEvent.TextDelta) raw.append(event.text)
                    if (event is StreamEvent.BlockStart && event.block is ReplyBlock.Text) raw.append(event.block.text)
                }
                guard.requireComplete(raw)
                requests += CharacterCreationService.validatedDirectorCalls(raw.toString()).second.size
            }
            return requests
        }
        assertEquals(0, executionCount(body + failure + "data: [DONE]\n\n"))
        assertEquals(0, executionCount(body))
        assertEquals(1, executionCount(body + "data: [DONE]\n\n"))
    }

    @Test fun ambiguousCastAndInvalidPlanDoNotInvokeAnArbitraryCharacter() {
        val actor = CharacterCard(id = "a", name = "青", persona = "设定", aliases = listOf("小青"))
        val cast = listOf(actor, actor.copy(id = "b", name = "青峰"))
        assertNull(CharacterCreationService.matchCharacterInCast("小青", cast))
        assertNull(CharacterCreationService.matchCharacterInCast("青云", cast))
        assertEquals(actor, CharacterCreationService.matchCharacterInCast("青", cast))
        for (raw in listOf(call + "<call_character", call + "</call_character>", call.repeat(3) + "<call_character",
            call.replace("出发", ""), call.replace("青", ""))) {
            assertTrue(runCatching { CharacterCreationService.validatedDirectorCalls(raw) }.isFailure)
        }
        assertEquals(2, CharacterCreationService.validatedDirectorCalls(call + call).second.size)
        val plan = DirectorPlan.parse(call.repeat(4), cast)
        assertEquals(3, plan.calls.size)
        assertEquals(1, plan.omitted)
        assertTrue(runCatching { DirectorPlan.parse(call.repeat(3) + call.replace("青", "未入组"), cast) }.isFailure)
        val other = actor.copy(name = "O'Connor")
        assertEquals(other.id, DirectorPlan.parse(call.replace("青", other.name), listOf(other)).calls.single().second)
    }

    @Test fun memoryOnlyConsumesPairedCompletedAnswers() {
        fun turn(key: String, status: ReplyStatus = ReplyStatus.DONE, reason: String? = null) = listOf(
            ChatMessage(role = "user", content = "问$key"),
            ChatMessage(role = "assistant", content = "答$key", status = status, stopReason = reason),
        )
        val messages = listOf(ChatMessage(role = "assistant", content = "开场")) +
            turn("a") + turn("b", ReplyStatus.ERROR) + turn("c", ReplyStatus.STOPPED) +
            turn("d", reason = "refusal") + turn("e", reason = "max_tokens") + turn("f", reason = "end_turn") +
            ChatMessage(role = "user", content = "孤立")
        assertEquals(listOf("问a", "答a", "问f", "答f"), GeneratedTurnGuard.dialogue(messages).map { it.content })
    }
}
