package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import com.rankchord.nuwa.nativeapp.viewmodel.BackgroundSessions
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

/**
 * 上下文批量压缩并发调度器（`CompactionBatch`）与自动摘要门禁（`AutomaticSummaryGate`）测试套件。
 *
 * - 模块职责：验证 `CompactionBatch` 在多段历史并发压缩（峰值并发度 = 3）时的源会话隔离、会话删除/篡改即时止损、
 *   不可用端点暂停队列、413/422 超长体积二分拆分与字节上限继承、协程取消已提交成果保留、截断终态单块拒绝，以及 `AutomaticSummaryGate` 防死循环自动重试门禁。
 * - 调用链与依赖：由 `ChatViewModel` 自动/手动上下文整理流程驱动，协调 `BackgroundSessions`、`ContextCompaction`、`CompactionGuard` 与 `SponsoredSummarizer`。
 * - 核心约束：
 *   1. 即使压缩期间用户导航切换到其他会话，所有摘要只写入通过 `BackgroundSessions` 钉住的源会话；一旦源会话被删除或消息树被并发修改，立即停止后续分段请求避免浪费额度。
 *   2. 遇到鉴权/限流/网关超时（401/402/403/408/429/5xx）或无终止原因断流时暂停未启动分段，但允许已在途的兄弟分段落库，保留所有未覆盖区间供后续续传。
 *   3. 遇到 413 等体积拒绝拆分为左右子段时，子段必须同时继承左侧刚提交的摘要与被拒请求的 `rejectedBytes` 独占上限；单轮不可再拆分的体积错误只尝试 1 次即失败退出。
 */
class CompactionBatchTest {
    private val source = ChatSession(id = "first", messages = (1..242).flatMap { n ->
        listOf(ChatMessage(role = "user", content = "问题 $n"),
            ChatMessage(role = "assistant", content = "甲".repeat(320)))
    }).normalizedTree()
    private val visible = source.visibleMessages()
    private val targets = ContextCompaction.selectBatchCompactionTargets(visible, null, false)
    private val pins = BackgroundSessions()
    private val release = pins.pin(source)
    /** 构造携带指定正文与 `end_turn` 正常结束标记的模拟 `CompactionResponse`。 */
    private fun response(text: String = "summary") = CompactionResponse().apply {
        accept(StreamEvent.TextDelta(0, text))
        accept(StreamEvent.Meta(stopReason = "end_turn"))
    }
    /** 构造绑定到 `BackgroundSessions` 测试桩与自定义生成函数的 `CompactionBatch` 执行器。 */
    private fun runner(
        work: List<CompactionTarget> = targets,
        generate: suspend (CompactionTarget) -> CompactionResponse,
    ) = CompactionBatch(source, visible, work, CompactionSource.MANUAL, false,
        { pins[source.id] }, pins::update, {}, { _, _ -> }, generate)

    /**
     * 验证并发度上限控制在 3、非首段自动携带前序摘要，且在其他会话同时驻留后台时所有压缩摘要严格只写入源会话。
     */
    @Test fun navigationDuringGenerationKeepsAllSummariesForTheSourceOnly() = runBlocking {
        val other = ChatSession(id = "second")
        val unpin = pins.pin(other)
        var inFlight = 0
        var peak = 0
        val batch = runner { target ->
            if (target.startRoundIndex > 0) assertTrue(target.previousSummaries.isNotEmpty())
            inFlight++
            peak = maxOf(peak, inFlight)
            yield()
            inFlight--
            response()
        }
        batch.run()
        assertEquals(3, peak)
        assertEquals(targets.size, batch.accepted)
        assertEquals(batch.total, pins[source.id]!!.compactions!!.size)
        assertNull(pins[other.id]!!.compactions)
        release()
        unpin()
    }

    /**
     * 验证首个分段执行期间源会话被遗忘（删除）或消息列表被并发清空时，立即中止剩余分段，仅发起 1 次模型请求。
     */
    @Test fun deletionOrConcurrentChangeStopsBeforePayingForMoreSegments() = runBlocking {
        repeat(2) { scenario ->
            val unpin = pins.pin(source)
            var calls = 0
            val batch = runner {
                calls++
                if (scenario == 0) pins.forget(source.id)
                else pins.update(source.copy(messages = emptyList()))
                response()
            }
            batch.run()
            assertEquals(1, calls)
            assertEquals(0, batch.accepted)
            assertEquals(targets.size - 1, batch.skipped)
            unpin()
        }
    }

    /**
     * 验证遇到鉴权失败、额度耗尽、限流、5xx 网关故障或网络断开时立即暂停队列，保留全部未压缩区间且不写入空摘要列表。
     */
    @Test fun unavailableEndpointPausesTheQueueKeepingEveryUncoveredRange() = runBlocking {
        val errors = listOf(401, 402, 403, 408, 429, 500, 504).map { AiStreamException("test", it) } +
            listOf(AiStreamException("lost stream", gatewayStatus = 413), java.net.SocketException("lost"))
        for (error in errors) {
            var attempts = 0
            val paused = runner {
                attempts++
                throw error
            }
            paused.run()
            assertEquals(1, attempts)
            assertEquals(1, paused.failed)
            assertEquals(0, paused.accepted)
            assertEquals(targets.size - 1, paused.skipped)
            assertNull(pins[source.id]!!.compactions)
        }
    }

