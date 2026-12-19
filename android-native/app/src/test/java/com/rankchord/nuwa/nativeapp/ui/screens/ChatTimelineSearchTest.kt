package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock
import com.rankchord.nuwa.nativeapp.ui.components.ThinkingDisplayMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 聊天时间线全文搜索精确行定位与视口滚动偏移计算（`ChatTimelineSearch`）单元测试。
 *
 * - 模块职责：验证 `findBestSearchJumpRowIndex` 在多关键词子句命中时的优先级排序（完整命中正文 > 部分命中正文 > 完整命中思考块）、
 *   `shouldExpandSearchThought` 仅思考块命中时的自动展开决策、代码块/公式/表格/角色气泡内部文本检索，以及软键盘收起过程中的安全滚动偏移计算（`estimatedSearchOffset` / `measuredSearchOffset`）。
 * - 调用链与依赖：被 `ChatScreen` 在响应全局历史搜索结果跳转（`pendingJumpMessageId` / `pendingJumpQuery`）时调用，配合 `ChatTimelineRows` 实现块级精确定位。
 * - 核心约束：
 *   1. 支持 NFKC 全角/大小写归一化匹配（如 `ＡＬＰＨＡ` 匹配 `alpha`），同消息内包含全部搜索词的后续段落优先于仅含部分词的首段，且正文任意命中优先于思考过程命中。
 *   2. 仅当搜索词未命中正文、但命中了折叠态思考推理（且非角色模式）时，`shouldExpandSearchThought` 才触发自动展开并在展开后跳入对应思考子块 `atb_<id>_...`。
 *   3. 滚动偏移计算限制过大软键盘高度遮挡，对超高行或极小视口强制钳制到顶栏下方固定安全余量（`-48px` at `2x` density），确保命中块头部不被顶栏遮住。
 */
class ChatTimelineSearchTest {
    private val clauses = listOf("alpha", "omega")
    private val target = ChatMessage(
        id = "hit", role = "assistant", content = "Alpha\n\nOther", reasoning = "Alpha Omega",
    )

    /**
     * 验证精确绑定目标 `messageId`（不误跳前一条全命中消息），支持全角英文归一化，且完整包含全部搜索词的正文块优先于早先的部分命中块与思考块。
     */
    @Test fun exactAnswerBeatsEarlierPartialAndPartialAnswerBeatsExactThought() {
        val projector = ChatTimelineRows("session")
        val other = target.copy(id = "other", content = "alpha omega")
        val rows = projector.project(listOf(other, target), alwaysExpandThinking = true)
        assertEquals("ab_hit_0", rows[findBestSearchJumpRowIndex(rows, target.id, clauses)].key)

        val exact = target.copy(content = "Alpha\n\nＡＬＰＨＡ Omega")
        val updated = projector.project(listOf(other, exact), alwaysExpandThinking = true)
        assertEquals("ab_hit_1", updated[findBestSearchJumpRowIndex(updated, target.id, clauses)].key)
        assertEquals(-1, findBestSearchJumpRowIndex(updated, "missing", clauses))
    }

    /**
     * 验证仅思考推理命中搜索词时：折叠态先定位首段正文并通过 `shouldExpandSearchThought` 判定需要展开，展开后精准跳转至命中的第 2 个思考段落行。
     */
    @Test fun reasoningOnlyHitMovesFromAnswerToThoughtAfterDisclosure() {
        val message = target.copy(content = "A different answer", reasoning = "Alpha\n\nAlpha Omega")
        val projector = ChatTimelineRows("session")
        val collapsed = projector.project(listOf(message))
        assertEquals("ab_hit_0", collapsed[findBestSearchJumpRowIndex(collapsed, target.id, clauses)].key)
        assertTrue(shouldExpandSearchThought(message, clauses, false, null))
        assertFalse(shouldExpandSearchThought(message, clauses, false, ThinkingDisplayMode.EXPANDED))
        assertFalse(shouldExpandSearchThought(message, clauses, true, null))
        assertFalse(shouldExpandSearchThought(message.copy(content = "Alpha Omega"), clauses, false, null))
        assertFalse(shouldExpandSearchThought(message, emptyList(), false, null))

        val expanded = projector.project(
            listOf(message), disclosureOverrides = mapOf(message.id to ThinkingDisplayMode.EXPANDED),
        )
        assertEquals("atb_hit_0_1", expanded[findBestSearchJumpRowIndex(expanded, target.id, clauses)].key)
        assertEquals("ab_hit_0", expanded[findBestSearchJumpRowIndex(expanded, target.id, emptyList())].key)
    }

    /**
     * 验证搜索行定位器能够深入检索 Markdown 代码块、数学公式块、表格表头与单元格，以及角色会话模式下的独立分气泡文本。
     */
    @Test fun searchIncludesRenderedMarkdownFieldsAndCharacterSegments() {
        val blocks = listOf(
            NuwaMdBlock.Divider,
            NuwaMdBlock.Code("kotlin", "snippet"),
            NuwaMdBlock.MathBlock("formula"),
            NuwaMdBlock.Table(listOf("header"), listOf(listOf("cell"))),
        )
        val rows = blocks.mapIndexed { index, block -> ChatListRow.AssistantBlock("hit", index, block, 0.dp) }
        assertEquals(1, findBestSearchJumpRowIndex(rows, "hit", listOf("snippet")))
        assertEquals(2, findBestSearchJumpRowIndex(rows, "hit", listOf("formula")))
        assertEquals(3, findBestSearchJumpRowIndex(rows, "hit", listOf("header", "cell")))

        val bubbles = ChatTimelineRows("session").project(
            listOf(target.copy(content = "Alpha\nAlpha Omega")), isCharacterSession = true,
        )
        assertEquals("cb_hit_1", bubbles[findBestSearchJumpRowIndex(bubbles, "hit", clauses)].key)
    }

    /**
     * 验证 `estimatedSearchOffset` 与 `measuredSearchOffset` 在软键盘尚未完全收起、未知行高、超高大段落（900px）与异常极小视口下均计算出安全的负向滚动偏移量。
     */
    @Test fun viewportCapsClosingKeyboardAndKeepsTallResultsBelowHeader() {
        with(Density(2f)) {
            // Usable height is 1000 - 140 - 360 = 500 pixels, even with the keyboard still visible.
            assertEquals(-210, estimatedSearchOffset(1000, 140, 640))
            assertEquals(-200, measuredSearchOffset(1000, 140, 640, 100))
            assertEquals(-200, measuredSearchOffset(1000, 140, 360, 100))
            assertEquals(-208, measuredSearchOffset(1000, 140, 640, null))
            assertEquals(-48, measuredSearchOffset(1000, 140, 640, 900))
            assertEquals(-48, measuredSearchOffset(100, 140, 640, null))
            assertEquals(-48, estimatedSearchOffset(0, 140, 640))
        }
    }
}
