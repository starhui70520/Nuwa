package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import com.rankchord.nuwa.nativeapp.viewmodel.BackgroundSessions
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

class CompactionBatchTest {
    private val source = ChatSession(id = "first", messages = (1..242).flatMap { n ->
        listOf(ChatMessage(role = "user", content = "问题 $n"),
            ChatMessage(role = "assistant", content = "甲".repeat(320)))
    }).normalizedTree()
    private val visible = source.visibleMessages()
    private val targets = ContextCompaction.selectBatchCompactionTargets(visible, null, false)
    private val pins = BackgroundSessions()
    private val release = pins.pin(source)
    private fun response(text: String = "summary") = CompactionResponse().apply {
        accept(StreamEvent.TextDelta(0, text))
        accept(StreamEvent.Meta(stopReason = "end_turn"))
    }
    private fun runner(
        work: List<CompactionTarget> = targets,
        generate: suspend (CompactionTarget) -> CompactionResponse,
    ) = CompactionBatch(source, visible, work, CompactionSource.MANUAL, false,
        { pins[source.id] }, pins::update, {}, { _, _ -> }, generate)

    @Test fun navigationDuringGenerationKeepsAllSummariesForTheSourceOnly() = runBlocking {
        val other = ChatSession(id = "second")
        val unpin = pins.pin(other)
        var inFlight = 0
        var peak = 0
        val batch = runner { target ->
            if (target.startRoundIndex > 0) assertTrue(target.previousSummaries.isNotEmpty())
            inFlight++
            peak = maxOf(peak, inFlight)
            yield()
            inFlight--
            response()
        }
        batch.run()
        assertEquals(3, peak)
        assertEquals(targets.size, batch.accepted)
        assertEquals(batch.total, pins[source.id]!!.compactions!!.size)
        assertNull(pins[other.id]!!.compactions)
        release()
        unpin()
    }

    @Test fun deletionOrConcurrentChangeStopsBeforePayingForMoreSegments() = runBlocking {
        repeat(2) { scenario ->
            val unpin = pins.pin(source)
            var calls = 0
            val batch = runner {
                calls++
                if (scenario == 0) pins.forget(source.id)
                else pins.update(source.copy(messages = emptyList()))
                response()
            }
            batch.run()
            assertEquals(1, calls)
            assertEquals(0, batch.accepted)
            assertEquals(targets.size - 1, batch.skipped)
            unpin()
        }
    }

    @Test fun anExpiredCredentialHaltsButAmbiguousTimeoutLeavesOnlyItsOwnRangeOpen() = runBlocking {
        val denied = runner { throw AiStreamException("test", 401) }
        denied.run()
        assertEquals(1, denied.failed)
        assertEquals(0, denied.accepted)
        var timeouts = 0
        val partial = runner {
            if (it == targets.first()) {
                timeouts++
                throw AiStreamException("test", 504)
            }
            response()
        }
        partial.run()
        assertEquals(1, timeouts)
        assertEquals(1, partial.failed)
        assertEquals(0, partial.skipped)
        assertEquals(targets.size - 1, partial.accepted)
        val remaining = ContextCompaction.selectBatchCompactionTargets(visible, pins[source.id]!!.compactions, false)
        assertEquals(listOf(targets.first().rounds), remaining.map { it.rounds })
    }

    @Test fun splitRetainsCommitFromLeftAndEarlierAnchor() = runBlocking {
        var checked = false
        val batch = runner(targets.take(2)) { target ->
            if (target.rounds == targets[1].rounds) throw AiStreamException("size", 413)
            if (target.startRoundIndex > targets[1].startRoundIndex) {
                checked = true
                assertEquals(2, target.previousSummaries.size)
            }
            response()
        }
        batch.run()
        assertTrue(checked)
        assertEquals(3, batch.total)
        assertEquals(3, batch.accepted)
    }

    @Test fun cancellingWorkersPreservesExactlyTheAcknowledgedRange() = runBlocking {
        val second = CompletableDeferred<Unit>()
        val batch = runner {
            if (it == targets.first()) response() else {
                second.complete(Unit)
                awaitCancellation()
            }
        }
        val job = launch { batch.run() }
        second.await()
        job.cancelAndJoin()
        val resumed = pins[source.id]!!
        assertEquals(1, resumed.compactions!!.size)
        assertEquals(targets.drop(1).map { it.rounds },
            ContextCompaction.selectBatchCompactionTargets(visible, resumed.compactions, false).map { it.rounds })
    }
}
