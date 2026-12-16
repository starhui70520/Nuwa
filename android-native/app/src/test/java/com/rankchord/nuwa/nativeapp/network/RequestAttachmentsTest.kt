package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ProjectedContextItem
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.net.SocketException
import java.util.concurrent.atomic.AtomicInteger

/** Intercept the real serializer, and never create a socket. */
class RequestAttachmentsTest {
    private val base = "https://offline.invalid/v1"
    private val token = "synthetic"
    private fun scope(protocol: ApiProtocol = ApiProtocol.OPENAI) =
        AiStreamClient.providerScope(protocol, base, token, false)
    private fun file(id: String, image: Boolean = true, protocol: ApiProtocol = ApiProtocol.OPENAI) =
        FileAttachment(id, "file-$id", scope(protocol), if (image) "same.jpg" else "same.pdf", 512,
            image, if (image) "image/jpeg" else "application/pdf")

    private fun params(protocol: ApiProtocol = ApiProtocol.OPENAI, files: List<FileAttachment> = emptyList()) =
        StreamChatParams(protocol, base, token, false, "offline", "fixed", emptyList(), null,
            ChatMessage(role = "user", content = "本轮", files = files),
            openAIFileStyleOverride = OpenAIFileStyle.DEEPSEEK_FLAT)

    private fun client(interceptor: Interceptor): AiStreamClient = AiStreamClient(null) {
        OkHttpClient.Builder().addInterceptor(interceptor).build()
    }

    @Test fun streamClientIsCreatedOnceOnFirstCollection() = runBlocking {
        val builds = AtomicInteger()
        val calls = AtomicInteger()
        val api = AiStreamClient(null) {
            builds.incrementAndGet()
            OkHttpClient.Builder().addInterceptor {
                calls.incrementAndGet()
                throw IllegalStateException("offline")
            }.build()
        }
        val stream = api.streamChat(params())
        assertEquals(0, builds.get())
        val collectors = List(2) {
            launch {
                val failure = runCatching { stream.collect() }.exceptionOrNull()
                assertEquals("offline", failure?.message)
            }
        }
        collectors.forEach { it.join() }
        assertEquals(1, builds.get())
        assertEquals(2, calls.get())
    }

    private data class Capture(val body: JSONObject?, val trace: RequestAttachments?, val error: Throwable?)
    private fun capture(p: StreamChatParams): Capture {
        var body: JSONObject? = null
        var trace: RequestAttachments? = null
        val offline = client { chain ->
            val sink = Buffer()
            chain.request().body!!.writeTo(sink)
            body = JSONObject(sink.readUtf8())
            throw IllegalStateException("captured")
        }
        val result = runCatching {
            runBlocking { offline.streamChat(p.copy(onAttachmentsBuilt = { trace = it })).collect() }
        }
        return Capture(body, trace, result.exceptionOrNull())
    }

    @Test fun incompleteCurrentTurnNeverReachesTransport() {
        for (protocol in ApiProtocol.entries) {
            val a = file("a", protocol = protocol)
            val b = file("b", protocol = protocol)
            for (p in listOf(
                params(protocol, listOf(a, b.copy(serverId = null))),
                params(protocol, listOf(a, b.copy(serverIdScope = "other"))),
                params(protocol, listOf(a, b)).copy(imageCap = 1),
                params(protocol, listOf(a.copy(serverIdScope = null))),
            )) {
                val result = capture(p)
                assertNull(result.body)
                assertNull(result.trace)
                assertEquals(AiFailureKind.MissingCurrentAttachments, (result.error as? AiStreamException)?.kind)
            }
        }
        assertNull(capture(params(files = listOf(file("pdf", false))).copy(openAIForceInlineFallback = true)).body)
        assertFalse(AiStreamClient.isServerIdUsable("file", null, "openai:https://deepseek.com.invalid:123", true))
        assertTrue(AiStreamClient.isServerIdUsable("file", null, "dsh:https://api.deepseek.com:123", false))
    }

