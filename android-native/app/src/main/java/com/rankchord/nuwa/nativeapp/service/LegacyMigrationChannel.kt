package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * 模块职责：旧版 WebView 迁移期间主线程 `WebMessagePort` 与 IO 消费协程之间的单槽背压通信通道（[LegacyMigrationChannel]）及超大单条会话分片拼接缓冲器（[LegacySessionBuffer]）。
 * 调用链与依赖：由 [LegacyWebViewMigrator] 实例化并注入 [LegacyMigrationPage]（生产端）与 `LegacyJsBridge`（消费端）。
 * 核心约束与容错边界：
 * 1. 严格一问一答背压：`inbox` 为容量 1 的有界 [Channel]；前端脚本必须等待上一分片落盘并返回 `acknowledge` 后才发送下一分片，若前端违约并发塞入或单帧超过 8M 字符立即触发 [fail] 中止。
 * 2. 作用域绑定空闲超时：每次等待下一帧施加 45 秒 `withTimeoutOrNull`，超时器随调用协程自动销毁，不留后台僵尸看门狗。
 * 3. 不可取消清理（[release]）：在 `NonCancellable` 上下文中确保主线程销毁 `WebView` 且 IO 线程在 `finally` 中关闭并删除所有半截临时文件流。
 */
internal class LegacyMigrationChannel(
    private val done: CompletableDeferred<Pair<Boolean, String?>>,
    private val idleMillis: Long = 45_000,
) {
    private val inbox = Channel<String>(1)

    init {
        done.invokeOnCompletion { inbox.close() }
    }

    /** 接收来自主线程 `WebMessagePort` 回调的单帧消息并推入容量为 1 的收件箱。 */
    fun accept(value: String?) {
        if (done.isCompleted) return
        if (value == null || value.length > MAX_MESSAGE_CHARS || inbox.trySend(value).isFailure) {
            fail("Invalid legacy migration message")
        }
    }

    /** 以失败状态幂等终结本次迁移握手并唤醒等待协程。 */
    fun fail(message: String) {
        done.complete(false to message)
    }

    /** 在 IO 协程中循环拉取消息帧（带 45s 空闲超时）、交由 [process] 同步处理并通过 [acknowledge] 向页面回传布尔确认信号。 */
    suspend fun consume(
        process: (String) -> Boolean,
        acknowledge: suspend (Boolean) -> Unit,
    ): Pair<Boolean, String?> {
        while (!done.isCompleted) {
            // This timeout belongs to the calling job. No independent watchdog survives cancellation.
            val next = withTimeoutOrNull(idleMillis) { inbox.receiveCatching().getOrNull() }
            if (done.isCompleted) break
            if (next == null) {
                fail("Legacy migration idle timeout")
                break
            }
            currentCoroutineContext().ensureActive()
            val result = process(next)
            if (!done.isCompleted) acknowledge(result)
        }
        return done.await()
    }

    /** 在不可取消作用域中依次关闭通道、切回主线程停止销毁 WebView 页面并在 IO 线程清理未完成的文件输出流。 */
    suspend fun release(
        stopPage: () -> Unit,
        closeStreams: () -> Unit,
        main: CoroutineDispatcher = Dispatchers.Main.immediate,
        io: CoroutineDispatcher = Dispatchers.IO,
    ) = withContext(NonCancellable) {
        done.cancel()
        inbox.cancel()
        try {
            withContext(main) { stopPage() }
        } finally {
            withContext(io) { closeStreams() }
        }
    }

    companion object {
        const val MAX_MESSAGE_CHARS = 8 * 1024 * 1024
        const val FILE_SLICE_BYTES = 384 * 1024
        const val SESSION_SLICE_CHARS = 400_000
        const val MAX_SESSION_CHARS = 16 * 1024 * 1024
        const val MAX_VAULT_BYTES = MAX_SESSION_CHARS * 4
        const val MAX_FILE_BYTES = 8L * 1024 * 1024 * 1024
        const val SPACE_RESERVE = 128L * 1024 * 1024
    }
}

/**
 * 用于接收旧版 IndexedDB 超 400,000 字符大对话分片（上限 16M 字符）的精确长度校验拼接缓冲器。
 */
internal class LegacySessionBuffer(private val expected: Int) {
    init {
        require(expected in 1..LegacyMigrationChannel.MAX_SESSION_CHARS)
    }
    private val data = StringBuilder(minOf(expected, LegacyMigrationChannel.SESSION_SLICE_CHARS))

    fun append(chunk: String) {
        require(chunk.isNotEmpty() && chunk.length <= LegacyMigrationChannel.SESSION_SLICE_CHARS)
        require(chunk.length <= expected - data.length)
        data.append(chunk)
    }

    fun finish(): String {
        check(data.length == expected)
        return data.toString()
    }
}
