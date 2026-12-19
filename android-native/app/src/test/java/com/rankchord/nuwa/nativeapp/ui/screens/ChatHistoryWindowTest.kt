package com.rankchord.nuwa.nativeapp.ui.screens

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 历史消息首尾锚定窗口纯函数（`computeHistoryWindow`）单元测试。
 *
 * - 模块职责：验证 `computeHistoryWindow` 在空会话、小规模全量展示、1,500 轮（3,000 条消息）首尾 O(1) 蛙跳切换与向下扩展，
 *   以及可见配额超出总消息数时的边界钳制逻辑。
 * - 调用链与依赖：作为 `ChatHistoryWindow.kt` 中 `WindowPosition.range` 的底层区间计算基础函数服务于 `ChatScreen`。
 * - 核心约束：
 *   1. `totalCount <= 0` 恒返回全零区间 `(0, 0, 0, 0)`；总消息数小于可见窗口配额时，首锚定与尾锚定模式均完整展示 `[0, totalCount)`。
 *   2. 超长会话在尾锚定与头锚定之间切换时均为 O(1) 区间重定位，且配额超过 `totalCount` 时安全钳制到 `[0, totalCount)` 零越界。
 */
class ChatHistoryWindowTest {

    /**
     * 验证空会话（0 条消息）返回全零窗口范围。
     */
    @Test
    fun emptySessionReturnsZeroRange() {
        val r = computeHistoryWindow(totalCount = 0, tailAnchored = true, tailVisibleCount = 60, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(0, 0, 0, 0), r)
    }

    /**
     * 验证消息总数小于单页窗口容量的短会话在尾锚定与头锚定模式下均全量显示。
     */
    @Test
    fun smallSessionShowsAllInBothModes() {
        val tail = computeHistoryWindow(totalCount = 24, tailAnchored = true, tailVisibleCount = 60, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(0, 24, 0, 0), tail)

        val head = computeHistoryWindow(totalCount = 24, tailAnchored = false, tailVisibleCount = 60, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(0, 24, 0, 0), head)
    }

    /**
     * 验证 3,000 条消息（1,500 轮）超长会话从尾部 `[2940, 3000)` O(1) 跳至头部 `[0, 60)`、向下扩展至 `[0, 180)` 并一键跳回尾部的精确区间计算。
     */
    @Test
    fun ultraScale1500RoundSessionTailToHeadLeapfrogAndBack() {
        // 1,500 rounds = 3,000 messages
        val initialTail = computeHistoryWindow(totalCount = 3000, tailAnchored = true, tailVisibleCount = 60, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(startIndex = 2940, endIndexExclusive = 3000, hiddenBefore = 2940, hiddenAfter = 0), initialTail)

        // Double-tap top bar leaps O(1) directly to Head [0, 60) — Message #1 is at index 0!
        val headLeap = computeHistoryWindow(totalCount = 3000, tailAnchored = false, tailVisibleCount = 60, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(startIndex = 0, endIndexExclusive = 60, hiddenBefore = 0, hiddenAfter = 2940), headLeap)

        // Scrolling down in head mode expands by +60 without shifting top anchor
        val headExpanded = computeHistoryWindow(totalCount = 3000, tailAnchored = false, tailVisibleCount = 60, headVisibleCount = 180)
        assertEquals(ChatHistoryWindowRange(startIndex = 0, endIndexExclusive = 180, hiddenBefore = 0, hiddenAfter = 2820), headExpanded)

        // Tapping scroll-to-bottom FAB leaps O(1) back to Tail [2940, 3000)
        val backToTail = computeHistoryWindow(totalCount = 3000, tailAnchored = true, tailVisibleCount = 60, headVisibleCount = 180)
        assertEquals(ChatHistoryWindowRange(startIndex = 2940, endIndexExclusive = 3000, hiddenBefore = 2940, hiddenAfter = 0), backToTail)
    }

    /**
     * 验证可见数量参数超过总消息数时在首尾两种锚定模式下均干净钳制为完整区间 `[0, 150)`。
     */
    @Test
    fun expandingPastTotalCountClampsCleanly() {
        val tailFull = computeHistoryWindow(totalCount = 150, tailAnchored = true, tailVisibleCount = 240, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(0, 150, 0, 0), tailFull)

        val headFull = computeHistoryWindow(totalCount = 150, tailAnchored = false, tailVisibleCount = 60, headVisibleCount = 240)
        assertEquals(ChatHistoryWindowRange(0, 150, 0, 0), headFull)
    }
}
