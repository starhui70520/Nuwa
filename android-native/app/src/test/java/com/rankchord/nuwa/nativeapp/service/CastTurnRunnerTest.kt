package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCallStatus
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException

class CastTurnRunnerTest {
    private val a = CharacterCard(id = "a", name = "Ada", persona = "A")
    private val b = CharacterCard(id = "b", name = "Bob", persona = "B")
    private var cast = listOf(a, b)
    private val plan = DirectorPlan("", cast.map { ParsedCharacterCall(it.name, "source", "question") to it.id }, 0)
    private val saved = mutableListOf<CharacterInvocationRecord>()
    private val published = mutableListOf<List<CharacterInvocationRecord>>()
    private var active = true
    private var now = 0L
    private val ok = CharacterDialogueOutcome("response", KnowledgeRetrievalResult(), 41L)

    private fun runner(
        write: (CharacterInvocationRecord) -> Unit = { saved.add(it) },
        speak: (CharacterCard, (String) -> Unit) -> CharacterDialogueOutcome,
    ) = CastTurnRunner(
        "s", "answer", currentCast = { cast }, checkTurn = { if (!active) throw CancellationException() },
        publish = { rows ->
            for (item in rows) if (item.status == CharacterCallStatus.DONE) assertTrue(item in saved)
            published.add(rows)
        },
        persist = { write(it) }, dialogue = { actor, _, delta -> speak(actor, delta) }, clock = { now },
    )

    @Test fun terminalComesAfterCommitAndPartialSnapshotsAreImmutable() = runBlocking {
        val result = runner { actor, delta ->
            delta("first")
            now += 5
            delta("hidden")
            now += 45
            delta("last")
            ok.copy(replyText = actor.name)
        }.run(plan)
        assertEquals(cast.map { it to it.name }, result)
        assertEquals(listOf("", "first", "last", "Ada"), published.take(4).map { it.first().characterReply })
        assertEquals(listOf(0, 1), saved.map { it.seqOrder })
        assertTrue(saved.all { it.sessionId == "s" && it.assistantMessageId == "answer" })
        assertEquals(saved, published.last())
    }

    @Test fun transportExceptionPreservesLatestPartialAndNeverExposesRawError() = runBlocking {
        val error = runCatching {
            runner { actor, delta ->
                if (actor == a) {
                    delta("first")
                    delta("last")
                    throw IOException("sensitive response body")
                }
                ok
            }.run(plan)
        }.exceptionOrNull()
        assertEquals(CastFailure.INCOMPLETE, (error as CastTurnException).reason)
        assertEquals("last", saved.first().characterReply)
        assertEquals(listOf(CharacterCallStatus.ERROR, CharacterCallStatus.DONE), saved.map { it.status })
        assertFalse(published.toString().contains("sensitive"))
    }

    @Test fun writeFailureNeverRetriesAsNetworkErrorAndStopsBeforeSecondActor() = runBlocking {
        var writes = 0
        var calls = 0
        val error = runCatching {
            runner(write = { writes++; throw IOException("private database path") }) { _, _ -> calls++; ok }.run(plan)
        }.exceptionOrNull()
        assertEquals(CastFailure.STORAGE, (error as CastTurnException).reason)
        assertEquals(1, writes)
        assertEquals(1, calls)
        assertEquals(CharacterCallStatus.ERROR, published.last().single().status)
        assertFalse(published.toString().contains("private"))
    }

    @Test fun actorReplacedWhileAwaitingResponseCannotWriteIntoReplacement() = runBlocking {
        val error = runCatching {
            runner { _, _ -> cast = listOf(a.copy(id = "another"), b); ok }.run(plan)
        }.exceptionOrNull()
        assertEquals(CastFailure.CHANGED, (error as CastTurnException).reason)
        assertTrue(saved.isEmpty())
    }

    @Test fun earlierActorRemovedDuringLastWriteProhibitsSynthesis() = runBlocking {
        val error = runCatching {
            runner(write = { saved.add(it); if (it.characterId == "b") cast = listOf(b) }) { _, _ -> ok }.run(plan)
        }.exceptionOrNull()
        assertEquals(CastFailure.CHANGED, (error as CastTurnException).reason)
        assertEquals(2, saved.size)
    }

    @Test fun staleGenerationAndExplicitCancellationNeverCreateFailedCalls() = runBlocking {
        val cancelled = runCatching { runner { _, _ -> throw CancellationException() }.run(plan) }.exceptionOrNull()
        assertTrue(cancelled is CancellationException)
        val late = runCatching { runner { _, partial -> active = false; partial("late"); ok }.run(plan) }.exceptionOrNull()
        assertTrue(late is CancellationException)
        assertTrue(saved.isEmpty())
        assertTrue(published.all { it.single().characterReply.isEmpty() })
    }

    @Test fun cancellationDuringCommitDoesNotPublishDoneOrStartNextActor() = runBlocking {
        val error = runCatching {
            runner(write = { saved.add(it); active = false }) { _, _ -> ok }.run(plan)
        }.exceptionOrNull()
        assertTrue(error is CancellationException)
        assertEquals(1, saved.size)
        assertEquals(1, published.size)
        assertEquals(CharacterCallStatus.STREAMING, published.single().single().status)
    }
}
