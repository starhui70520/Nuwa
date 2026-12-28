package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.ui.text.TextRange
import org.junit.Assert.*
import org.junit.Test

class SelectionDocumentTest {
    private fun document(vararg pieces: Pair<MessagePiece, String>) =
        SelectionDocument("a_msg", linkedMapOf(*pieces))

    @Test fun dragAcrossParagraphsUsesReadingOrderAndSkipsOtherBlocks() {
        val first = MessagePiece(0)
        val second = MessagePiece(1)
        val third = MessagePiece(2)
        val doc = document(second to "带件外套", third to "下一站", first to "去灯塔")
        val range = TextRange(7, 1)
        assertEquals("灯塔\n\n带件", doc.copy(range))
        assertEquals(TextRange(1, 3), doc.intersection(first, range))
        assertEquals(TextRange(0, 2), doc.intersection(second, range))
        assertNull(doc.intersection(third, range))
    }

    @Test fun twoEqualParagraphsHaveIndependentHandles() {
        val first = MessagePiece(0)
        val last = MessagePiece(3)
        val doc = document(first to "同一段", last to "同一段")
        val range = TextRange(5, 8)
        assertNull(doc.intersection(first, range))
        assertEquals(TextRange(0, 3), doc.intersection(last, range))
        assertEquals("同一段", doc.copy(range))
    }

    @Test fun fullSelectionIncludesVirtualizedMiddleParagraphs() {
        val doc = SelectionDocument("a_msg", (0..105).associate { MessagePiece(it) to "地点 $it" })
        assertEquals((0..105).joinToString("\n\n") { "地点 $it" }, doc.copy(TextRange(0, doc.text.length)))
        assertEquals(TextRange(0, 6), doc.intersection(MessagePiece(105), TextRange(0, doc.text.length)))
    }

    @Test fun tableCellsAreTabSeparatedAndNewRowsUseNewlines() {
        val doc = document(
            MessagePiece(2, 1, 1) to "17:30",
            MessagePiece(2, 0, 1) to "时间",
            MessagePiece(2, 1, 0) to "灯塔",
            MessagePiece(2, 0, 0) to "地点",
        )
        assertEquals("地点\t时间\n灯塔\t17:30", doc.copy(TextRange(0, doc.text.length)))
        assertEquals(TextRange(3, 5), doc.bounds(MessagePiece(2, 0, 1)))
    }

    @Test fun rotationFindsTheSelectedBlockEvenWithRepeatedText() {
        val doc = document(MessagePiece(0) to "灯塔", MessagePiece(2) to "灯塔")
        assertEquals(0, doc.blockAt(1))
        assertEquals(2, doc.blockAt(4))
        assertNull(doc.blockAt(doc.text.length))
    }

    @Test fun handlesDoNotSplitSurrogatePairs() {
        val doc = document(MessagePiece(0) to "去🌊看海")
        assertEquals("🌊", doc.copy(TextRange(2, 3)))
        assertEquals("🌊", doc.copy(TextRange(1, 2)))
        assertEquals("", doc.copy(TextRange(2, 2)))
    }

    @Test fun copyIncludesCodeButDropsPlaceholderCharacters() {
        val doc = document(MessagePiece(0) to "用\u200950mm\u2009\uFFFC拍灯塔")
        assertEquals("用50mm拍灯塔", doc.copy(TextRange(0, doc.text.length)))
    }
}
