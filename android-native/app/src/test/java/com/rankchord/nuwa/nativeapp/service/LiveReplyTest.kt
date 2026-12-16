package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveReplyTest {
    private val initial = ChatMessage(
        id = "draft", parentId = "question", role = "assistant", status = ReplyStatus.STREAMING,
    )

    @Test fun lateToolsDoNotRedirectCitationsDeltasOrMutateEarlierCheckpoints() {
        var time = 100L
        val stream = LiveReply(initial, null, clock = { time })
        stream.accept(StreamEvent.ThinkingDelta(5, "plan"))
        stream.accept(StreamEvent.BlockStart(2, ReplyBlock.Text(id = "text", text = "a")))
        stream.accept(StreamEvent.TextDelta(2, "b"))
        val checkpoint = stream.snapshot()
        val result = ReplyBlock.WebSearchResult(toolUseId = "search")
        stream.accept(StreamEvent.PrependToolBlocks(listOf(result)))
        val citation = TextCitation("https://unit.invalid/document")
        repeat(2) { stream.accept(StreamEvent.CitationDelta(2, citation)) }
        stream.accept(StreamEvent.SignatureDelta(5, "sig"))
        stream.accept(StreamEvent.ThinkingDelta(5, " more"))
        stream.accept(StreamEvent.TextDelta(2, "c"))
        time += 1500L
        stream.accept(StreamEvent.BlockStop(5))
        time += 500L
        stream.accept(StreamEvent.BlockStop(5))
        stream.accept(StreamEvent.BlockStart(9, ReplyBlock.Text(text = "d")))
        val final = stream.complete()
        assertEquals("ab", checkpoint.content)
        assertEquals("plan", checkpoint.reasoning)
        assertTrue((checkpoint.blocks[1] as ReplyBlock.Text).citations.isEmpty())
        assertEquals(2, checkpoint.blocks.size)
        assertEquals("abcd", final.content)
        assertEquals("plan more", final.reasoning)
        assertEquals(1.5, final.thinkingSeconds!!, 0.00001)
        assertEquals(result, final.blocks[1])
        assertEquals("sig", (final.blocks.first() as ReplyBlock.Thinking).signature)
        assertEquals(listOf(citation), (final.blocks[2] as ReplyBlock.Text).citations)
        assertEquals(initial.parentId, final.parentId)
        assertEquals(initial.id, final.id)
        assertEquals(ReplyStatus.DONE, final.status)
    }

    @Test fun legacyContinuationKeepsUnblockedPrefixAndRequiresNewText() {
        val previous = MessageTokenUsage(inputTokens = 70, outputTokens = 50)
        val stream = LiveReply(initial.copy(content = "old", reasoning = "prior"), ChatSession(compactionsUpdatedAt = 12), previous)
        stream.accept(StreamEvent.Usage(11, null, 5))
        assertTrue(runCatching { stream.complete(continuing = true) }.exceptionOrNull() is AiStreamException)
        stream.accept(StreamEvent.ThinkingDelta(0, "new thought"))
        stream.accept(StreamEvent.TextDelta(1, " answer"))
        repeat(2) { stream.accept(StreamEvent.Usage(null, 2)) }
        stream.accept(StreamEvent.Meta(title = " name ", stopReason = "end_turn"))
        stream.accept(StreamEvent.DisablePrefix)
        val reply = stream.complete(continuing = true)
        assertEquals("name", stream.title)
        assertEquals("old answer", reply.content)
        assertEquals("prior\nnew thought", reply.reasoning)
        assertFalse(reply.prefixEnabled)
        assertEquals(81, reply.usage?.inputTokens)
        assertEquals(11, reply.usage?.contextInputTokens)
        assertEquals(52, reply.usage?.outputTokens)
        assertEquals(5, reply.usage?.cachedInputTokens)
        assertEquals(12L, reply.usage?.contextVersion)
    }

    @Test fun rejectedReplyHidesPartialTextAndThinkingButPreservesTemplate() {
        val template = ReplyBlock.Text(text = "system notice", isTemplate = true)
        val stream = LiveReply(initial.copy(blocks = listOf(template)), null)
        stream.accept(StreamEvent.TextDelta(2, "partial"))
        stream.accept(StreamEvent.ThinkingDelta(3, "thought"))
        stream.accept(StreamEvent.Meta(stopReason = "refusal"))
        val final = stream.complete()
        assertTrue(final.reasoning.isEmpty())
        assertFalse(final.fullTextContent.contains("partial"))
        assertEquals(template, final.blocks.first())
        assertNull(final.thinkingSeconds)
        assertFalse(final.canContinueReply)
    }

    @Test fun cancellationFenceHoldsEvenWhenATrailingPublishWasScheduled() = runBlocking {
        var current = true
        val reply = LiveReply(initial, null)
        val published = mutableListOf<String>()
        LiveReplyDelivery(reply, false, { current }, { published += it.content }, { error("checkpoint") }, { 0L })
            .collect { consume ->
                consume(StreamEvent.TextDelta(1, "a"))
                consume(StreamEvent.TextDelta(1, "b"))
                current = false
                delay(70L)
                consume(StreamEvent.TextDelta(1, "stale"))
            }
        assertEquals(listOf("a"), published)
        assertEquals("ab", reply.snapshot().content)
    }

    @Test fun checkpointIsImmutableAfterNewDeltaAndAnInterruptedStreamKeepsPartialOutput() = runBlocking {
        var time = 0L
        val checkpoints = mutableListOf<ChatMessage>()
        val reply = LiveReply(initial, null)
        val delivery = LiveReplyDelivery(reply, true, { true }, {}, { checkpoints.add(it) }, { time })
        val failure = runCatching {
            delivery.collect<Unit> { consume ->
                consume(StreamEvent.Meta(title = "intro"))
                time += 1501L
                consume(StreamEvent.TextDelta(1, "x".repeat(600)))
                consume(StreamEvent.TextDelta(1, "last"))
                throw AiStreamException("interrupted")
            }
        }.exceptionOrNull()
        assertTrue(failure is AiStreamException)
        assertEquals(600, checkpoints.single().content.length)
        assertTrue(reply.snapshot().content.endsWith("last"))
        assertTrue(reply.received)
    }
}
