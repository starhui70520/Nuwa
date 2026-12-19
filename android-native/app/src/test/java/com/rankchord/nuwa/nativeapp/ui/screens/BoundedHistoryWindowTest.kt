package com.rankchord.nuwa.nativeapp.ui.screens

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 有界滑动历史消息窗口状态机（`ChatHistoryWindowState` / `ChatHistoryWindowRange`）单元测试。
 *
 * - 模块职责：验证超大历史会话（最高 300,001 条消息）的双向分页加载（单页 `HISTORY_PAGE_SIZE = 40`，最大驻留投影窗口 `MAX_PROJECTED_MESSAGES = 120`）、
 *   页间重叠防断层、当前窗口内零重排跳转、搜索命中点交替翻页锚点保持，以及程序化跳转期间的分页互斥保护。
 * - 调用链与依赖：支撑 `ChatScreen` 消息列表虚拟化窗口控制，限制同时进入 `ChatTimelineRows` 投影与 Compose 树的消息上限以防止巨型会话卡顿。
 * - 核心约束：
 *   1. 任意规模下 `hiddenBefore + size + hiddenAfter == total`，且非空会话窗口尺寸恒受控在 `1..min(total, 120)` 之间。
 *   2. 向上或向下翻页修剪远端页时，新旧窗口必须保持交集重叠（无空洞断层），滑回最底部后自动恢复 `followsTail = true` 跟随新消息追加。
 *   3. `isProgrammaticJumping = true` 期间或传入过期分页基准时，`state.page(...)` 必须返回 `null` 以防滚动监听器打断搜索/首尾跳转动画。
 */
class BoundedHistoryWindowTest {
    /** 校验窗口区间的首尾索引、前后隐藏消息计数守恒关系与最大投影容量上限（120 条）。 */
    private fun verify(total: Int, window: ChatHistoryWindowRange) {
        assertEquals(total, window.total)
        assertEquals(window.startIndex, window.hiddenBefore)
        assertEquals(total - window.endIndexExclusive, window.hiddenAfter)
        assertEquals(total, window.hiddenBefore + window.size + window.hiddenAfter)
        assertTrue(window.startIndex >= 0 && window.endIndexExclusive <= total)
        assertTrue(window.size in (if (total == 0) 0 else 1)..minOf(total, MAX_PROJECTED_MESSAGES))
    }

    /**
     * 遍历从 0、1、页边界（39/40/41/79/80/81/119/120/121/159/160/161）直至 300,001 条消息的完整前翻到顶再后翻到底流程，验证全程无空洞且回到底部后自动恢复追尾态。
     */
    @Test
    fun scrollThroughPartialPagesAndBackWithoutHoles() {
        for (count in listOf(0, 1, 39, 40, 41, 79, 80, 81, 119, 120, 121, 159, 160, 161, 4_000, 300_001)) {
            val state = ChatHistoryWindowState(null, null)
            var page = state.range(count)
            verify(count, page)
            for (earlier in listOf(true, false)) {
                while (true) {
                    val next = state.page(page, earlier) ?: break
                    verify(count, next)
                    assertEquals(next, state.range(count))
                    // The loaded boundary always overlaps the next page, including one-message edges.
                    if (earlier) {
                        assertEquals(maxOf(0, page.startIndex - HISTORY_PAGE_SIZE), next.startIndex)
                        assertTrue(next.endIndexExclusive > page.startIndex)
                    } else {
                        assertEquals(minOf(count, page.endIndexExclusive + HISTORY_PAGE_SIZE), next.endIndexExclusive)
                        assertTrue(next.startIndex < page.endIndexExclusive)
                    }
                    assertNull(state.page(page, earlier))
                    page = next
                }
                assertEquals(0, if (earlier) page.hiddenBefore else page.hiddenAfter)
            }
            assertTrue(state.followsTail)
            assertEquals(count + 1, state.range(count + 1).endIndexExclusive)
        }
    }

    /**
     * 验证当目标位置已完全处于当前已组合渲染的窗口范围内时，`jumpToTail`、`jumpToHead` 与 `jumpToHit` 无需等待新一轮布局即可立即完成。
     */
    @Test
    fun jumpWithinTheCurrentWindowNeedsNoNewTokenOrLayout() = runBlocking {
        val state = ChatHistoryWindowState(null, null)
        val current = state.range(23)
        state.onComposed(current)
        withTimeout(1_000) {
            state.jumpToTail(23)
            state.jumpToHead(23)
            assertFalse(state.followsTail)
            state.jumpToHit(5, 23)
            assertTrue(state.followsTail)
        }
    }

    /**
     * 验证围绕居中搜索命中窗口连续 1,001 次交错向上/向下翻页时，相邻窗口始终保持重叠且严格满足容量守恒不变量。
     */
    @Test
    fun moveAlternatelyAcrossACenteredSearchHitWithoutDroppingTheAnchor() {
        val count = 4_000
        var range = ChatHistoryWindowRange(1_980, 2_020, 1_980, 1_980)
        for (i in 0..1000) {
            val earlier = i % 5 < 3
            val next = range.page(earlier)
            verify(count, next)
            assertTrue(next.startIndex < range.endIndexExclusive && next.endIndexExclusive > range.startIndex)
            range = next
        }
    }

    /**
     * 验证 `isProgrammaticJumping` 置位期间拒绝一切滚动触发的分页请求，解除后仅接受基于最新当前窗口的单次有效翻页。
     */
    @Test
    fun pageRequestsCannotInterruptAJumpOrModifyItsWindow() {
        val state = ChatHistoryWindowState(null, null)
        val tail = state.range(4_000)
        state.isProgrammaticJumping = true
        assertNull(state.page(tail, earlier = true))
        assertEquals(tail, state.range(4_000))
        state.isProgrammaticJumping = false
        val moved = checkNotNull(state.page(tail, earlier = true))
        assertNull(state.page(tail, earlier = true))
        assertEquals(moved, state.range(4_000))
    }
}
