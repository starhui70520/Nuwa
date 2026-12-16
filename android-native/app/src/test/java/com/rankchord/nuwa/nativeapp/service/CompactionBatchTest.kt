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

    @Test fun unavailableEndpointPausesTheQueueKeepingEveryUncoveredRange() = runBlocking {
        val errors = listOf(401, 402, 403, 408, 429, 500, 504).map { AiStreamException("test", it) } +
            listOf(AiStreamException("lost stream", gatewayStatus = 413), java.net.SocketException("lost"))
        for (error in errors) {
            var attempts = 0
            val paused = runner {
                attempts++
                throw error
            }
            paused.run()
            assertEquals(1, attempts)
            assertEquals(1, paused.failed)
            assertEquals(0, paused.accepted)
            assertEquals(targets.size - 1, paused.skipped)
            assertNull(pins[source.id]!!.compactions)
        }
    }

    @Test fun alreadyStartedSiblingsMayCommitButNoNewRangeStartsAfter504() = runBlocking {
        val busy = CompletableDeferred<Unit>()
        val unlock = CompletableDeferred<Unit>()
        var attempts = 0
        val partial = runner {
            val number = ++attempts
            when (number) {
                1 -> response()
                2 -> {
                    busy.await()
                    unlock.complete(Unit)
                    throw AiStreamException("gateway", 504)
                }
                else -> {
                    if (number == 4) busy.complete(Unit)
                    unlock.await()
                    response()
                }
            }
        }
        partial.run()
        assertTrue(partial.paused)
        assertEquals("HTTP 504", partial.lastError)
        assertEquals(4, attempts)
        assertEquals(1, partial.failed)
        assertEquals(3, partial.accepted)
        assertEquals(targets.size - 4, partial.skipped)
        val committed = pins[source.id]!!.compactions!!
        assertEquals(3, committed.size)
        val remaining = ContextCompaction.selectBatchCompactionTargets(visible, committed, false)
        val untouched = targets.filterIndexed { index, _ -> index == 1 || index >= 4 }
        assertEquals(untouched.flatMap { it.rounds }, remaining.flatMap { it.rounds })
    }

    @Test fun sizeFailureRequiresAPossibleInputChangeBeforeAnotherAttempt() = runBlocking {
        val single = targets.first().let { it.copy(rounds = it.rounds.take(1), endRoundIndex = 0) }
        var attempts = 0
        val rejected = runner(listOf(single)) {
            attempts++
            throw AiStreamException("context_length_exceeded", 422)
        }
        rejected.run()
        assertEquals(1, attempts)
        assertEquals(1, rejected.failed)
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

    @Test fun onlyDurableCompleteWorkMayTriggerFollowUpAndUncoveredFailuresBlockAutoRetry() = runBlocking {
        val gate = com.rankchord.nuwa.nativeapp.viewmodel.AutomaticSummaryGate()
        val batch = runner(targets.take(2)) {
            if (it.startRoundIndex == 0) response() else throw AiStreamException("busy", 429)
        }
        batch.run()
        assertFalse(batch.completeAndStored(true))
        gate.pause(source.id, "owner", checkNotNull(batch.firstRejectedReply))
        assertTrue(gate.blocked(source.id, "owner", targets))
        assertFalse(gate.blocked("other", "owner", targets))
        assertFalse(gate.blocked(source.id, "elsewhere", targets))
        assertFalse(gate.blocked(source.id, "owner", targets.take(1)))
        gate.committed(source.id, "owner", targets.take(1))
        assertTrue(gate.blocked(source.id, "owner", targets))
        // Manual continuation starts from the already committed snapshot.
        val resumed = checkNotNull(pins[source.id])
        val retry = CompactionBatch(resumed, resumed.visibleMessages(), targets.drop(1).take(1),
            CompactionSource.MANUAL, false, { pins[source.id] }, pins::update, {}, { _, _ -> }) { response() }
        retry.run()
        assertFalse(retry.completeAndStored(false))
        assertTrue(retry.completeAndStored(true))
        gate.committed(source.id, "owner", targets.drop(1).take(1))
        assertFalse(gate.blocked(source.id, "owner", targets))
        assertFalse(runner(emptyList()) { response() }.completeAndStored(true))
    }

    @Test fun noTerminalReasonStopsQueueButExplicitTruncationOnlyRejectsItsBlock() = runBlocking {
        val interrupted = runner { CompactionResponse().apply { accept(StreamEvent.TextDelta(0, "cut")) } }
        interrupted.run()
        assertTrue(interrupted.paused)
        assertEquals(1, interrupted.failed)
        assertEquals(targets.size - 1, interrupted.skipped)
        val truncated = runner(targets.take(2)) {
            if (it.startRoundIndex == 0) CompactionResponse().apply { accept(StreamEvent.Meta("length")) }
            else response()
        }
        truncated.run()
        assertFalse(truncated.paused)
        assertFalse(truncated.completeAndStored(true))
        assertEquals(1, truncated.accepted)
        assertEquals(1, truncated.failed)
    }

    @Test fun bothChildrenMustFitTheOriginalRejectedBodyEvenWithNewExcerpts() = runBlocking {
        val limits = mutableListOf<Long>()
        val batch = runner(targets.take(1)) {
            limits += it.byteLimitExclusive
            if (limits.size == 1) throw AiStreamException("size", 413, rejectedBytes = 5500)
            response()
        }
        batch.run()
        assertEquals(listOf(Long.MAX_VALUE, 5500L, 5500L), limits)
        assertTrue(batch.completeAndStored(true))
    }
}
