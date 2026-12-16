package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.data.SearchTokenizer
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode

private fun nuwaMdBlockSearchText(block: NuwaMdBlock): String = when (block) {
    is NuwaMdBlock.Heading -> block.text
    is NuwaMdBlock.Paragraph -> block.text
    is NuwaMdBlock.Blockquote -> block.text
    is NuwaMdBlock.ListItem -> block.text
    is NuwaMdBlock.Code -> block.code
    is NuwaMdBlock.MathBlock -> block.formula
    is NuwaMdBlock.Table -> buildString {
        for (h in block.headers) {
            append(h).append(' ')
        }
        for (r in block.rows) {
            for (cell in r) {
                append(cell).append(' ')
            }
        }
    }
    NuwaMdBlock.Divider -> ""
}

/** An exact match wins over an earlier partial match in the same kind of content. */
private inline fun List<ChatListRow>.bestClauseMatch(
    clauses: List<String>,
    textOf: (ChatListRow) -> String?,
): Int {
    var partial = -1
    forEachIndexed { index, row ->
        val raw = textOf(row) ?: return@forEachIndexed
        val text = SearchTokenizer.normalizeForMatch(raw)
        if (raw.isNotEmpty() && clauses.all { it in text }) return index
        if (partial < 0 && clauses.any { it in text }) partial = index
    }
    return partial
}

internal fun findBestSearchJumpRowIndex(
    rows: List<ChatListRow>,
    targetId: String,
    clauses: List<String>,
): Int {
    if (clauses.isNotEmpty()) {
        // Even a partial answer match takes priority over a match in expanded reasoning.
        val answer = rows.bestClauseMatch(clauses) { row ->
            when {
                row is ChatListRow.AssistantBlock && row.messageId == targetId -> nuwaMdBlockSearchText(row.block)
                row is ChatListRow.CharacterBubble && row.message.id == targetId -> row.text
                else -> null
            }
        }
        if (answer >= 0) return answer
        val thought = rows.bestClauseMatch(clauses) { row ->
            if (row is ChatListRow.AssistantThoughtBlock && row.messageId == targetId) {
                nuwaMdBlockSearchText(row.block)
            } else null
        }
        if (thought >= 0) return thought
    }

    // Keep the answer in view when there is no clause match or reasoning is collapsed.
    val firstUserOrAnswer = rows.indexOfFirst { row ->
        (row is ChatListRow.User && row.message.id == targetId) ||
            (row is ChatListRow.AssistantBlock && row.messageId == targetId) ||
            (row is ChatListRow.CharacterBubble && row.message.id == targetId)
    }
    if (firstUserOrAnswer >= 0) return firstUserOrAnswer

    return rows.indexOfFirst { row ->
        when (row) {
            is ChatListRow.AssistantHeader -> row.message.id == targetId
            is ChatListRow.AssistantThoughtBlock -> row.messageId == targetId
            is ChatListRow.AssistantFooter -> row.message.id == targetId
            else -> false
        }
    }
}

internal fun shouldExpandSearchThought(
    message: ChatMessage,
    clauses: List<String>,
    alwaysExpandThinking: Boolean,
    modeOverride: ThinkingDisplayMode?,
): Boolean = clauses.isNotEmpty() && !alwaysExpandThinking &&
    message.reasoning.isNotEmpty() && modeOverride != ThinkingDisplayMode.EXPANDED &&
    !SearchTokenizer.matchesAllClauses(message.content, clauses) &&
    SearchTokenizer.matchesAllClauses(message.reasoning, clauses)

// Limit the bottom inset while the drawer keyboard is closing so the target stays near the center.
private fun Density.searchViewportHeight(height: Int, top: Int, bottom: Int): Int =
    (height - top - bottom.coerceAtMost(180.dp.roundToPx())).coerceAtLeast(0)

internal fun Density.estimatedSearchOffset(height: Int, top: Int, bottom: Int): Int {
    val usable = searchViewportHeight(height, top, bottom)
    return -(usable * 0.42f).toInt().coerceAtLeast(24.dp.roundToPx())
}

internal fun Density.measuredSearchOffset(height: Int, top: Int, bottom: Int, rowHeight: Int?): Int {
    val usable = searchViewportHeight(height, top, bottom)
    val itemHeight = rowHeight ?: (usable / 6)
    return -((usable - itemHeight) / 2).coerceAtLeast(24.dp.roundToPx())
}
