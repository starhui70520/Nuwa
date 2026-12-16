package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class DirectorTransportTest {
    private val client = AiStreamClient()
    private val params = StreamChatParams(
        protocol = ApiProtocol.OPENAI, baseUrl = "https://unit.invalid/v1", secret = "fixture",
        useAccount = false, model = "planning", systemPrompt = "", history = emptyList(), compactions = null,
        question = ChatMessage(role = "user", content = "planning question"),
    )

    private fun rejected(kind: AiFailureKind): Nothing = throw AiStreamException("fixture", kind = kind)

    @Test fun synthesisNegotiatesOnceWithoutRepeatingPlanningOrActorWork() = runBlocking {
        val sent = mutableListOf<Pair<String, Boolean>>()
        var persisted = 0
        var actors = 0
        val pipe = TurnTransport(client, params, { _, _, _ -> error("unexpected") }, { persisted++ }, {}) { p ->
            flow {
                sent += p.model to p.omitExtendedFor1M
                if (p.model == "synthesis" && !p.omitExtendedFor1M) rejected(AiFailureKind.Input32kLimit)
                emit(StreamEvent.TextDelta(0, "ok"))
            }
        }
        pipe.collect(params) { actors++ }
        pipe.collect(params.copy(model = "synthesis")) {}
        assertEquals(1, actors)
        assertEquals(1, persisted)
        assertEquals(listOf("planning" to false, "synthesis" to false, "synthesis" to true), sent)
    }

    @Test fun noRetryAfterOutputOrForAmbiguousGatewayFailures() = runBlocking {
        for (event in listOf(null, StreamEvent.Usage(10, null), StreamEvent.DisablePrefix,
            StreamEvent.Meta(title = "started"), StreamEvent.TextDelta(0, "a"),
            StreamEvent.CitationDelta(0, com.rankchord.nuwa.nativeapp.model.TextCitation("https://unit.invalid")))) {
            var sent = 0
            val pipe = TurnTransport(client, params, { _, _, _ -> null }, {}, {}) {
                flow {
                    sent++
                    if (event != null) {
                        emit(event)
                        rejected(AiFailureKind.Input32kLimit)
                    }
                    throw AiStreamException("timeout", 504)
                }
            }
            val failure = runCatching { pipe.collect(params) {} }.exceptionOrNull()
            assertTrue(failure is AiStreamException)
            assertEquals(1, sent)
        }
    }

    @Test fun expirationPreservesDynamicPromptAndNewFileIdAcrossStages() = runBlocking {
        val scope = AiStreamClient.providerScope(params.protocol, params.baseUrl, params.secret, false)
        val file = FileAttachment(serverId = "old", serverIdScope = scope, name = "f.txt", size = 12L,
            isImage = false, mimeType = "text/plain")
        val initial = params.copy(question = params.question.copy(files = listOf(file)))
        val seen = mutableListOf<Pair<String, String?>>()
        val pipe = TurnTransport(client, initial, { requestedScope, expired, attempt ->
            assertEquals(scope, requestedScope)
            assertEquals(setOf(file), expired)
            assertEquals(1, attempt)
            emptyList<ChatMessage>() to initial.question.copy(content = "original", files = listOf(file.copy(serverId = "new")))
        }, {}, {}) { p ->
            flow {
                val sent = p.question.files.single()
                seen += p.question.content to sent.serverId
                if (sent.serverId == "old") {
                    p.onAttachmentsBuilt?.invoke(RequestAttachments(
                        mapOf((1 to 0) to RequestAttachments.Part(sent, current = true, reference = true)), 0, 0,
                    ))
                    rejected(AiFailureKind.InvalidatedFiles(setOf("old")))
                }
                emit(StreamEvent.TextDelta(0, "ok"))
            }
        }
        pipe.collect(initial) {}
        pipe.collect(initial.copy(question = initial.question.copy(content = "synthesis"))) {}
        assertEquals(listOf("planning question" to "old", "planning question" to "new", "synthesis" to "new"), seen)
        assertTrue(runCatching { pipe.collect(initial.copy(secret = "other")) {} }.isFailure)
        assertEquals(3, seen.size)
    }

    @Test fun onlyTheIdentifiedHistoricalImageCanBeOmitted() = runBlocking {
        val photo = FileAttachment(name = "img.jpg", size = 123L, isImage = true, mimeType = "image/jpeg")
        val parts = RequestAttachments(mapOf(
            (5 to 1) to RequestAttachments.Part(photo, false, false),
            (8 to 1) to RequestAttachments.Part(photo.copy(id = "now"), true, false),
        ), 0, 0)
        val state = RequestFallbacks(client, false)
        suspend fun advance(failure: AiFailureKind) = state.advance(failure, false, params.baseUrl, params.model,
            "scope", parts, { _, _ -> false }, {}, {})
        assertFalse(advance(AiFailureKind.UnsupportedImage(8, 1)))
        assertFalse(advance(AiFailureKind.UnsupportedImage(5, 2)))
        assertTrue(advance(AiFailureKind.UnsupportedImage(5, 1)))
        assertFalse(advance(AiFailureKind.UnsupportedImage(5, 1)))
        assertEquals(setOf(photo.id), state.applyTo(params).rejectedImageIds)
        assertTrue(advance(AiFailureKind.TooManyImages(2)))
        assertFalse(advance(AiFailureKind.TooManyImages(2)))
        assertEquals(2, state.applyTo(params).imageCap)
    }
}