    /**
     * 验证并行分段中第 2 段抛出 HTTP 504 时，已在途的第 3、4 段仍可正常提交落库，但第 5 段及之后不再启动；剩余未覆盖区间可被下次 `selectBatchCompactionTargets` 无缝拾取。
     */
    @Test fun alreadyStartedSiblingsMayCommitButNoNewRangeStartsAfter504() = runBlocking {
        val busy = CompletableDeferred<Unit>()
        val unlock = CompletableDeferred<Unit>()
        var attempts = 0
        val partial = runner {
            val number = ++attempts
            when (number) {
                1 -> response()
                2 -> {
                    busy.await()
                    unlock.complete(Unit)
                    throw AiStreamException("gateway", 504)
                }
                else -> {
                    if (number == 4) busy.complete(Unit)
                    unlock.await()
                    response()
                }
            }
        }
        partial.run()
        assertTrue(partial.paused)
        assertEquals("HTTP 504", partial.lastError)
        assertEquals(4, attempts)
        assertEquals(1, partial.failed)
        assertEquals(3, partial.accepted)
        assertEquals(targets.size - 4, partial.skipped)
        val committed = pins[source.id]!!.compactions!!
        assertEquals(3, committed.size)
        val remaining = ContextCompaction.selectBatchCompactionTargets(visible, committed, false)
        val untouched = targets.filterIndexed { index, _ -> index == 1 || index >= 4 }
        assertEquals(untouched.flatMap { it.rounds }, remaining.flatMap { it.rounds })
    }

    /**
     * 验证仅含 1 轮对话、无法继续二分缩减输入体积的分段遇到 422 `context_length_exceeded` 时，绝不原地死循环重试。
     */
    @Test fun sizeFailureRequiresAPossibleInputChangeBeforeAnotherAttempt() = runBlocking {
        val single = targets.first().let { it.copy(rounds = it.rounds.take(1), endRoundIndex = 0) }
        var attempts = 0
        val rejected = runner(listOf(single)) {
            attempts++
            throw AiStreamException("context_length_exceeded", 422)
        }
        rejected.run()
        assertEquals(1, attempts)
        assertEquals(1, rejected.failed)
    }

    /**
     * 验证第 2 个目标块因 HTTP 413 触发二分拆分后，右半子块在生成时能同时获得前一个大块的摘要和左半子块刚提交的摘要作为前情锚点。
     */
    @Test fun splitRetainsCommitFromLeftAndEarlierAnchor() = runBlocking {
        var checked = false
        val batch = runner(targets.take(2)) { target ->
            if (target.rounds == targets[1].rounds) throw AiStreamException("size", 413)
            if (target.startRoundIndex > targets[1].startRoundIndex) {
                checked = true
                assertEquals(2, target.previousSummaries.size)
            }
            response()
        }
        batch.run()
        assertTrue(checked)
        assertEquals(3, batch.total)
        assertEquals(3, batch.accepted)
    }

    /**
     * 验证批量压缩协程中途被取消时，已完成确认的首段摘要持久保留，未完成的后续分段精确留待下次续压。
     */
    @Test fun cancellingWorkersPreservesExactlyTheAcknowledgedRange() = runBlocking {
        val second = CompletableDeferred<Unit>()
        val batch = runner {
            if (it == targets.first()) response() else {
                second.complete(Unit)
                awaitCancellation()
            }
        }
        val job = launch { batch.run() }
        second.await()
        job.cancelAndJoin()
        val resumed = pins[source.id]!!
        assertEquals(1, resumed.compactions!!.size)
        assertEquals(targets.drop(1).map { it.rounds },
            ContextCompaction.selectBatchCompactionTargets(visible, resumed.compactions, false).map { it.rounds })
    }

