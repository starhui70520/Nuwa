package com.rankchord.nuwa.nativeapp.ui.components

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 覆盖消息裁剪复制纯函数工具（[MessageTextSelectionHelper]）的核心边界用例：
 * 1. 选区越界裁剪、反向坐标规整及 UTF-16 代理对边界安全保护；
 * 2. 空行分段与单换行降级拆分，及按原文顺序合并选定段落。
 */
class MessageTextSelectionHelperTest {
    @Test
    fun extractRangeHandlesReversedBoundsAndSurrogatePairs() {
        val sample = "你好😀世界"
        assertEquals("你好", MessageTextSelectionHelper.extractRange(sample, 0, 2))
        assertEquals("你好", MessageTextSelectionHelper.extractRange(sample, 2, 0))
        assertEquals("", MessageTextSelectionHelper.extractRange(sample, 2, 2))
        assertEquals(sample, MessageTextSelectionHelper.extractRange(sample, -10, 999))

        // Emoji '😀' occupies UTF-16 indices 2..3; splitting mid-surrogate at index 3 must snap safely.
        assertEquals("😀", MessageTextSelectionHelper.extractRange(sample, 2, 3))
        assertEquals("😀世界", MessageTextSelectionHelper.extractRange(sample, 3, sample.length))
        assertEquals(5, MessageTextSelectionHelper.characterCount(sample))
    }

    @Test
    fun splitAndJoinBlocksPreserveDocumentOrderAndSeparator() {
        val multiPara = "第一段\r\n含续行\r\n\r\n第二段\n   \n第三段"
        val blocks = MessageTextSelectionHelper.splitSelectableBlocks(multiPara)
        assertEquals(listOf("第一段\n含续行", "第二段", "第三段"), blocks.items)
        assertEquals("\n\n", blocks.separator)
        assertEquals(
            "第一段\n含续行\n\n第三段",
            MessageTextSelectionHelper.joinSelectedBlocks(blocks, setOf(2, 0, -1, 99)),
        )

        val multiLine = "条目一\n条目二\n条目三"
        val lineBlocks = MessageTextSelectionHelper.splitSelectableBlocks(multiLine)
        assertEquals(listOf("条目一", "条目二", "条目三"), lineBlocks.items)
        assertEquals("\n", lineBlocks.separator)
        assertEquals("条目二\n条目三", MessageTextSelectionHelper.joinSelectedBlocks(lineBlocks, setOf(2, 1)))

        val single = MessageTextSelectionHelper.splitSelectableBlocks("   单句消息   ")
        assertEquals(listOf("单句消息"), single.items)
        assertEquals(emptyList<String>(), MessageTextSelectionHelper.splitSelectableBlocks("   \n  ").items)
    }
}
