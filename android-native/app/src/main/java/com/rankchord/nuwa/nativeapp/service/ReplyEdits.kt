package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FixedMemory
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyEdit
import com.rankchord.nuwa.nativeapp.model.ReplyStatus

/** In-place edits keep the source ID, all children, creation time, usage and original thoughts.
 * The immutable snapshot also prevents a stale editor from overwriting a newly retried reply.
 */
internal object ReplyEdits {
    data class Draft(
        val sessionId: String,
        val message: ChatMessage,
        val shared: Boolean,
        val hasPinnedCopy: Boolean,
        val disabledSummaries: Set<String>,
    )

    enum class Problem { UNAVAILABLE, TOO_LONG, SUMMARIZED, CHANGED }

    class Blocked(val problem: Problem) : IllegalStateException(problem.name)

    fun eligible(message: ChatMessage): Boolean {
        if (message.role != "assistant" || message.parentId == null || message.status != ReplyStatus.DONE ||
            message.stopReason !in setOf(null, "end_turn", "stop", "stop_sequence") ||
            !message.errorMessage.isNullOrBlank() || message.files.isNotEmpty()) return false
        var body = false
        for (block in message.blocks) when (block) {
            // Text before a thought may be a process step. Never move it into the final answer.
            is ReplyBlock.Thinking -> if (body) return false
            is ReplyBlock.Text -> {
                if (block.isTemplate || block.citations.isNotEmpty()) return false
                if (block.text.isNotEmpty()) body = true
            }
            else -> return false
        }
        return message.fullTextContent.isNotBlank()
    }

    private class Scope(val draft: Draft, val descendants: Set<String>)

    private fun scope(session: ChatSession, target: ChatMessage): Scope {
        if (!session.hasLoadedMessages || session.retryOriginal != null || !eligible(target)) {
            throw Blocked(Problem.UNAVAILABLE)
        }
        if (!ReplyEdit.validText(target.fullTextContent)) throw Blocked(Problem.TOO_LONG)
        val path = session.visibleMessages()
        val index = path.indexOfFirst { it.id == target.id }
        if (index <= 0 || path[index - 1].role != "user" || path[index] != target) throw Blocked(Problem.CHANGED)

        // A sibling continuation may have a summary whose start is on this same path.
        // Index the tree once; never walk the full path once per summary.
        val ancestors = path.subList(0, index).mapTo(hashSetOf()) { it.id }
        val children = session.messages.groupBy { it.parentId }
        val subtree = hashSetOf<String>()
        val pending = ArrayDeque<String>()
        pending.add(target.id)
        var shared = false
        while (pending.isNotEmpty()) {
            val id = pending.removeLast()
            if (!subtree.add(id)) throw Blocked(Problem.CHANGED)
            val following = children[id].orEmpty()
            if (following.size > 1) shared = true
            following.forEach { pending.add(it.id) }
        }
        val affected = session.compactions.orEmpty().filter {
            it.startMessageId in ancestors && it.endMessageId in subtree
        }
        if (affected.any { it.disabled != true }) throw Blocked(Problem.SUMMARIZED)
        val pinned = session.fixedMemories.any { pin ->
            !pin.isDeleted && (pin.kind == FixedMemory.MESSAGE && target.id in pin.sourceMessageIds ||
                pin.kind == FixedMemory.SUMMARY && pin.sourceMessageIds.firstOrNull() in ancestors &&
                pin.sourceMessageIds.lastOrNull() in subtree)
        }
        return Scope(Draft(session.id, target, shared, pinned, affected.mapTo(hashSetOf()) { it.id }), subtree)
    }

    fun begin(session: ChatSession, message: ChatMessage): Draft = scope(session, message).draft

    /** A null value explicitly restores the original. An edit never creates a new generation. */
    fun apply(session: ChatSession, draft: Draft, value: String?, now: Long = System.currentTimeMillis()): ChatSession {
        val current = scope(session, draft.message)
        if (draft != current.draft) throw Blocked(Problem.CHANGED)
        val message = draft.message
        val previous = message.replyEdit
        val original = if (previous == null) message.fullTextContent else previous.original
        val text = value ?: previous?.original ?: throw Blocked(Problem.UNAVAILABLE)
        require(ReplyEdit.validText(text))
        if (text == message.fullTextContent && value != null) return session
        val edit = if (text == original) null else ReplyEdit(now, original)
        val textBlock = message.blocks.filterIsInstance<ReplyBlock.Text>().firstOrNull()
        val blocks = if (message.blocks.isEmpty()) emptyList() else
            message.blocks.filterIsInstance<ReplyBlock.Thinking>() + (textBlock?.copy(text = text) ?: ReplyBlock.Text(text = text))
        val corrected = message.copy(content = text, blocks = blocks, replyEdit = edit)
        val changed = session.messages.map { node ->
            when {
                node.id == message.id -> corrected
                node.id !in current.descendants -> node
                else -> {
                    // A cached recall can include the old body. Retain billing, invalidate only
                    // the estimate measured against that older context.
                    val usage = node.usage
                    if (node.recalledMemory == null && usage?.measuredInput == null) node else node.copy(
                        recalledMemory = null,
                        usage = usage?.copy(contextInputTokens = null, contextVersion = usage.contextVersion ?: 0L),
                    )
                }
            }
        }
        val stale = draft.disabledSummaries
        return session.copy(
            messages = changed, updatedAt = maxOf(now, session.updatedAt),
            compactions = if (stale.isEmpty()) session.compactions else session.compactions?.filterNot { it.id in stale },
            compactionsUpdatedAt = if (stale.isEmpty()) session.compactionsUpdatedAt else now,
        )
    }
}
