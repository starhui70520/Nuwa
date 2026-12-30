package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.data.SearchTokenizer
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode

/**
 * 模块职责：全文检索跳转至聊天时间线时的最优目标块定位、思考折叠自动展开判定及视口居中像素偏移计算器。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen` 在处理侧边栏搜索命中跳转（`pendingJumpMessageId` / `pendingJumpQuery`）时调用本模块纯函数。
 * - 下游依赖：复用 `SearchTokenizer` 归一化分词子句，在虚拟化扁平行列表 `List<ChatListRow>` 中精确寻址到命中段落所在的子行索引。
 *
 * 定位优先级与软键盘过渡约束：
 * - 优先级规则：目标消息正文全子句匹配 > 正文部分子句匹配 > 已展开思考块匹配 > 用户气泡/首块正文兜底 > 消息头部/尾部兜底。
 * - [shouldExpandSearchThought]：仅当搜索词未命中回复正文但完整命中思考过程时，才自动临时展开该条回复的思考区域，避免无谓撑开长思考干扰阅读。
 * - `searchViewportHeight` 将底部插入高度上限钳制在 180dp，防止侧边栏搜索软键盘正在收起动画途中把目标行顶偏离屏幕视觉中心。
 */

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

/** 在扁平化时间线行列表中为目标消息 `targetId` 与检索词子句 `clauses` 查找最精确匹配的 `LazyColumn` 行下标。 */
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

/** 判断搜索跳转命中某条助手消息时，是否需要因其正文未命中而思考过程命中来自动展开思考折叠区。 */
internal fun shouldExpandSearchThought(
    message: ChatMessage,
    clauses: List<String>,
    alwaysExpandThinking: Boolean,
    modeOverride: ThinkingDisplayMode?,
): Boolean = clauses.isNotEmpty() && !alwaysExpandThinking &&
    message.replyEdit == null && message.reasoning.isNotEmpty() && modeOverride != ThinkingDisplayMode.EXPANDED &&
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
