package com.rankchord.nuwa.nativeapp.model

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import org.junit.Assert.*
import org.junit.Test

class CharacterRetryTest {
    private val question = ChatMessage(id = "q", role = "user", content = "颜色")
    private val old = ChatMessage(id = "a", role = "assistant", content = "蓝色", usage = MessageTokenUsage(inputTokens = 123))
    private val original = ChatSession(messages = listOf(question, old)).normalizedTree()
    private val started = original.beginCharacterRetry(
        original.messages.last(), ChatMessage(role = "assistant", status = ReplyStatus.PENDING),
    )

    private fun answer(status: ReplyStatus, text: String = "半句", stop: String? = null) =
        started.copy(messages = listOf(started.messages.first(), started.messages.last().copy(
            status = status, content = text, stopReason = stop,
        )))

    @Test fun coldReadDuringRetryAndCheckpointRetainsOriginal() {
        for (snapshot in listOf(started, answer(ReplyStatus.STREAMING), answer(ReplyStatus.STOPPED))) {
            val disk = ChatDatabase.decodeSession(ChatDatabase.encodeSession(snapshot), strict = true)
            assertEquals(original.visibleMessages(), disk.visibleMessages())
            assertNull(disk.retryOriginal)
        }
    }

    @Test fun onlyCompletedNonemptyRetryReplacesOriginal() {
        for (interrupted in listOf(answer(ReplyStatus.STOPPED), answer(ReplyStatus.ERROR),
            answer(ReplyStatus.DONE, "  "), answer(ReplyStatus.DONE, stop = "refusal"),
            answer(ReplyStatus.DONE, stop = "max_tokens"), answer(ReplyStatus.DONE),
            answer(ReplyStatus.DONE, stop = "pause_turn"),
            answer(ReplyStatus.DONE, stop = "model_context_window_exceeded"))) {
            assertEquals(original, interrupted.resolveCharacterRetry())
        }
        val finished = answer(ReplyStatus.DONE, "红色", "end_turn")
        val template = finished.messages.last().copy(blocks = listOf(ReplyBlock.Text("固定模板", isTemplate = true)))
        assertEquals(original, finished.copy(messages = listOf(finished.messages.first(), template)).resolveCharacterRetry())
        val resolved = finished.resolveCharacterRetry()
        assertEquals(listOf("q", "a"), resolved.visibleMessages().map { it.id })
        assertEquals("红色", resolved.messages.last().content)
        assertEquals(2, resolved.messages.size)
        assertNull(resolved.retryOriginal)
    }
}