    @Test fun repeatedCurrentFilesMustEachBePresentBeforePublishingTheTrace() {
        val document = file("repeated", image = false)
        val published = mutableListOf<RequestAttachments>()
        val request = params(files = listOf(document, document)).copy(onAttachmentsBuilt = { published.add(it) })
        val incomplete = request.attachmentTrace()
        incomplete.inlineText(document, current = true)
        val error = assertThrows(AiStreamException::class.java) { incomplete.finish(JSONArray()) }
        assertEquals(AiFailureKind.MissingCurrentAttachments, error.kind)
        assertTrue(published.isEmpty())

        val complete = request.attachmentTrace()
        complete.inlineText(document, current = true)
        val part = complete.bind(JSONObject(), document, current = true, reference = true)
        val messages = JSONArray().put(JSONObject().put("content", JSONArray().put(part)))
        val trace = complete.finish(messages)
        assertSame(trace, published.single())
        assertEquals(1, trace.inlineTextCount)
        assertEquals(1, trace.referencedCount)
    }

    @Test fun historicalCoordinatesMatchActualPartsAfterFilteringAndSystemOrReminderRows() {
        for ((protocol, style) in listOf(
            ApiProtocol.OPENAI to OpenAIFileStyle.DEEPSEEK_FLAT,
            ApiProtocol.OPENAI to OpenAIFileStyle.OPENAI_NESTED,
            ApiProtocol.ANTHROPIC to OpenAIFileStyle.UNKNOWN,
        )) {
            val image = file("good", protocol = protocol)
            val doc = file("doc", false, protocol)
            val current = file("today", protocol = protocol)
            val skipped = file("skip", protocol = protocol)
            val history = listOf(
                ChatMessage(role = "user", content = "old", files = listOf(skipped, doc, image)),
                ChatMessage(role = "assistant", content = "answer", latestReminder = "旧时间"),
            )
            val result = capture(params(protocol, listOf(current)).copy(
                history = history, latestReminder = "新时间", openAIFileStyleOverride = style,
                allowedHistoryImages = setOf(RequestAttachments.HistoryImage(history.first().id, false, 2, image.id)),
                prefixReply = ChatMessage(role = "assistant", content = "partial", status = ReplyStatus.STOPPED),
            ))
            val rows = checkNotNull(result.body) { result.error.toString() }.getJSONArray("messages")
            val trace = result.trace!!
            assertEquals(if (protocol == ApiProtocol.OPENAI) "system" else "latest_reminder",
                rows.getJSONObject(0).getString("role"))
            val blocks = rows.getJSONObject(1).getJSONArray("content")
            assertTrue(blocks.getJSONObject(0).toString().contains("file-doc"))
            assertTrue(blocks.getJSONObject(1).toString().contains("file-good"))
            assertFalse(rows.toString().contains("file-skip"))
            assertTrue(rows.toString().contains("file-today"))
            assertNull(trace.historicalImage(1, 0))
            assertEquals("good", trace.historicalImage(1, 1))
            assertNull(trace.historicalImage(1, 2))
            assertNull(trace.historicalImage(0, 0))
            assertNull(trace.historicalImage(if (protocol == ApiProtocol.OPENAI) 3 else 4, 0))
            assertEquals(1, trace.omittedHistoryCount)
            assertEquals(3, trace.referencedCount)
            assertEquals(setOf(image), trace.expiredFiles(setOf("file-good", "file-skip", "file-elsewhere"), scope(protocol)))
            assertTrue(trace.expiredFiles(emptySet(), scope(protocol)).isEmpty())
            assertTrue(trace.expiredFiles(setOf("file-good"), "other").isEmpty())
        }
    }

