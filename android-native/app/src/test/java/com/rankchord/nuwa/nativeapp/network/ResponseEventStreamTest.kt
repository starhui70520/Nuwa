package com.rankchord.nuwa.nativeapp.network

import java.net.SocketTimeoutException
import java.util.concurrent.TimeUnit
import okio.Buffer
import okio.Source
import okio.Timeout
import okio.buffer
import org.junit.Assert.*
import org.junit.Test

/**
 * SSE 响应事件流尾帧宽限超时与帧大小边界防护（[ResponseEventStream] / `readStreamFrames`）单元测试。
 *
 * - **模块职责**：使用零真实睡眠、零网络 IO 的虚拟时钟确定性 `okio.Source`（永不主动发 EOF），验证三大协议解码器在收到软结束信号（如 OpenAI `finish_reason`、Gemini `finishReason`，宽限 1500ms 等待尾随 `usage` 帧）与硬结束信号（OpenAI `[DONE]`、Anthropic `message_stop`，收敛至 500ms 快速排空）后，即使代理网关保持 TCP 长连接不关闭也能按虚拟截止时间优雅收尾而不无限挂起；同时校验调用方更早的外部 `deadline`、尾随未闭合 `error` 事件及 `MAX_FRAME_CHARS` 内存膨胀防线。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [ResponseEventStream]、[OpenAIStreamDecoder]、[AnthropicStreamDecoder]、[GeminiStreamDecoder] 与 `readStreamFrames`。
 * - **核心约束**：
 *   1. 未收到任何协议终止信号前遇到超时必须原样抛出 `SocketTimeoutException`，绝不把静默断流误判为正常结束；即使在 `[DONE]` 之后收到尾随 `event: error` 也必须报错且脱敏私密字段。
 *   2. 单物理行或跨多行拼接的单个 SSE 事件一旦超过 `MAX_FRAME_CHARS` 上限必须立即抛出 `InterruptedStream`，防止恶意或异常超长帧撑爆客户端堆内存。
 */
class ResponseEventStreamTest {
    /** 永不发送物理 EOF、在耗尽预设数据块后推进虚拟时钟并抛出超时异常的确定性测试数据源。 */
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

    /** 验证 OpenAI 在收到 `finish_reason` 后先给予 1500ms 宽限期接收尾随 `usage` 帧，收到 `[DONE]` 硬终止信号后立即收紧至 500ms 并在长连接不关时正常返回。 */
    @Test fun hardStopAllowsTrailingUsageThenStopsWaitingEvenWhenConnectionStaysOpen() {
        val finish = """data: {"choices":[{"finish_reason":"stop","delta":{}}]}""" + "\n\n"
        val usage = """data: {"choices":[],"usage":{"prompt_tokens":28,"completion_tokens":4}}""" + "\n\n"
        val wire = Stream(finish, usage, "data: [DONE]\n\n", ": keep-alive\n\n")
        val events = mutableListOf<StreamEvent>()
        OpenAIStreamDecoder.decode(wire.open(), events::add)
        assertEquals(28, events.filterIsInstance<StreamEvent.Usage>().single().inputTokens)
        assertEquals(listOf(1500L, 1500L, 500L, 500L), wire.deadlines.map(TimeUnit.NANOSECONDS::toMillis))
    }

    /** 验证 Anthropic `message_stop`（500ms）与 Gemini `finishReason: STOP`（1500ms）均仅在各自合法终止信号后优雅结束，而无终止信号的普通帧超时必须抛 `SocketTimeoutException`。 */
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

    /** 验证调用方预设的更早截止时间不会被尾帧宽限期覆盖延长，且 `[DONE]` 之后紧跟未闭合的 `event: error` 仍被拦截为脱敏异常而非成功。 */
    @Test fun anEarlierCallerDeadlineAndAnUnterminatedTrailingErrorAreNotSuccess() {
        val earlier = Stream("data: [DONE]\n\n")
        earlier.limit.deadlineNanoTime(earlier.now + 10)
        assertThrows(SocketTimeoutException::class.java) { OpenAIStreamDecoder.decode(earlier.open()) {} }
        val error = Stream("data: [DONE]\n\n", "event: error\ndata: {\"message\":\"private\"}")
        val failure = assertThrows(AiStreamException::class.java) { OpenAIStreamDecoder.decode(error.open()) {} }
        assertFalse(failure.message.orEmpty().contains("private"))
    }

    /** 验证纯 `\r\r` 回车分隔的 SSE 帧能被正确切分解析，且单行注释或跨多行 `data:` 累计超出 `MAX_FRAME_CHARS` 时立即抛出 `InterruptedStream`。 */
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
