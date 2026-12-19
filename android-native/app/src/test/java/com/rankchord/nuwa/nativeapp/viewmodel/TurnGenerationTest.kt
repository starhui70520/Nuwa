package com.rankchord.nuwa.nativeapp.viewmodel

import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * 流式轮次代次互斥栅栏（`TurnGeneration`）单元测试。
 *
 * - 模块职责：验证 `TurnGeneration.advance()` 与 `publish(expected)` 在用户点击停止生成或发起新一轮提问时的原子互斥语义，防止后台流式工作线程迟到的第一帧或尾帧覆盖已清空的 `_liveReply` 状态。
 * - 调用链与依赖：被 `ChatViewModel` 主线程停止/发送动作（调用 `advance()` 并置 `_liveReply.value = null`）与后台流式收集线程（调用 `publish` 更新 `_liveReply`）共享。
 * - 核心约束：
 *   1. 代次推进（`advance()`）后，任何持有旧代次号（`old`）的 `publish` 调用必须被静默丢弃，绝不复活已停止的轮次。
 *   2. `advance()` 与 `publish()` 共享同一把内置锁（`@Synchronized`），保证当工作线程正处于 `publish` 赋值临界区内时，主线程的 `advance() + 清空状态` 必然串行等待其退出后再完成推进与清零，彻底消除 check-then-set 竞态。
 */
class TurnGenerationTest {
    /**
     * 验证推进到新代次后，旧代次的延迟首帧与尾帧均无法写入状态，仅当前最新代次可正常发布。
     */
    @Test fun delayedFirstFrameCannotResurrectStoppedTurn() {
        val generation = TurnGeneration()
        val old = generation.advance()
        var live: String? = null
        val next = generation.advance()
        generation.publish(old) { live = "late" }
        assertNull(live)
        generation.publish(next) { live = "new" }
        generation.publish(old) { live = "late" }
        assertEquals("new", live)
    }

    /**
     * 验证当后台线程已进入 `publish` 临界区时，主线程调用 `advance()` 会阻塞等待该次发布完毕后再推进代次并清空 `live` 变量，确保最终状态严格保持为清空态（`null`）。
     */
    @Test fun advancingAndClearingCannotOvertakeWorkerAlreadyPublishing() {
        val worker = Executors.newSingleThreadExecutor()
        try {
            val generation = TurnGeneration()
            val first = generation.advance()
            val writing = CountDownLatch(1)
            val stopping = CountDownLatch(1)
            var live: String? = null
            val work = worker.submit {
                generation.publish(first) {
                    writing.countDown()
                    assertTrue(stopping.await(5, TimeUnit.SECONDS))
                    live = "old"
                }
            }
            assertTrue(writing.await(5, TimeUnit.SECONDS))
            stopping.countDown()
            generation.advance()
            live = null
            work.get(5, TimeUnit.SECONDS)
            assertNull(live)
        } finally {
            worker.shutdownNow()
        }
    }
}