    @Test fun retriesOnlySeeParametersActuallyEncodedOnTheWire() {
        val plain = capture(params()).trace!!.options
        assertFalse(plain.thinking || plain.extended)
        assertEquals(OpenAISearchMode.NONE, plain.search)
        val active = capture(params().copy(
            searchEnabled = true,
            openAISearchModeOverride = OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS,
            openAIIncludeThinkingOverride = true,
        )).trace!!.options
        assertTrue(active.thinking)
        assertEquals(OpenAISearchMode.OPENAI_WEB_SEARCH_OPTIONS, active.search)
        val anthropic = params(ApiProtocol.ANTHROPIC)
        assertTrue(capture(anthropic).trace!!.options.extended)
        assertFalse(capture(anthropic.copy(omitExtendedFor1M = true)).trace!!.options.extended)
        val doc = file("guide", false, ApiProtocol.ANTHROPIC)
        assertFalse(capture(params(ApiProtocol.ANTHROPIC, listOf(doc))).trace!!.options.extended)
    }

    @Test fun rejectionRemovesJustThatOccurrenceWithoutRefillingOlderHistory() {
        for (protocol in listOf(ApiProtocol.OPENAI, ApiProtocol.ANTHROPIC)) {
            val photo = file("repeat", protocol = protocol)
            val older = file("never", protocol = protocol)
            val rows = listOf(older, photo, photo).flatMapIndexed { i, image ->
                listOf(
                    ChatMessage(id = "q$i", role = "user", content = "q$i", files = listOf(image)),
                    ChatMessage(id = "a$i", role = "assistant", content = "a$i"),
                )
            }
            val before = params(protocol, listOf(photo)).copy(history = rows, imageCap = 3)
            val first = capture(before)
            val trace = checkNotNull(first.trace)
            val position = if (protocol == ApiProtocol.OPENAI) 3 else 2
            assertEquals("q1", trace.rejectedSource(position, 0)?.ownerId)
            assertEquals(3, trace.imageCount)
            val fallback = RequestFallbacks(AiStreamClient(), false)
            runBlocking {
                assertTrue(fallback.advance(AiFailureKind.UnsupportedImage(position, 0), false, base, "offline",
                    scope(protocol), trace, { _, _ -> false }, {}, {}))
            }
            val second = capture(fallback.applyTo(before))
            assertEquals(2, second.trace!!.imageCount)
            assertEquals(1, second.trace.currentImages)
            assertEquals(setOf("q2"), second.trace.includedHistory().map { it.ownerId }.toSet())
            assertFalse(second.body.toString().contains("file-never"))
            assertEquals(3, capture(before).trace!!.imageCount)
        }
    }

    @Test fun ambiguousFailureNeverPointsAtTheFirstOfTwoCoordinates() {
        val one = "messages.2.content.0: invalid image"
        for (code in listOf(400, 422)) {
            val longError = one + " ".repeat(8500) + "messages.8.content.0: invalid image"
            assertEquals(AiFailureKind.Generic, classifyHttpError(code, longError, ApiProtocol.OPENAI).kind)
            assertEquals(AiFailureKind.Generic, classifyHttpError(code, one + "a".repeat(65536), ApiProtocol.OPENAI).kind)
            assertEquals(AiFailureKind.UnsupportedImage(2, 0), classifyHttpError(code, one, ApiProtocol.OPENAI).kind)
            assertEquals(AiFailureKind.Generic, classifyHttpError(code, "messages.1.content.1: unrelated / $one", ApiProtocol.OPENAI).kind)
        }
        for (code in listOf(429, 504)) {
            assertEquals(AiFailureKind.Generic, classifyHttpError(code, one, ApiProtocol.OPENAI).kind)
        }
    }

