package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.TextCitation
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 实时流式回复状态聚合器（`LiveReply`）与节流投递协调器（`LiveReplyDelivery`）单元测试。
 *
 * - 模块职责：验证 `LiveReply` 在乱序块索引、前置插入工具结果块（`PrependToolBlocks`）、重复引用去重、思考签名与精确计时、
 *   旧版无块消息续写（`continuing = true`）、安全拒答（`refusal`）内容遮罩，以及 `LiveReplyDelivery` 取消栅栏与周期性持久化检查点不可变性上的不变量。
 * - 调用链与依赖：由 `ChatViewModel` 在普通对话与 1v1 角色对话流式接收阶段驱动，消费 `AiStreamClient` 产出的 `StreamEvent` 序列并更新 `_liveReply` 与 SQLite 检查点。
 * - 核心约束：
 *   1. 迟到的 `PrependToolBlocks` 插入列表头部后，绝不能导致原按协议 `index` 寻址的文本增量或引用增量写错目标块，也不能篡改此前已导出的 `snapshot()` 检查点。
 *   2. 续写模式必须收到新增正文后才允许 `complete(continuing = true)`，并自动保留旧前缀、拼接思考推理、累加输入/输出 Token 且记录当前 `contextVersion`。
 *   3. 当停止原因为 `refusal` 时，完成态必须清空未审核的部分正文与思考过程（仅保留系统模板提示块）并禁止继续续写；取消栅栏生效后任何挂起或迟到的节流帧均不得再发布到 UI。
 */
class LiveReplyTest {
    @Test fun checkpointThresholdsAndAdaptiveFrameBoundariesAreInclusiveWhereIntended() {
        assertFalse(LiveReplyDelivery.checkpointDue(1_499, 600))
        assertTrue(LiveReplyDelivery.checkpointDue(1_500, 600))
        assertFalse(LiveReplyDelivery.checkpointDue(2_999, 599))
        assertTrue(LiveReplyDelivery.checkpointDue(3_000, 0))
        val sizes = listOf(4_000, 4_001, 10_000, 10_001)
        assertEquals(listOf(24L, 42L, 42L, 60L), sizes.map { LiveReplyDelivery.frameIntervalMs(it, false) })
        assertEquals(listOf(36L, 55L, 55L, 75L), sizes.map { LiveReplyDelivery.frameIntervalMs(it, true) })
    }

    private val initial = ChatMessage(
        id = "draft", parentId = "question", role = "assistant", status = ReplyStatus.STREAMING,
    )

    /**
     * 验证在生成中途前置插入工具搜索结果块后，原有块索引的文本、思考、签名与引用增量仍精准路由且去重，早期检查点快照保持不可变，思考耗时仅按首次 `BlockStop` 定格。
     */
    @Test fun lateToolsDoNotRedirectCitationsDeltasOrMutateEarlierCheckpoints() {
        var time = 100L
        val stream = LiveReply(initial, null, clock = { time })
        stream.accept(StreamEvent.ThinkingDelta(5, "plan"))
        stream.accept(StreamEvent.BlockStart(2, ReplyBlock.Text(id = "text", text = "a")))
        stream.accept(StreamEvent.TextDelta(2, "b"))
        val checkpoint = stream.snapshot()
        val result = ReplyBlock.WebSearchResult(toolUseId = "search")
        stream.accept(StreamEvent.PrependToolBlocks(listOf(result)))
        val citation = TextCitation("https://unit.invalid/document")
        repeat(2) { stream.accept(StreamEvent.CitationDelta(2, citation)) }
        stream.accept(StreamEvent.SignatureDelta(5, "sig"))
        stream.accept(StreamEvent.ThinkingDelta(5, " more"))
        stream.accept(StreamEvent.TextDelta(2, "c"))
        time += 1500L
        stream.accept(StreamEvent.BlockStop(5))
        time += 500L
        stream.accept(StreamEvent.BlockStop(5))
        stream.accept(StreamEvent.BlockStart(9, ReplyBlock.Text(text = "d")))
        val final = stream.complete()
        assertEquals("ab", checkpoint.content)
        assertEquals("plan", checkpoint.reasoning)
        assertTrue((checkpoint.blocks[1] as ReplyBlock.Text).citations.isEmpty())
        assertEquals(2, checkpoint.blocks.size)
        assertEquals("abcd", final.content)
        assertEquals("plan more", final.reasoning)
        assertEquals(1.5, final.thinkingSeconds!!, 0.00001)
        assertEquals(result, final.blocks[1])
        assertEquals("sig", (final.blocks.first() as ReplyBlock.Thinking).signature)
        assertEquals(listOf(citation), (final.blocks[2] as ReplyBlock.Text).citations)
        assertEquals(initial.parentId, final.parentId)
        assertEquals(initial.id, final.id)
        assertEquals(ReplyStatus.DONE, final.status)
    }

