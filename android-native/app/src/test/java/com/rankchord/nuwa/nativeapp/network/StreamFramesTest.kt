package com.rankchord.nuwa.nativeapp.network

import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayInputStream
import java.util.concurrent.atomic.AtomicInteger

class StreamFramesTest {
    private val decoders = listOf<(ByteArrayInputStream) -> Unit>(
        { AnthropicStreamDecoder.decode(it, false) {} },
        { OpenAIStreamDecoder.decode(it) {} },
        { GeminiStreamDecoder.decode(it) {} },
    )

    @Test fun arbitraryGatewayTextCannotBecomeAReplyOrANewHttpAttempt() {
        for (decode in decoders) {
            for (error in listOf(
                "event: error\ndata: 504 private-echo",
                "event: error\ndata: {\"message\":\"private-echo\"}",
                "data: {\"error\":\"private-echo\"}",
                "data: {\"error\":{\"message\":\"private-echo\"}}",
                "data: {\"type\":\"error\",\"message\":\"private-echo\"}",
            )) {
                val failure = assertThrows(AiStreamException::class.java) {
                    decode(("data: {}\n\n" + error + "\n\ndata: [DONE]\n\n").byteInputStream())
                }
                assertFalse(failure.message.orEmpty().contains("private-echo"))
                assertEquals(0, failure.httpStatus)
                assertFalse(failure.sizeRejected)
                assertEquals(AiFailureKind.Generic, failure.kind)
            }
        }
    }

    @Test fun invalidByteOrTrailingGarbageCannotBeRepairedByALaterStop() {
        val invalid = "data: {\"text\":\"".toByteArray() + 0xC3.toByte() + "\"}\n\n".toByteArray()
        for (decode in decoders) {
            for (broken in listOf(invalid, "data: {} {\"second\":true}\n\n".toByteArray())) {
                val failure = assertThrows(AiStreamException::class.java) {
                    decode(ByteArrayInputStream(broken + "data: [DONE]\n".toByteArray()))
                }
                assertEquals(AiFailureKind.InterruptedStream, failure.kind)
            }
        }
    }

    @Test fun handlesBomHeartbeatEventNameAndMultilineJsonAtEof() {
        val input = "\uFEFF: keep-alive\r\ndata: ping\r\n\r\nevent: content_block_delta\r\n" +
            "data: {\"index\":2,\r\ndata: \"delta\":{\"type\":\"text_delta\",\"text\":\"片段\"}}\r\n\r\n" +
            "event: message_stop\r\ndata: {}"
        val events = mutableListOf<StreamEvent>()
        AnthropicStreamDecoder.decode(input.byteInputStream(), false, events::add)
        assertEquals(listOf(StreamEvent.TextDelta(2, "片段"), StreamEvent.Meta(stopReason = "end_turn")), events)
    }

    @Test fun validTerminalMarkerDoesNotHideALaterGatewayError() {
        for ((decode, terminal) in decoders.zip(listOf(
            """{"type":"message_stop"}""", """{"choices":[{"finish_reason":"stop"}]}""",
            """{"candidates":[{"finishReason":"STOP"}]}""",
        ))) {
            val failed = assertThrows(AiStreamException::class.java) {
                decode("data: $terminal\n\nevent: error\ndata: HTTP/1.1 502 private-echo".byteInputStream())
            }
            assertEquals(502, failed.gatewayStatus)
            assertEquals(0, failed.httpStatus)
        }
    }

    @Test fun onlyActionableInputRejectionsCanNegotiateLimitsAndNoErrorEchoesThePrompt() {
        val oversized = "private-echo user input too long and exceeds max 32768 tokens"
        val tooMany = "private-echo Too many images: max 6 images"
        for (text in listOf(oversized, tooMany)) {
            for (status in listOf(200, 401, 402, 403, 429, 500, 502, 504)) {
                val error = classifyHttpError(status, text, ApiProtocol.OPENAI)
                assertEquals(AiFailureKind.Generic, error.kind)
                assertFalse(error.sizeRejected)
                assertFalse(error.message.orEmpty().contains("private-echo"))
            }
        }
        val explicit = classifyHttpError(400, oversized, ApiProtocol.OPENAI)
        assertEquals(AiFailureKind.Input32kLimit, explicit.kind)
        assertTrue(explicit.sizeRejected)
        assertEquals(AiFailureKind.TooManyImages(6), classifyHttpError(400, tooMany, ApiProtocol.OPENAI).kind)
        val arbitrary = classifyHttpError(400, "private-echo context_length_exceeded", ApiProtocol.GEMINI)
        assertTrue(arbitrary.sizeRejected)
        assertFalse(arbitrary.message.orEmpty().contains("private-echo"))
    }

    @Test fun aGenericRateLimitCannotDisableSearchAndReplayAGeminiMessage() = runBlocking {
        val calls = AtomicInteger()
        val api = AiStreamClient(null) {
            OkHttpClient.Builder().addInterceptor { chain ->
                calls.incrementAndGet()
                Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1)
                    .message("fixture").code(429).body("RESOURCE_EXHAUSTED private-echo".toResponseBody()).build()
            }.build()
        }
        val params = StreamChatParams(
            ApiProtocol.GEMINI, "https://offline.invalid", "fixture", false, "model", "",
            emptyList(), null, ChatMessage(role = "user", content = "test"), searchEnabled = true,
        )
        val error = runCatching { api.streamChat(params).collect() }.exceptionOrNull() as AiStreamException
        assertEquals(429, error.httpStatus)
        assertFalse(error.message.orEmpty().contains("private-echo"))
        assertEquals(1, calls.get())
    }
}
