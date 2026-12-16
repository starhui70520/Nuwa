package com.rankchord.nuwa.nativeapp.service

import java.io.ByteArrayInputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.*
import org.junit.Test

class CharacterImportTaskTest {
    private val received = mutableListOf<CharacterCardImportOutcome>()
    private val released = mutableListOf<String>()
    private val draft = ImportedCharacterDraft(
        "reader", persona = "test", sourceKind = ImportedCharacterSourceKind.AI_VISION,
    )
    private var sends = 0
    private var active = true

    private fun task(
        host: String? = "fixture.invalid",
        bytes: ByteArray = byteArrayOf(1),
        save: (ByteArray) -> String = { "portrait" },
        recognize: suspend (ByteArray) -> ImportedCharacterDraft? = {
            sends++
            assertArrayEquals(byteArrayOf(3), it)
            draft
        },
    ) = CharacterImportTask(
        open = { ByteArrayInputStream(bytes) }, save = save,
        discard = { released.addAll(it) }, prepareImage = { byteArrayOf(3) },
        visionHost = host, recognize = recognize, current = { active }, consentTimeoutMs = 400,
    )

    private fun answer(allow: Boolean): (CharacterCardImportOutcome) -> Unit = { event ->
        received += event
        if (event is CharacterCardImportOutcome.AskVision) {
            assertEquals("fixture.invalid", event.host)
            event.decide(allow)
            event.decide(!allow)
        }
    }

    @Test fun localMetadataWorksWithoutALoginOrAnUpload() = runBlocking {
        val json = """{"name":"local","description":"demo"}"""
        task(null, json.toByteArray()).run({}, answer(false))
        assertEquals("local", (received.single() as CharacterCardImportOutcome.Success).draft.name)
        assertEquals(0, sends)
    }

    @Test fun missingAccountAndDenialNeverSend() = runBlocking {
        task(null).run({}, answer(true))
        assertTrue(received.single() is CharacterCardImportOutcome.Failure)
        received.clear()
        task().run({}, answer(false))
        assertEquals(2, received.size)
        assertTrue(received.last() is CharacterCardImportOutcome.Failure)
        assertEquals(0, sends)
    }

    @Test fun expiredPromptCannotGrantLatePermission() = runBlocking {
        task().run({}) { received += it }
        val dialog = received.first() as CharacterCardImportOutcome.AskVision
        dialog.decide(true)
        assertTrue(received.last() is CharacterCardImportOutcome.Failure)
        assertEquals(0, sends)
    }

    @Test fun accountChangedDuringConsentCannotAuthorizeReplacement() = runBlocking {
        try {
            task().run({}) {
                active = false
                answer(true)(it)
            }
            fail()
        } catch (_: CancellationException) {
            assertEquals(0, sends)
            assertEquals(1, received.size)
        }
    }

    @Test fun confirmedImageIsOnlyAnOptionalCandidateAndSentOnce() = runBlocking {
        task().run({}, answer(true))
        val result = received.last() as CharacterCardImportOutcome.Success
        assertEquals(1, sends)
        assertNull(result.savedAvatarPath)
        assertEquals("portrait", result.candidateAvatarPath)
        assertTrue(released.isEmpty())
    }

    @Test fun losingTheEditorAfterFileCreationDiscardsTheFileAndBlocksDelivery() = runBlocking {
        try {
            task(save = { active = false; "unowned" }).run({}, answer(true))
            fail()
        } catch (_: CancellationException) {
            assertEquals(1, received.size)
            assertEquals(listOf("unowned"), released)
        }
    }

    @Test fun cancellationDuringBlockingWriteDoesNotLeaveAnUntrackedFile() = runBlocking {
        val writing = CompletableDeferred<Unit>()
        val done = CompletableDeferred<Unit>()
        val job = launch {
            deliverPortrait(
                save = { "pending" }, discard = { released.addAll(it) },
                prepare = { save ->
                    withContext(NonCancellable) {
                        writing.complete(Unit)
                        done.await()
                        save(byteArrayOf(1))
                    }
                },
                deliver = { fail("late delivery") },
            )
        }
        writing.await()
        job.cancel()
        done.complete(Unit)
        job.cancelAndJoin()
        assertEquals(listOf("pending"), released)
    }
}
