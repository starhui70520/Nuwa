package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.service.ImageHit
import com.rankchord.nuwa.nativeapp.service.ImageMemoryPlan
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class ImageMemoryRetryTest {
    @Test fun smallerProviderCapKeepsCurrentFileAndTheRequestedEarlyPhoto() = runBlocking {
        val old = FileAttachment(id = "old", name = "a.png", size = 42, isImage = true, mimeType = "image/png")
        val next = old.copy(id = "recent")
        val now = old.copy(id = "current")
        val target = RequestAttachments.HistoryImage("u1", false, 0, old.id)
        val incidental = RequestAttachments.HistoryImage("u15", false, 0, next.id)
        val sent = RequestAttachments(mapOf(
            (1 to 0) to RequestAttachments.Part(old, false, false, target),
            (2 to 0) to RequestAttachments.Part(next, false, false, incidental),
            (3 to 0) to RequestAttachments.Part(now, true, false),
        ), 0, 0)
        val params = StreamChatParams(
            protocol = ApiProtocol.OPENAI, baseUrl = "https://unit.invalid/v1", secret = "fixture",
            useAccount = false, model = "test", systemPrompt = "", history = emptyList(), compactions = null,
            question = ChatMessage(role = "user", files = listOf(now)),
            imageMemory = ImageMemoryPlan(
                listOf(ImageHit("u1", old, 1, "", false, "first", "ok")), emptySet(), false, false,
            ),
        )
        val fallback = RequestFallbacks(AiStreamClient(), false)
        assertTrue(fallback.advance(AiFailureKind.TooManyImages(2), false, params.baseUrl, params.model,
            "scope", sent, { _, _ -> false }, {}, {}))
        val retry = fallback.applyTo(params)
        assertEquals(setOf(target), retry.allowedHistoryImages)
        assertEquals(listOf(now), retry.question.files)
        assertEquals(2, retry.imageCap)
        val rejected = RequestAttachments(mapOf(
            (1 to 0) to RequestAttachments.Part(old, false, false, target),
            (3 to 0) to RequestAttachments.Part(now, true, false),
        ), 0, 0)
        assertTrue(fallback.advance(AiFailureKind.UnsupportedImage(1, 0), false, params.baseUrl, params.model,
            "scope", rejected, { _, _ -> false }, {}, {}))
        assertTrue(fallback.applyTo(params).allowedHistoryImages!!.isEmpty())
    }
}