    /**
     * 验证对旧版纯文本前缀消息发起续写时，未收到新文本前拒绝完成，收到新增思考与正文后无缝拼接、处理 `DisablePrefix` 并准确合并历史与续写阶段 Token 用量。
     */
    @Test fun legacyContinuationKeepsUnblockedPrefixAndRequiresNewText() {
        val previous = MessageTokenUsage(inputTokens = 70, outputTokens = 50)
        val stream = LiveReply(initial.copy(content = "old", reasoning = "prior"), ChatSession(compactionsUpdatedAt = 12), previous)
        stream.accept(StreamEvent.Usage(11, null, 5))
        assertTrue(runCatching { stream.complete(continuing = true) }.exceptionOrNull() is AiStreamException)
        stream.accept(StreamEvent.ThinkingDelta(0, "new thought"))
        stream.accept(StreamEvent.TextDelta(1, " answer"))
        repeat(2) { stream.accept(StreamEvent.Usage(null, 2)) }
        stream.accept(StreamEvent.Meta(title = " name ", stopReason = "end_turn"))
        stream.accept(StreamEvent.DisablePrefix)
        val reply = stream.complete(continuing = true)
        assertEquals("name", stream.title)
        assertEquals("old answer", reply.content)
        assertEquals("prior\nnew thought", reply.reasoning)
        assertFalse(reply.prefixEnabled)
        assertEquals(81, reply.usage?.inputTokens)
        assertEquals(11, reply.usage?.contextInputTokens)
        assertEquals(52, reply.usage?.outputTokens)
        assertEquals(5, reply.usage?.cachedInputTokens)
        assertEquals(12L, reply.usage?.contextVersion)
    }

    /**
     * 验证模型返回 `stopReason = refusal` 时，终态消息自动抹除流式阶段已收到的半截正文与思考推理，仅保留 `isTemplate = true` 系统提示块且标记不可续写。
     */
    @Test fun rejectedReplyHidesPartialTextAndThinkingButPreservesTemplate() {
        val template = ReplyBlock.Text(text = "system notice", isTemplate = true)
        val stream = LiveReply(initial.copy(blocks = listOf(template)), null)
        stream.accept(StreamEvent.TextDelta(2, "partial"))
        stream.accept(StreamEvent.ThinkingDelta(3, "thought"))
        stream.accept(StreamEvent.Meta(stopReason = "refusal"))
        val final = stream.complete()
        assertTrue(final.reasoning.isEmpty())
        assertFalse(final.fullTextContent.contains("partial"))
        assertEquals(template, final.blocks.first())
        assertNull(final.thinkingSeconds)
        assertFalse(final.canContinueReply)
    }

    /**
     * 验证 `LiveReplyDelivery` 在节流延迟窗口内一旦检测到轮次失效（`current = false`），即使延迟到期或继续收到尾随事件也绝不再向 UI 发布过期帧。
     */
    @Test fun cancellationFenceHoldsEvenWhenATrailingPublishWasScheduled() = runBlocking {
        var current = true
        val reply = LiveReply(initial, null)
        val published = mutableListOf<String>()
        LiveReplyDelivery(reply, false, { current }, { published += it.content }, { error("checkpoint") }, { 0L })
            .collect { consume ->
                consume(StreamEvent.TextDelta(1, "a"))
                consume(StreamEvent.TextDelta(1, "b"))
                current = false
                delay(70L)
                consume(StreamEvent.TextDelta(1, "stale"))
            }
        assertEquals(listOf("a"), published)
        assertEquals("ab", reply.snapshot().content)
    }

    /**
     * 验证跨时间/字符阈值落盘的中间检查点不会被后续增量原地修改，且流异常中断时 `LiveReply` 完整保留直至断流前最后一刻的部分输出。
     */
    @Test fun checkpointIsImmutableAfterNewDeltaAndAnInterruptedStreamKeepsPartialOutput() = runBlocking {
        var time = 0L
        val checkpoints = mutableListOf<ChatMessage>()
        val reply = LiveReply(initial, null)
        val delivery = LiveReplyDelivery(reply, true, { true }, {}, { checkpoints.add(it) }, { time })
        val failure = runCatching {
            delivery.collect<Unit> { consume ->
                consume(StreamEvent.Meta(title = "intro"))
                time += 1501L
                consume(StreamEvent.TextDelta(1, "x".repeat(600)))
                consume(StreamEvent.TextDelta(1, "last"))
                throw AiStreamException("interrupted")
            }
        }.exceptionOrNull()
        assertTrue(failure is AiStreamException)
        assertEquals(600, checkpoints.single().content.length)
        assertTrue(reply.snapshot().content.endsWith("last"))
        assertTrue(reply.received)
    }
}
