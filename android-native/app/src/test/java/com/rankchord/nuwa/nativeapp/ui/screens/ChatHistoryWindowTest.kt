package com.rankchord.nuwa.nativeapp.ui.screens

import org.junit.Assert.assertEquals
import org.junit.Test

class ChatHistoryWindowTest {

    @Test
    fun emptySessionReturnsZeroRange() {
        val r = computeHistoryWindow(totalCount = 0, tailAnchored = true, tailVisibleCount = 60, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(0, 0, 0, 0), r)
    }

    @Test
    fun smallSessionShowsAllInBothModes() {
        val tail = computeHistoryWindow(totalCount = 24, tailAnchored = true, tailVisibleCount = 60, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(0, 24, 0, 0), tail)

        val head = computeHistoryWindow(totalCount = 24, tailAnchored = false, tailVisibleCount = 60, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(0, 24, 0, 0), head)
    }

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

    @Test
    fun expandingPastTotalCountClampsCleanly() {
        val tailFull = computeHistoryWindow(totalCount = 150, tailAnchored = true, tailVisibleCount = 240, headVisibleCount = 60)
        assertEquals(ChatHistoryWindowRange(0, 150, 0, 0), tailFull)

        val headFull = computeHistoryWindow(totalCount = 150, tailAnchored = false, tailVisibleCount = 60, headVisibleCount = 240)
        assertEquals(ChatHistoryWindowRange(0, 150, 0, 0), headFull)
    }
}
