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

class ChatTimelineSearchTest {
    private val clauses = listOf("alpha", "omega")
    private val target = ChatMessage(
        id = "hit", role = "assistant", content = "Alpha\n\nOther", reasoning = "Alpha Omega",
    )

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
