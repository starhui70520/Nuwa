package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.ui.unit.dp
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.MessageVersionInfo
import com.rankchord.nuwa.nativeapp.model.ReplyPresentation
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.ReplyStep
import com.rankchord.nuwa.nativeapp.model.ToolStepStatus
import com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatTimelineRowsTest {
    private val user = ChatMessage(id = "u", role = "user", content = "Question")
    private val reply = ChatMessage(id = "a", role = "assistant", content = "First\n\nSecond")

    private fun LiveReplyRows.frame(message: ChatMessage, presentation: ReplyPresentation = ReplyPresentation.build(message)) {
        publish(
            msg = message, pres = presentation, isFirst = false, locale = AppLocale.EN_US,
            classicUi = false, compactProgress = null, versionInfo = null,
        )
    }

    @Test fun cachedRowsRespectWindowEdgesVersionChangesAndEviction() {
        val projector = ChatTimelineRows("session")
        val messages = listOf(user, reply)
        val first = projector.project(messages, classicUi = true)
        assertEquals(listOf("u_u", "ab_a_0", "ab_a_1", "af_a"), first.map { it.key })
        assertEquals(22.dp, (first.first() as ChatListRow.User).topPadding)
        assertTrue((first.last() as ChatListRow.AssistantFooter).isLast)
        val cached = projector.project(messages, classicUi = true)
        first.indices.forEach { assertSame(first[it], cached[it]) }

        val middle = projector.project(messages, classicUi = true, hasMoreBefore = true, hasMoreAfter = true)
        assertEquals(18.dp, (middle.first() as ChatListRow.User).topPadding)
        assertFalse((middle.last() as ChatListRow.AssistantFooter).isLast)

        val version = MessageVersionInfo(listOf("a", "b"), 0)
        val updated = projector.project(messages, versions = mapOf(reply.id to version))
        assertEquals(version, (updated.last() as ChatListRow.AssistantFooter).versionInfo)
        projector.project(listOf(user))
        val returned = projector.project(messages, versions = mapOf(reply.id to version))
        assertNotSame(updated.last(), returned.last())
        assertTrue(projector.project(emptyList()).isEmpty())
        assertNotSame(returned.first(), projector.project(messages).first())
    }

    @Test fun characterModeHidesThinkingAndCompactionButPreservesErrorsAndBubbleGrouping() {
        val projector = ChatTimelineRows("session")
        val message = reply.copy(reasoning = "private thought", errorMessage = "interrupted")
        val span = CompactionSpan(
            id = "summary", startMessageId = user.id, endMessageId = message.id,
            title = "title", summary = "body", coveredRounds = 1,
            originalTokensEstimate = 100, summaryTokensEstimate = 10,
        )
        fun project(character: Boolean) = projector.project(
            listOf(user, message), compactionAfterMessage = mapOf(message.id to span),
            alwaysExpandThinking = true, isCharacterSession = character,
        )
        val standard = project(false)
        assertEquals("session", (standard.last() as ChatListRow.Compaction).sessionId)
        assertTrue(standard.any { it is ChatListRow.AssistantThoughtBlock })
        val character = project(true)
        assertEquals(listOf("u_u", "cb_a_0", "cb_a_1", "af_a"), character.map { it.key })
        val bubbles = character.filterIsInstance<ChatListRow.CharacterBubble>()
        assertTrue(bubbles.first().isFirstInGroup && !bubbles.first().isLastInGroup)
        assertTrue(!bubbles.last().isFirstInGroup && bubbles.last().isLastInGroup)
        assertEquals(listOf(14.dp, 5.dp), bubbles.map { it.topPadding })
        assertEquals(8.dp, (character.last() as ChatListRow.AssistantFooter).topPadding)
        assertEquals(standard, project(false))
    }

    @Test fun streamingParagraphsKeepKeysAndSpacingAsTheyMoveIntoHistory() {
        val live = LiveReplyRows(isCharacterSession = false)
        val message = reply.copy(status = ReplyStatus.STREAMING)
        live.frame(message)
        val stable = live.stableBlockRows.single()
        assertEquals("ab_a_0", stable.key)
        assertTrue(live.tailBlockRows.single().isStreamingTail)
        assertNull(live.footerRow)

        val longer = message.copy(content = "First\n\nSecond\n\n# Third")
        live.frame(longer)
        assertSame(stable, live.stableBlockRows.first())
        assertEquals(listOf("ab_a_0", "ab_a_1"), live.stableBlockRows.map { it.key })
        assertEquals(24.dp, live.tailBlockRows.single().topPadding)
        val static = ChatTimelineRows("session").project(listOf(user, longer.copy(status = ReplyStatus.DONE)))
        assertEquals(
            static.filterIsInstance<ChatListRow.AssistantBlock>(),
            live.stableBlockRows + live.tailBlockRows.map { it.copy(isStreamingTail = false) },
        )

        live.frame(message.copy(content = "Replacement"))
        assertTrue(live.stableBlockRows.isEmpty())
        assertEquals(NuwaMdBlock.Paragraph("Replacement"), live.tailBlockRows.single().block)
        assertEquals("ab_a_0", live.tailBlockRows.single().key)
    }

    @Test fun liveCharacterShowsSearchThenTypingThenCompletedBubbles() {
        val live = LiveReplyRows(isCharacterSession = true)
        val message = reply.copy(status = ReplyStatus.STREAMING, content = "First")
        val search = ReplyStep.Search("tool", "search", listOf("query"), emptyList(), ToolStepStatus.ACTIVE)
        live.frame(message, ReplyPresentation.build(message).copy(steps = listOf(search)))
        assertEquals("Searching \"query\"", live.characterTypingRow?.searchStatusLabel)
        assertTrue(checkNotNull(live.characterTypingRow).showAvatar)
        assertTrue(live.characterBubbleRows.isEmpty())
        assertNull(live.headerRow)

        live.frame(message.copy(content = "First\nSecond"))
        assertFalse(checkNotNull(live.characterTypingRow).showAvatar)
        assertNull(live.characterTypingRow?.searchStatusLabel)
        assertEquals("First", live.characterBubbleRows.single().text)
        assertFalse(live.characterBubbleRows.single().isLastInGroup)

        live.frame(reply)
        assertNull(live.characterTypingRow)
        assertTrue(live.characterBubbleRows.last().isLastInGroup)
        assertEquals(listOf("cb_a_0", "cb_a_1"), live.characterBubbleRows.map { it.key })
        assertNull(live.footerRow)
    }

    @Test fun pacingKeepsSurrogatePairsAndCitationTokensTogether() {
        assertEquals(3, advanceSafeCharIndex("a😀z", current = 1, step = 1))
        val target = ReplyPresentation.build(reply.copy(content = "A[citation:2]B", reasoning = "thought"))
        val paced = buildPacedReplyPresentation(target, displayedAnswerLen = 5, displayedThoughtLen = 3)
        assertEquals("A", paced.answer)
        assertEquals("tho", (paced.steps.single() as ReplyStep.Thought).text)
        assertSame(target, buildPacedReplyPresentation(target, target.answer.length, 7))
    }
}