    /**
     * 验证仅当全部分段完成且持久落盘后 `completeAndStored(true)` 才返回真；存在失败未覆盖区间时 `AutomaticSummaryGate` 按 `(sessionId, owner)` 阻断自动重试直至手动补齐该区间。
     */
    @Test fun onlyDurableCompleteWorkMayTriggerFollowUpAndUncoveredFailuresBlockAutoRetry() = runBlocking {
        val gate = com.rankchord.nuwa.nativeapp.viewmodel.AutomaticSummaryGate()
        val batch = runner(targets.take(2)) {
            if (it.startRoundIndex == 0) response() else throw AiStreamException("busy", 429)
        }
        batch.run()
        assertFalse(batch.completeAndStored(true))
        gate.pause(source.id, "owner", checkNotNull(batch.firstRejectedReply))
        assertTrue(gate.blocked(source.id, "owner", targets))
        assertFalse(gate.blocked("other", "owner", targets))
        assertFalse(gate.blocked(source.id, "elsewhere", targets))
        assertFalse(gate.blocked(source.id, "owner", targets.take(1)))
        gate.committed(source.id, "owner", targets.take(1))
        assertTrue(gate.blocked(source.id, "owner", targets))
        // Manual continuation starts from the already committed snapshot.
        val resumed = checkNotNull(pins[source.id])
        val retry = CompactionBatch(resumed, resumed.visibleMessages(), targets.drop(1).take(1),
            CompactionSource.MANUAL, false, { pins[source.id] }, pins::update, {}, { _, _ -> }) { response() }
        retry.run()
        assertFalse(retry.completeAndStored(false))
        assertTrue(retry.completeAndStored(true))
        gate.committed(source.id, "owner", targets.drop(1).take(1))
        assertFalse(gate.blocked(source.id, "owner", targets))
        assertFalse(runner(emptyList()) { response() }.completeAndStored(true))
    }

    /**
     * 验证流中途断开（缺失终止原因）会暂停整个队列，而模型显式返回 `finish_reason = length` 输出截断时仅拒绝当前分段并继续完成其余分段。
     */
    @Test fun noTerminalReasonStopsQueueButExplicitTruncationOnlyRejectsItsBlock() = runBlocking {
        val interrupted = runner { CompactionResponse().apply { accept(StreamEvent.TextDelta(0, "cut")) } }
        interrupted.run()
        assertTrue(interrupted.paused)
        assertEquals(1, interrupted.failed)
        assertEquals(targets.size - 1, interrupted.skipped)
        val truncated = runner(targets.take(2)) {
            if (it.startRoundIndex == 0) CompactionResponse().apply { accept(StreamEvent.Meta("length")) }
            else response()
        }
        truncated.run()
        assertFalse(truncated.paused)
        assertFalse(truncated.completeAndStored(true))
        assertEquals(1, truncated.accepted)
        assertEquals(1, truncated.failed)
    }

    /**
     * 验证因 HTTP 413（携带 `rejectedBytes = 5500`）拆分的左右两个子块均严格继承 `byteLimitExclusive = 5500L` 字节上限。
     */
    @Test fun bothChildrenMustFitTheOriginalRejectedBodyEvenWithNewExcerpts() = runBlocking {
        val limits = mutableListOf<Long>()
        val batch = runner(targets.take(1)) {
            limits += it.byteLimitExclusive
            if (limits.size == 1) throw AiStreamException("size", 413, rejectedBytes = 5500)
            response()
        }
        batch.run()
        assertEquals(listOf(Long.MAX_VALUE, 5500L, 5500L), limits)
        assertTrue(batch.completeAndStored(true))
    }

    /**
     * 验证真正的多线程调度器上三个在途模型请求同时到达提交段时，乐观锁校验、合并、发布与计数全部按锁串行，既不丢摘要也不重复计数。
     */
    @Test fun multithreadedWorkersSerialiseMergePublishAndCounters() = runBlocking {
        withContext(Dispatchers.Default) {
            val active = AtomicInteger()
            val peak = AtomicInteger()
            val started = AtomicInteger()
            val gate = CompletableDeferred<Unit>()
            val batch = runner { target ->
                // The opening segment intentionally runs alone before any worker pool exists.
                if (target.startRoundIndex == 0) return@runner response("opening-summary")
                val now = active.incrementAndGet()
                peak.accumulateAndGet(now) { old, value -> maxOf(old, value) }
                if (started.incrementAndGet() >= 3) gate.complete(Unit)
                gate.await()
                yield()
                active.decrementAndGet()
                response("并发摘要-" + System.nanoTime())
            }
            batch.run()
            assertTrue("expected real concurrent workers, peak=${peak.get()}", peak.get() >= 2)
            assertEquals(targets.size, batch.total)
            assertEquals(targets.size, batch.accepted)
            assertEquals(targets.size, batch.done)
            assertEquals(0, batch.failed)
            assertEquals(targets.size, pins[source.id]!!.compactions!!.size)
            assertTrue(batch.completeAndStored(true))
            assertTrue(batch.inputCount >= 0 && batch.outputCount >= 0)
        }
    }

    @Test fun aLongerSummaryIsDistinguishedFromAServiceFailure() = runBlocking {
        val small = targets.first().copy(endRoundIndex = 0, rounds = targets.first().rounds.take(1))
        val flat = runner(listOf(small)) { response("较长的摘要内容".repeat(100)) }
        flat.run()
        assertTrue(flat.onlyNoSavings)
        assertEquals(0, flat.accepted)
        assertNull(pins[source.id]!!.compactions)
        val down = runner(listOf(small)) { throw AiStreamException("test", 503) }
        down.run()
        assertFalse(down.onlyNoSavings)
        assertTrue(down.paused)
        release()
    }
}
