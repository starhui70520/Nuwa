package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * 模块职责：流式回复 UI 帧率自适应节流推送器与周期性崩溃恢复持久化检查点（Checkpoint）调度器。
 * 调用链与依赖：包裹在单线程串行流消费协程外层，驱动 [LiveReply.accept] 与 [LiveReply.snapshot] 并回调 UI `publish` 与数据库 `checkpoint`。
 * 核心约束与容错边界：
 * 1. 随文本长度自适应降频：随累计字符数跨过 4000 / 10000 阶梯自动拉长 UI 刷新间隔（24~75ms），防止超长 Markdown 重排版卡死主线程。
 * 2. 作用域绑定防幽灵刷新：延迟尾帧 `pending` 协程运行在 [collect] 的 `coroutineScope` 内并在 `finally` 中强制 `cancel()`，且每次发布与落盘前双重校验 `isCurrent()`，确保停止生成或切换会话后绝无迟到旧帧覆盖新状态。
 * 3. 低频检查点保护闪存：仅当距上次落盘满 3 秒、或新增满 600 字符且间隔满 1.5 秒时才触发中间态持久化，兼顾进程崩溃恢复与 SQLite 写放大抑制。
 */
internal class LiveReplyDelivery(
    private val reply: LiveReply,
    private val smooth: Boolean,
    private val isCurrent: () -> Boolean,
    private val publish: (ChatMessage) -> Unit,
    private val checkpoint: (ChatMessage) -> Unit,
    private val clock: () -> Long = { System.nanoTime() / 1_000_000L },
) {
    private var publishedAt: Long? = null
    private var checkpointAt = clock()
    private var checkpointChars = reply.characters

    companion object {
        private class FrameInterval(val normalMs: Long, val smoothMs: Long)
        private val SHORT_FRAME = FrameInterval(normalMs = 24L, smoothMs = 36L)
        private val LONG_FRAME = FrameInterval(normalMs = 42L, smoothMs = 55L)
        private val VERY_LONG_FRAME = FrameInterval(normalMs = 60L, smoothMs = 75L)
        private const val LONG_REPLY_CHARS = 4_000
        private const val VERY_LONG_REPLY_CHARS = 10_000
        private const val MIN_FRAME_DELAY_MS = 16L
        private const val CHECKPOINT_MAX_INTERVAL_MS = 3_000L
        private const val CHECKPOINT_MIN_INTERVAL_MS = 1_500L
        private const val CHECKPOINT_MIN_CHARS = 600

        /** 普通回复和导演模式共用同一检查点策略，独立记录各自的上次落盘时间和字符数。 */
        fun checkpointDue(elapsedMs: Long, addedChars: Int): Boolean =
            elapsedMs >= CHECKPOINT_MAX_INTERVAL_MS ||
                (elapsedMs >= CHECKPOINT_MIN_INTERVAL_MS && addedChars >= CHECKPOINT_MIN_CHARS)

        fun frameIntervalMs(chars: Int, smooth: Boolean): Long {
            val interval = when {
                chars > VERY_LONG_REPLY_CHARS -> VERY_LONG_FRAME
                chars > LONG_REPLY_CHARS -> LONG_FRAME
                else -> SHORT_FRAME
            }
            return if (smooth) interval.smoothMs else interval.normalMs
        }
    }

    private fun flush(now: Long) {
        if (!isCurrent()) return
        val value = reply.snapshot()
        if (!isCurrent()) return
        publishedAt = now
        publish(value)
        val since = now - checkpointAt
        val due = checkpointDue(since, reply.characters - checkpointChars)
        if (due && isCurrent()) {
            checkpointAt = now
            checkpointChars = reply.characters
            checkpoint(value)
        }
    }

    /** 在受控协程作用域内消费上游事件流 [stream]，执行自适应节流 UI 发布与周期性检查点落盘。 */
    suspend fun <T> collect(stream: suspend ((StreamEvent) -> Unit) -> T): T = coroutineScope {
        var pending: Job? = null
        try {
            stream { event ->
                if (isCurrent()) {
                    reply.accept(event)
                    val now = clock()
                    val wait = publishedAt?.let { frameIntervalMs(reply.characters, smooth) - (now - it) } ?: 0L
                    if (wait <= 0L) {
                        pending?.cancel()
                        pending = null
                        flush(now)
                    } else if (pending == null) {
                        pending = launch {
                            delay(wait.coerceAtLeast(MIN_FRAME_DELAY_MS))
                            pending = null
                            flush(clock())
                        }
                    }
                }
            }
        } finally {
            pending?.cancel()
        }
    }
}
