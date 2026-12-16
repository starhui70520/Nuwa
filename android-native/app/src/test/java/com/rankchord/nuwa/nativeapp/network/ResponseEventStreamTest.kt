package com.rankchord.nuwa.nativeapp.network

import java.net.SocketTimeoutException
import java.util.concurrent.TimeUnit
import okio.Buffer
import okio.Source
import okio.Timeout
import okio.buffer
import org.junit.Assert.*
import org.junit.Test

class ResponseEventStreamTest {
    /** A deterministic connection that never sends EOF. No wall-clock sleeps or network IO. */
    private class Stream(private vararg val chunks: String) : Source {
        val limit = Timeout()
        var now = System.nanoTime()
        val deadlines = mutableListOf<Long>()
        private var next = 0
        override fun timeout() = limit
        override fun close() = Unit
        override fun read(sink: Buffer, byteCount: Long): Long {
            if (limit.hasDeadline()) deadlines += limit.deadlineNanoTime() - now
            if (next < chunks.size) {
                val bytes = chunks[next++].toByteArray()
                check(bytes.size.toLong() <= byteCount)
                sink.write(bytes)
                return bytes.size.toLong()
            }
            if (limit.hasDeadline()) now = limit.deadlineNanoTime()
            throw SocketTimeoutException("timeout")
        }
        fun open() = ResponseEventStream(buffer()) { now }
    }

    @Test fun hardStopAllowsTrailingUsageThenStopsWaitingEvenWhenConnectionStaysOpen() {
        val finish = """data: {"choices":[{"finish_reason":"stop","delta":{}}]}""" + "\n\n"
        val usage = """data: {"choices":[],"usage":{"prompt_tokens":28,"completion_tokens":4}}""" + "\n\n"
        val wire = Stream(finish, usage, "data: [DONE]\n\n", ": keep-alive\n\n")
        val events = mutableListOf<StreamEvent>()
        OpenAIStreamDecoder.decode(wire.open(), events::add)
        assertEquals(28, events.filterIsInstance<StreamEvent.Usage>().single().inputTokens)
        assertEquals(listOf(1500L, 1500L, 500L, 500L), wire.deadlines.map(TimeUnit.NANOSECONDS::toMillis))
    }

    @Test fun allProvidersStopWaitingOnlyAfterTheirOwnTerminalSignal() {
        val claude = Stream("event: message_stop\ndata: {}\n\n")
        AnthropicStreamDecoder.decode(claude.open(), false) {}
        assertEquals(500L, TimeUnit.NANOSECONDS.toMillis(claude.deadlines.single()))
        val gemini = Stream("data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n")
        GeminiStreamDecoder.decode(gemini.open()) {}
        assertEquals(1500L, TimeUnit.NANOSECONDS.toMillis(gemini.deadlines.single()))
        assertThrows(SocketTimeoutException::class.java) {
            OpenAIStreamDecoder.decode(Stream("data: {}\n\n").open()) {}
        }
    }

    @Test fun anEarlierCallerDeadlineAndAnUnterminatedTrailingErrorAreNotSuccess() {
        val earlier = Stream("data: [DONE]\n\n")
        earlier.limit.deadlineNanoTime(earlier.now + 10)
        assertThrows(SocketTimeoutException::class.java) { OpenAIStreamDecoder.decode(earlier.open()) {} }
        val error = Stream("data: [DONE]\n\n", "event: error\ndata: {\"message\":\"private\"}")
        val failure = assertThrows(AiStreamException::class.java) { OpenAIStreamDecoder.decode(error.open()) {} }
        assertFalse(failure.message.orEmpty().contains("private"))
    }

    @Test fun boundsBothPhysicalLinesAndMultilineEventsAndPreservesCarriageReturns() {
        val seen = mutableListOf<String>()
        readStreamFrames("data: {\"a\":\"春\"}\r\rdata: {\"a\":\"夏\"}".byteInputStream()) { _, body ->
            seen += body!!.getString("a")
        }
        assertEquals(listOf("春", "夏"), seen)
        val part = "x".repeat(MAX_FRAME_CHARS / 2 + 2)
        for (value in listOf(":$part$part", "data: $part\ndata: $part\n\n")) {
            val err = assertThrows(AiStreamException::class.java) { readStreamFrames(value.byteInputStream()) { _, _ -> } }
            assertEquals(AiFailureKind.InterruptedStream, err.kind)
        }
    }
}
