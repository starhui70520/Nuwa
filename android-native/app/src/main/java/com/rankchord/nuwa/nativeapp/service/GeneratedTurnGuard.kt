package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import com.rankchord.nuwa.nativeapp.network.StreamEvent

/** The next model stage, card, or memory must be based on a complete, non-template answer. */
internal class GeneratedTurnGuard {
    private var finished = false
    private var invalid = false

    fun accept(event: StreamEvent) {
        when (event) {
            is StreamEvent.BlockStart -> if ((event.block as? ReplyBlock.Text)?.isTemplate == true) invalid = true
            is StreamEvent.Meta -> event.stopReason?.let {
                if (it in success) finished = true else invalid = true
            }
            else -> Unit
        }
    }

    fun requireComplete(text: CharSequence) {
        if (!finished || invalid || text.isBlank()) {
            throw AiStreamException("本阶段未收到完整有效的回复，已停止后续处理", kind = AiFailureKind.InterruptedStream)
        }
    }

    companion object {
        private val success = setOf("end_turn", "stop_sequence", "stop")

        /** Older complete messages have no stop reason. Do not fragment failed pairs for extraction. */
        fun dialogue(messages: List<ChatMessage>): List<ChatMessage> = ContextCompaction.contextRounds(messages)
            .filter { (question, reply) ->
                question.status == ReplyStatus.DONE && question.fullTextContent.isNotBlank() &&
                    reply.status == ReplyStatus.DONE && reply.fullTextContent.isNotBlank() &&
                    (reply.stopReason == null || reply.stopReason in success)
            }.flatMap { listOf(it.question, it.reply) }
    }
}
