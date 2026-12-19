package com.rankchord.nuwa.nativeapp.network

import okio.BufferedSource
import java.io.FilterInputStream
import java.io.InputStream
import java.io.InterruptedIOException
import java.net.SocketTimeoutException
import java.util.concurrent.TimeUnit

/**
 * 模块职责：SSE 响应流尾部排空截止期包装流（[ResponseEventStream]），解决部分反向代理网关在发送完结束帧（`[DONE]` / `message_stop` / `finish_reason`）后迟迟不关闭 TCP/HTTP2 流导致客户端挂死的问题。
 * 调用链与依赖：由 [AiStreamClient] 包装 OkHttp `BufferedSource` 后传入 [AnthropicStreamDecoder]、[OpenAIStreamDecoder] 与 [GeminiStreamDecoder]；解码器在读到结束标记时调用 [expectResponseEnd] 收紧尾部超时。
 * 核心约束：
 * 1. 采用绝对单调纳秒截止时间（确定性结束帧 500ms，可能后跟独立 `usage` 块的 `finish_reason` 帧 1,500ms），防止服务端持续发送心跳空行无限续命。
 * 2. 若底层 Okio `Timeout` 已设有更早的调用方总截止时间，则保留更早的截止时间；尾部超时触发的 `SocketTimeoutException` / `"deadline reached"` 被平滑转换为正常 EOF（`-1`）。
 */
internal class ResponseEventStream(
    private val source: BufferedSource,
    private val now: () -> Long = System::nanoTime,
) : FilterInputStream(source.inputStream()) {
    private var tailDeadline: Long? = null

    /** 在收到协议级完成信号后为剩余尾流设置 500ms（`definitive = true`）或 1500ms（等待尾随用量帧）的绝对读取上限。 */
    fun expectEnd(definitive: Boolean) {
        val timeout = source.timeout()
        val next = now() + TimeUnit.MILLISECONDS.toNanos(if (definitive) 500L else 1_500L)
        if (tailDeadline?.let { it - next <= 0 } == true) return
        if (timeout.hasDeadline() && timeout.deadlineNanoTime() - next <= 0) return
        tailDeadline = next
        timeout.deadlineNanoTime(next)
    }

    private fun ended() = tailDeadline?.let { now() - it >= 0 } == true

    override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (ended()) return -1
        return try {
            super.read(bytes, offset, length)
        } catch (failure: InterruptedIOException) {
            val timedOut = failure is SocketTimeoutException || failure.message == "deadline reached"
            if (timedOut && ended() && !Thread.currentThread().isInterrupted) -1 else throw failure
        }
    }
}

/** 若当前输入流为 [ResponseEventStream]，则通知其进入尾部限时排空阶段。 */
internal fun InputStream.expectResponseEnd(definitive: Boolean = true) {
    (this as? ResponseEventStream)?.expectEnd(definitive)
}
