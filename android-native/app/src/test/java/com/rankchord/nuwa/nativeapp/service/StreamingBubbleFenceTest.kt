package com.rankchord.nuwa.nativeapp.service

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 已闭合代码块含内部空行时的流式分气泡保真（`splitStreamingCharacterBubbles`，FL-33）纯 JVM 回归测试。
 *
 * - 模块职责：验证围栏刚闭合时不再用无围栏感知的空行正则在代码块内部误切，导致前半段丢闭合围栏、后半段逐行拆散。
 * - 核心约束：围栏之外的空行仍是气泡段落分隔；围栏内部空行绝不切分，闭合 ` ``` ` 必须留在同一气泡中。
 */
class StreamingBubbleFenceTest {
    private val closedCode = "```kotlin\nfun a() = 1\n\nfun b() = 2\n```"

    /** 代码块刚闭合且位于流式尾部：已提交气泡只含前面的普通段落，整个含内部空行的闭合围栏保留为一个完整活动气泡。 */
    @Test
    fun closedFenceWithInnerBlankLineAtStreamTailStaysIntact() {
        val text = "先看这段代码：\n\n$closedCode"
        val staged = CharacterCreationService.splitStreamingCharacterBubbles(text, isStreaming = true)
        assertEquals(listOf("先看这段代码："), staged.committedBubbles)
        assertEquals(closedCode, staged.activeBubble)
        assertFalse(staged.showTypingIndicator)
        assertFalse("闭合围栏不得被拆进已提交气泡", staged.committedBubbles.any { it.contains("fun b()") })
    }

    /** 闭合围栏后紧跟普通段落（无空行分隔）：围栏内部空行不得当作段落切分点，围栏闭合符号不得被吞进 `...`。 */
    @Test
    fun closedFenceWithInnerBlankLineFollowedByProseIsNotSplitAtInnerBlank() {
        val text = "前言\n\n$closedCode\n这是代码后的收束说明。"
        val staged = CharacterCreationService.splitStreamingCharacterBubbles(text, isStreaming = true)
        // 由于围栏后的收束说明尚在同一活动块内，整块保持为一个活动气泡，围栏保持闭合完整
        assertEquals(listOf("前言"), staged.committedBubbles)
        val active = staged.activeBubble.orEmpty()
        assertTrue(active.contains(closedCode))
        assertTrue(active.contains("这是代码后的收束说明。"))
        assertFalse(staged.committedBubbles.any { it.contains("fun a()") || it.contains("fun b()") })
    }

    /** 围栏闭合后遇到围栏外空行再续写下一段：围栏整体进入已提交气泡，下一段正常成为待输出段落。 */
    @Test
    fun closedFenceCommitsAsWholeBubbleOnceOutsideBlankLineArrives() {
        val text = "前言\n\n$closedCode\n\n结尾新段落"
        val staged = CharacterCreationService.splitStreamingCharacterBubbles(text, isStreaming = true)
        assertEquals(listOf("前言", closedCode), staged.committedBubbles)
        assertEquals(null, staged.activeBubble)
        assertTrue(staged.showTypingIndicator)
        // 流式收敛为终态后文本切分同样不丢围栏/内部空行
        val finalBubbles = CharacterCreationService.splitStreamingCharacterBubbles("前言\n\n$closedCode\n\n结尾新段落", isStreaming = false)
        assertEquals(listOf("前言", closedCode, "结尾新段落"), finalBubbles.committedBubbles)
    }

    /** 围栏内部空行不会被误当分隔符：围栏前无空行时，整个闭合围栏仍是唯一活动气泡（不产生“前半段未闭合围栏”气泡）。 */
    @Test
    fun fenceOpeningAtStreamStartWithInnerBlankNeverLeaksUnclosedPrefix() {
        val staged = CharacterCreationService.splitStreamingCharacterBubbles(closedCode, isStreaming = true)
        assertTrue(staged.committedBubbles.isEmpty())
        assertEquals(closedCode, staged.activeBubble)
        assertFalse(staged.showTypingIndicator)
    }
}
