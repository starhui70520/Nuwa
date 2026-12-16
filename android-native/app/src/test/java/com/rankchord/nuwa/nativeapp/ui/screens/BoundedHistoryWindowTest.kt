package com.rankchord.nuwa.nativeapp.ui.screens

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BoundedHistoryWindowTest {
    private fun verify(total: Int, window: ChatHistoryWindowRange) {
        assertEquals(total, window.total)
        assertEquals(window.startIndex, window.hiddenBefore)
        assertEquals(total - window.endIndexExclusive, window.hiddenAfter)
        assertEquals(total, window.hiddenBefore + window.size + window.hiddenAfter)
        assertTrue(window.startIndex >= 0 && window.endIndexExclusive <= total)
        assertTrue(window.size in (if (total == 0) 0 else 1)..minOf(total, MAX_PROJECTED_MESSAGES))
    }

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
