package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent

/**
 * 模块职责：多阶段模型生成任务（导演规划、角色卡结构化抽取、长期记忆提炼）的流式终态完整性守卫与干净历史轮次过滤器。
 * 调用链与依赖：被 [DirectorReply] 与 [CharacterCreationService] 调用；依赖 [ContextCompaction.contextRounds]。
 * 核心约束与容错边界：
 * 1. 仅接纳停止原因为 `end_turn`、`stop_sequence` 或 `stop` 且不含模板占位块、非空白的完整模型回复；任何因 `max_tokens` 截断、安全过滤或中途断流产生的不完整输出均在 [requireComplete] 中抛出 `InterruptedStream` 异常，阻断下游污染角色卡或记忆库。
 * 2. [dialogue] 为记忆/角色抽取筛选严格成对的 `DONE` 历史问答（兼容无 `stopReason` 的历史导入消息，剔除用户中途停止 `STOPPED` 或截断的残缺轮次）。
 */
internal class GeneratedTurnGuard {
    private var finished = false
    private var invalid = false

    /** 监控流式事件中的模板块标记与终态 `stopReason`。 */
    fun accept(event: StreamEvent) {
        when (event) {
            is StreamEvent.BlockStart -> if ((event.block as? ReplyBlock.Text)?.isTemplate == true) invalid = true
            is StreamEvent.Meta -> event.stopReason?.let {
                if (it in success) finished = true else invalid = true
            }
            else -> Unit
        }
    }

    /** 断言本轮模型输出已完整合法结束且 [text] 非空白；不满足时抛出 [AiStreamException]。 */
    fun requireComplete(text: CharSequence) {
        if (!finished || invalid || text.isBlank()) {
            throw AiStreamException("本阶段未收到完整有效的回复，已停止后续处理", kind = AiFailureKind.InterruptedStream)
        }
    }

    companion object {
        private val success = setOf("end_turn", "stop_sequence", "stop")

        /** 从消息列表中筛选双方均为 `DONE` 且非模板、非截断的干净问答消息序列供信息抽取使用。 */
        // 记忆提炼只消费真实问答对原文；不把根节点助手开场白拼进用户提问，保持角色视角标注准确。
        fun dialogue(messages: List<ChatMessage>): List<ChatMessage> =
            ContextCompaction.contextRounds(messages, attachOpeningGreeting = false)
            .filter { (question, reply) ->
                question.status == ReplyStatus.DONE && question.fullTextContent.isNotBlank() &&
                    reply.status == ReplyStatus.DONE && reply.fullTextContent.isNotBlank() &&
                    (reply.stopReason == null || reply.stopReason in success)
            }.flatMap { listOf(it.question, it.reply) }
    }
}
