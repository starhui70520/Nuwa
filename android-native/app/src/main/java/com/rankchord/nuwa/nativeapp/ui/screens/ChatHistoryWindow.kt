package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.viewmodel.ActiveTimeline
import kotlinx.coroutines.flow.first

internal const val HISTORY_PAGE_SIZE = 40
internal const val MAX_PROJECTED_MESSAGES = HISTORY_PAGE_SIZE * 3

internal data class ChatHistoryWindowRange(
    val startIndex: Int,
    val endIndexExclusive: Int,
    val hiddenBefore: Int,
    val hiddenAfter: Int,
) {
    val size: Int get() = endIndexExclusive - startIndex
    val total: Int get() = endIndexExclusive + hiddenAfter

    /** Keep both the page being read and an overlap when the other end is trimmed. */
    fun page(earlier: Boolean): ChatHistoryWindowRange {
        if (if (earlier) hiddenBefore == 0 else hiddenAfter == 0) return this
        val from = if (earlier) (startIndex - HISTORY_PAGE_SIZE).coerceAtLeast(0) else startIndex
        val to = if (earlier) endIndexExclusive else endIndexExclusive + minOf(hiddenAfter, HISTORY_PAGE_SIZE)
        val start = if (earlier) from else maxOf(from, to - MAX_PROJECTED_MESSAGES)
        val end = if (earlier) from + minOf(to - from, MAX_PROJECTED_MESSAGES) else to
        return ChatHistoryWindowRange(start, end, start, total - end)
    }
}

internal fun computeHistoryWindow(
    totalCount: Int,
    tailAnchored: Boolean,
    tailVisibleCount: Int,
    headVisibleCount: Int,
    customStartIndex: Int? = null,
    customEndIndexExclusive: Int? = null,
): ChatHistoryWindowRange {
    if (totalCount <= 0) return ChatHistoryWindowRange(0, 0, 0, 0)
    if (customStartIndex != null && customEndIndexExclusive != null) {
        val from = customStartIndex.coerceIn(0, totalCount - 1)
        val to = customEndIndexExclusive.coerceIn(from + 1, totalCount)
        return ChatHistoryWindowRange(from, to, from, totalCount - to)
    }
    val count = (if (tailAnchored) tailVisibleCount else headVisibleCount).coerceIn(1, totalCount)
    val start = if (tailAnchored) totalCount - count else 0
    return ChatHistoryWindowRange(start, start + count, start, totalCount - start - count)
}

/** A null start follows appended messages. An absolute start keeps a history page in place. */
private data class WindowPosition(val start: Int? = null, val count: Int = HISTORY_PAGE_SIZE) {
    fun range(total: Int) = computeHistoryWindow(
        totalCount = total, tailAnchored = start == null,
        tailVisibleCount = count, headVisibleCount = count,
        customStartIndex = start, customEndIndexExclusive = start?.let { it + count },
    )

    companion object {
        fun center(index: Int, total: Int): WindowPosition {
            if (total <= HISTORY_PAGE_SIZE) return WindowPosition()
            val start = (index - HISTORY_PAGE_SIZE / 2).coerceIn(0, total - HISTORY_PAGE_SIZE)
            return if (start + HISTORY_PAGE_SIZE == total) WindowPosition() else WindowPosition(start)
        }
    }
}

@Stable
internal class ChatHistoryWindowState(openingTimeline: ActiveTimeline?, openingTarget: String?) {
    // Select the initial static page before composing a distant search result.
    private val openingIndex = if (openingTarget != null && openingTimeline != null &&
        openingTimeline.messages.size > HISTORY_PAGE_SIZE && !openingTimeline.messages.last().isStreaming
    ) {
        openingTimeline.messages.indexOfFirst { it.id == openingTarget }
    } else -1
    private var position by mutableStateOf(
        if (openingIndex >= 0 && openingTimeline != null &&
            openingIndex < openingTimeline.messages.size - HISTORY_PAGE_SIZE
        ) WindowPosition.center(openingIndex, openingTimeline.messages.size) else WindowPosition(),
    )
    private var committed by mutableStateOf<ChatHistoryWindowRange?>(null)
    var isProgrammaticJumping by mutableStateOf(false)
    var positionedToken: Long? = null
    val followsTail: Boolean get() = position.start == null

    fun jumpIndex(messages: List<ChatMessage>, targetId: String): Int {
        if (openingIndex >= 0 && messages.getOrNull(openingIndex)?.id == targetId) return openingIndex
        return messages.indexOfFirst { it.id == targetId }
    }

    fun range(total: Int) = position.range(total)

    fun onComposed(range: ChatHistoryWindowRange) {
        committed = range
    }

    fun page(from: ChatHistoryWindowRange, earlier: Boolean): ChatHistoryWindowRange? {
        if (isProgrammaticJumping || from != range(from.total)) return null
        val next = from.page(earlier)
        if (next == from) return null
        position = WindowPosition(next.startIndex.takeUnless { next.hiddenAfter == 0 }, next.size)
        return next
    }

    suspend fun jumpToHead(total: Int) = move(WindowPosition(0), total)
    suspend fun jumpToTail(total: Int) = move(WindowPosition(), total)
    suspend fun jumpToHit(index: Int, total: Int) = move(WindowPosition.center(index, total), total)

    private suspend fun move(target: WindowPosition, total: Int) {
        val desired = target.range(total)
        position = target
        // A reply can still be streaming while its previous text is being searched.
        // No new composition or token is required if this exact range is already present.
        snapshotFlow {
            val current = committed
            current == desired || position != target || (current != null && current.total != total)
        }.first { it }
    }
}
