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

/**
 * SSE 帧解析器、跨协议流式错误隔离与 HTTP 输入上限分类测试套件。
 *
 * - 模块职责：验证 `StreamFrames`（`readStreamFrames`）、三大协议解码器（`AnthropicStreamDecoder`、
 *   `OpenAIStreamDecoder`、`GeminiStreamDecoder`）、`classifyHttpError` 以及 `AiStreamClient`
 *   在网关报错、损坏字节流、尾部网关错误与限流状态下的安全边界。
 * - 调用链与依赖：上游对应 `AiStreamClient.streamChat` 消费响应流，下游驱动各协议 SSE 解码器及
 *   `ProviderErrors` / `InputRejections` 错误分类器。
 * - 核心约束：
 *   1. 任何网关或代理返回的错误帧绝不可回显原始报文（防止泄露用户 Prompt、密钥或内部诊断信息），且 `httpStatus` 必须保持为 0 以禁止自动降级重试。
 *   2. 非法 UTF-8 字节或同一帧内的尾随垃圾 JSON 必须归类为 `InterruptedStream`，绝不可被后续 `[DONE]` 掩盖。
 *   3. 仅 HTTP 400 下的明确输入长度/图片数量拒绝才允许触发 `sizeRejected` 协商降级；429 等通用限流严禁关闭联网搜索并重放请求。
 */
class StreamFramesTest {
    /** 覆盖 Anthropic、OpenAI 与 Gemini 三种 SSE 协议解码器的统一测试入口列表。 */
    private val decoders = listOf<(ByteArrayInputStream) -> Unit>(
        { AnthropicStreamDecoder.decode(it, false) {} },
        { OpenAIStreamDecoder.decode(it) {} },
        { GeminiStreamDecoder.decode(it) {} },
    )

    /**
     * 验证任意网关错误事件或内嵌 `error` JSON 字段均抛出脱敏的 `AiStreamException`，
     * 不泄露 `private-echo` 内容，也不伪造 HTTP 状态码触发额外重试。
     */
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

    /**
     * 验证截断的 UTF-8 多字节序列或单行多 JSON 尾随垃圾会立即抛出 `AiFailureKind.InterruptedStream`，
     * 即使流末尾附带 `data: [DONE]` 也不能被静默修复为正常结束。
     */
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

    /**
     * 验证 Anthropic SSE 解码器对首行 UTF-8 BOM、`: keep-alive` 注释、`data: ping` 心跳、
     * CRLF 换行、跨多行 `data:` 拼接 JSON 以及文件末尾无空行的 `message_stop` 帧的兼容性。
     */
    @Test fun handlesBomHeartbeatEventNameAndMultilineJsonAtEof() {
        val input = "\uFEFF: keep-alive\r\ndata: ping\r\n\r\nevent: content_block_delta\r\n" +
            "data: {\"index\":2,\r\ndata: \"delta\":{\"type\":\"text_delta\",\"text\":\"片段\"}}\r\n\r\n" +
            "event: message_stop\r\ndata: {}"
        val events = mutableListOf<StreamEvent>()
        AnthropicStreamDecoder.decode(input.byteInputStream(), false, events::add)
        assertEquals(listOf(StreamEvent.TextDelta(2, "片段"), StreamEvent.Meta(stopReason = "end_turn")), events)
    }

    /**
     * 验证即使上游模型已发出合法终止标记（`message_stop` / `finish_reason=stop` / `finishReason=STOP`），
     * 随后到达的网关 `event: error`（如 HTTP 502）仍会被捕获并暴露 `gatewayStatus=502`。
     */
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

    /**
     * 验证仅在 HTTP 400 且包含明确超长/超图错误语义时才标记 `sizeRejected=true` 或解析 `Input32kLimit` / `TooManyImages`，
     * 非 400 状态码（401/402/403/429/5xx 等）一律归为普通错误，且所有路径均不回显原始响应文本。
     */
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

    /**
     * 验证 Gemini 渠道遇到通用 HTTP 429 `RESOURCE_EXHAUSTED` 时直接失败返回（仅发起 1 次请求），
     * 绝不误判为搜索工具不支持而关闭搜索重放用户消息，同时确保报错文案不含服务端回显。
     */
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