    @Test fun compressedFilesRespectKnownSizeAndOnlyDeduplicateAgainstDeliveredTail() {
        val archived = file("past", false)
        val tail = file("tail", false)
        val history = (1..20).flatMap { i ->
            listOf(ChatMessage(id = "u$i", role = "user", content = "question $i"),
                ChatMessage(id = "a$i", role = "assistant", content = "answer $i"))
        }
        val target = ContextCompaction.selectBatchCompactionTargets(history, null, false).single()
        val spans = listOf(CompactionSpan(id = "s", startMessageId = target.rounds.first().question.id,
            endMessageId = target.rounds.last().reply.id, title = target.title, summary = "synthetic",
            coveredRounds = target.rounds.size, originalTokensEstimate = target.originalTokensEstimate,
            summaryTokensEstimate = 3, updatedAt = 200, createdAt = 200))
        fun request(doc: FileAttachment, recent: FileAttachment?) = params().copy(
            compactions = spans, history = history.map {
                when (it.id) {
                    "u5" -> it.copy(files = listOf(doc))
                    "u19" -> it.copy(files = listOfNotNull(recent))
                    else -> it
                }
            })
        fun sent(doc: FileAttachment, recent: FileAttachment? = null) =
            capture(request(doc, recent)).trace!!.referencedCount
        val dedup = capture(request(archived, archived.copy(id = "copy"))).trace!!
        assertEquals(1, dedup.referencedCount)
        assertEquals(0, dedup.omittedHistoryCount)
        assertEquals(1, dedup.duplicateHistoryCount)
        assertEquals(0, sent(archived.copy(excludeFromMemory = true)))
        assertEquals(1, sent(archived.copy(excludeFromMemory = true), archived))
        assertEquals(2, sent(archived, tail))
        assertEquals(2, sent(archived, tail.copy(id = archived.id)))
        assertEquals(1, sent(archived, archived.copy(serverIdScope = "expired")))
        assertEquals(0, sent(archived.copy(size = ContextCompaction.MAX_CARRIED_RICH_DOC_BYTES + 1)))
        val unknown = archived.copy(size = 0)
        assertEquals(0, sent(unknown))
        fun projected(bytes: Long) = ContextCompaction.projectContextItems(request(unknown, null).history, spans) { bytes }
            .filterIsInstance<ProjectedContextItem.Compaction>().single().carriedFiles
        assertEquals(listOf(unknown), projected(1024))
        assertTrue(projected(ContextCompaction.MAX_CARRIED_RICH_DOC_BYTES + 1).isEmpty())
    }

    @Test fun damagedFrameBeforeTerminalDoesNotCommitPartialResponse() {
        val api = AiStreamClient()
        val raw = "data: ping\n\ndata: {\"broken\":\n\ndata: [DONE]\n\n"
        val failures = listOf(
            runCatching { api.parseOpenAISse(raw.byteInputStream()) {} },
            runCatching { api.parseAnthropicSse(raw.byteInputStream(), false) {} },
            runCatching { api.parseGeminiSse(raw.byteInputStream()) {} },
        )
        failures.forEach { assertEquals(AiFailureKind.InterruptedStream, (it.exceptionOrNull() as? AiStreamException)?.kind) }
    }

    @Test fun socketLossOnlyRetriesWhenBodyWasNotStarted() {
        for (wrote in listOf(true, false)) {
            val calls = AtomicInteger()
            val api = client { chain ->
                calls.incrementAndGet()
                if (wrote) chain.request().body!!.writeTo(Buffer())
                throw SocketException("Connection reset")
            }
            val err = runCatching { runBlocking { api.streamChat(params()).collect() } }.exceptionOrNull()
            assertTrue(err is SocketException)
            assertEquals(if (wrote) 1 else 2, calls.get())
        }
    }

    @Test fun cancellingOneCollectorCancelsOnlyItsOwnTransport() = runBlocking {
        val calls = List(2) { CompletableDeferred<okhttp3.Call>() }
        val counter = AtomicInteger()
        val api = client { chain ->
            val call = chain.call()
            calls[counter.getAndIncrement()].complete(call)
            val until = System.nanoTime() + 5_000_000_000L
            while (!call.isCanceled() && System.nanoTime() < until) Thread.sleep(5)
            throw IOException("Cancelled")
        }
        withTimeout(4_000L) {
            val first = launch { api.streamChat(params()).collect() }
            val one = calls[0].await()
            val second = launch { api.streamChat(params()).collect() }
            val two = calls[1].await()
            first.cancelAndJoin()
            delay(10)
            assertTrue(one.isCanceled())
            assertFalse(two.isCanceled())
            second.cancelAndJoin()
            assertTrue(two.isCanceled())
            assertEquals(2, counter.get())
        }
    }
}
