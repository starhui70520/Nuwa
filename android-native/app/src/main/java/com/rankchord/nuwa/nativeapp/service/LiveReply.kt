package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.MessageTokenUsage
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent

/**
 * 模块职责：普通单聊与续写（Continuation）流式回复的单线程状态归约器（Stream Reducer）。
 * 调用链与依赖：由聊天流式接收器持有并配合 [LiveReplyDelivery] 节流输出不可变快照；依赖 [RequestUsage] 汇总多帧 Token 用量。
 * 核心约束与容错边界：
 * 1. 索引槽位与展示顺序解耦：服务端事件按 `event.index` 定位 `byIndex` 中的可变 [Slot] 缓冲，即使迟到的工具调用块通过 `PrependToolBlocks` 插入到首段正文之前，既有文本/思考槽位的下标映射依然稳定不漂移。
 * 2. 不可变快照隔离：[snapshot] 每次冻结各 `Slot` 的 `StringBuilder` 生成全新不可变 [ChatMessage]，绝不向 Compose UI 或后台 SQLite 检查点暴露可变字符缓冲。
 * 3. 续写与安全拒答守卫：[complete] 在 `stopReason == "refusal"` 时剥离未完成思考并替换为统一温和拒答文案；在续写模式（`continuing = true`）下若未实际追加任何非空白新字符则视为无效回复报错。
 */
internal class LiveReply(
    initial: ChatMessage,
    session: ChatSession?,
    previous: MessageTokenUsage? = null,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private class Slot(var value: ReplyBlock) {
        private var buffer: StringBuilder? = null

        fun append(delta: String) {
            val builder = buffer ?: StringBuilder(when (val block = value) {
                is ReplyBlock.Text -> block.text
                is ReplyBlock.Thinking -> block.text
                else -> error("Unexpected delta for a tool block")
            }).also { buffer = it }
            builder.append(delta)
        }

        fun freeze(): ReplyBlock {
            val text = buffer?.toString() ?: return value
            return when (val block = value) {
                is ReplyBlock.Text -> block.copy(text = text)
                is ReplyBlock.Thinking -> block.copy(text = text)
                else -> block
            }
        }
    }

    private val usage = RequestUsage(session, previous)
    private var base = initial
    private val display = mutableListOf<Slot>()
    private val byIndex = mutableMapOf<Int, Slot>()
    var title: String? = null
        private set
    var characters = initial.content.length + initial.reasoning.length
        private set
    var received = false
        private set
    var appendedText = false
        private set

    init {
        // Older imports may have an answer and no block representation at all.
        if (initial.reasoning.isNotEmpty() && initial.blocks.none { it is ReplyBlock.Thinking && it.text.isNotEmpty() }) {
            display.add(Slot(ReplyBlock.Thinking(text = initial.reasoning)))
        }
        for (block in initial.blocks) display.add(Slot(block))
        if (initial.content.isNotEmpty() && initial.blocks.none { it is ReplyBlock.Text && it.text.isNotEmpty() }) {
            display.add(Slot(ReplyBlock.Text(text = initial.content)))
        }
    }

    private fun add(index: Int, block: ReplyBlock): Slot {
        val slot = Slot(block)
        display.add(slot)
        byIndex[index] = slot
        return slot
    }

    /** 消费单条模型流式增量事件并原地更新对应槽位缓冲或消息级元数据。 */
    fun accept(event: StreamEvent) {
        received = true
        when (event) {
            is StreamEvent.BlockStart -> {
                add(event.index, event.block)
                when (val block = event.block) {
                    is ReplyBlock.Text -> textAdded(block.text)
                    is ReplyBlock.Thinking -> characters += block.text.length
                    else -> Unit
                }
            }
            is StreamEvent.PrependToolBlocks -> {
                val pos = display.indexOfFirst { it.value is ReplyBlock.Text }
                display.addAll(if (pos == -1) display.size else pos, event.blocks.map(::Slot))
            }
            is StreamEvent.TextDelta -> {
                val slot = byIndex[event.index]?.takeIf { it.value is ReplyBlock.Text }
                    ?: add(event.index, ReplyBlock.Text())
                slot.append(event.text)
                textAdded(event.text)
            }
            is StreamEvent.ThinkingDelta -> {
                val slot = byIndex[event.index]?.takeIf { it.value is ReplyBlock.Thinking }
                    ?: add(event.index, ReplyBlock.Thinking(startedAtMs = clock()))
                slot.append(event.text)
                characters += event.text.length
            }
            is StreamEvent.SignatureDelta -> {
                val slot = byIndex[event.index] ?: return
                val prior = slot.value as? ReplyBlock.Thinking ?: return
                slot.value = prior.copy(signature = prior.signature.orEmpty() + event.signature)
            }
            is StreamEvent.CitationDelta -> {
                val slot = byIndex[event.index] ?: return
                val prior = slot.value as? ReplyBlock.Text ?: return
                if (prior.citations.none { it.url == event.citation.url }) {
                    slot.value = prior.copy(citations = prior.citations + event.citation)
                }
            }
            is StreamEvent.BlockStop -> endThinking(event.index)
            is StreamEvent.Usage -> base = base.copy(usage = usage.accept(event))
            is StreamEvent.Meta -> {
                if (event.stopReason != null) base = base.copy(stopReason = event.stopReason)
                event.title?.trim()?.takeIf(String::isNotEmpty)?.let { title = it }
            }
            StreamEvent.DisablePrefix -> base = base.copy(prefixEnabled = false)
        }
    }

    private fun textAdded(text: String) {
        if (!appendedText && text.isNotBlank()) appendedText = true
        characters += text.length
    }

    private fun endThinking(index: Int) {
        val slot = byIndex[index] ?: return
        val prior = slot.value as? ReplyBlock.Thinking ?: return
        if (prior.endedAtMs != null) return
        val time = clock()
        val elapsed = prior.startedAtMs?.let { ((time - it) / 1000.0).coerceAtLeast(0.1) }
        slot.value = prior.copy(endedAtMs = time, elapsedSeconds = elapsed ?: prior.elapsedSeconds)
        val seconds = display.sumOf { (it.value as? ReplyBlock.Thinking)?.elapsedSeconds ?: 0.0 }
        base = base.copy(thinkingSeconds = seconds.takeIf { it > 0.0 } ?: base.thinkingSeconds)
    }

    /** 将流式回复收敛为 `DONE` 终态消息：处理安全拒答替换，并校验非 `max_tokens` 场景下正文非空及续写确有新增文本。 */
    fun complete(value: ChatMessage = snapshot(), continuing: Boolean = false): ChatMessage {
        if (value.stopReason == "refusal") {
            val kept = value.blocks.filter { it is ReplyBlock.Text && it.isTemplate }
            val text = "你好，这个问题我暂时无法回答，让我们换个话题再聊聊吧。"
            return value.copy(
                content = text, reasoning = "", blocks = kept + ReplyBlock.Text(text = text),
                thinkingSeconds = null, status = ReplyStatus.DONE, errorMessage = null,
            )
        }
        if ((continuing && !appendedText) ||
            (value.fullTextContent.isBlank() && value.stopReason != "max_tokens")
        ) throw AiStreamException("未收到可用的回复正文")
        return value.copy(status = ReplyStatus.DONE, errorMessage = null)
    }

    /** 冻结所有槽位可变缓冲并同步聚合 `content` 与 `reasoning` 字段，生成线程安全的流式 `STREAMING` 快照。 */
    fun snapshot(): ChatMessage {
        val frozen = base.copy(blocks = display.map { it.freeze() }, status = ReplyStatus.STREAMING)
        return frozen.copy(content = frozen.fullTextContent, reasoning = frozen.fullThinkingContent)
    }
}
