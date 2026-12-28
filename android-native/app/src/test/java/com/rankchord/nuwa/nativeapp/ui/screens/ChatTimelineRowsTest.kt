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
import com.rankchord.nuwa.nativeapp.ui.components.parseMarkdownBlocks
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 聊天时间线扁平行投影器（`ChatTimelineRows`）、流式尾行增量器（`LiveReplyRows`）与打字步进器单元测试。
 *
 * - 模块职责：验证静态历史消息向扁平 `ChatListRow` 的实例级缓存复用、分页边缘间距与版本信息失效淘汰、
 *   角色会话模式（隐藏思考块与压缩横幅、生成连续角色气泡组）、流式段落向历史稳定块迁移的 Key 连续性、角色联网搜索到输入指示器状态切换，以及 UTF-16 代理对/引用标记安全步进。
 * - 调用链与依赖：作为 `ChatScreen` `LazyColumn` 的核心行数据构建层，连接 `ReplyPresentation`、`NativeMarkdownView` 与 `CharacterCreationService`。
 * - 核心约束：
 *   1. 输入参数未变时 `ChatTimelineRows.project` 复用完全相同的行实例引用（`assertSame`）以跳过 Compose 重组；移出当前窗口的消息自动逐出缓存，避免无限增长。
 *   2. 角色会话（`isCharacterSession = true`）强制隐藏思考展开块与上下文压缩分隔卡，但保留错误提示与首尾分组间距（首气泡 `14.dp`，组内续接气泡 `5.dp`）。
 *   3. `LiveReplyRows` 流式新增段落沉淀为 `stableBlockRows` 时保持实例引用与 `ab_<id>_<idx>` 键名不变，流结束后与静态 `ChatTimelineRows` 产出的块列表严格一致；步进器绝不切裂 Emoji 代理对或半截 `[citation:N]`。
 */
class ChatTimelineRowsTest {
    private val user = ChatMessage(id = "u", role = "user", content = "Question")
    private val reply = ChatMessage(id = "a", role = "assistant", content = "First\n\nSecond")

    /** 以英文默认配置向 `LiveReplyRows` 推入一帧流式消息状态供测试断言。 */
    private fun LiveReplyRows.frame(message: ChatMessage, presentation: ReplyPresentation = ReplyPresentation.build(message)) {
        publish(
            msg = message, pres = presentation, isFirst = false, locale = AppLocale.EN_US,
            classicUi = false, compactProgress = null, versionInfo = null,
        )
    }

    /**
     * 验证 `ChatTimelineRows` 的行引用缓存命中、`hasMoreBefore`/`hasMoreAfter` 窗口边界顶部间距与 `isLast` 调整、分支版本信息变更重算以及滑出窗口后的缓存逐出。
     */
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

    /**
     * 验证角色模式与标准模式切换互不污染缓存：角色模式隐藏思考块与压缩卡片，按多气泡组设置首尾圆角标记与紧凑间距。
     */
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

    /**
     * 验证标准流式回复从两段扩展到三段标题时，已完成的稳定块保持同一对象引用与固定 Key，流结束态与静态投影完全吻合，且正文被整体替换时能干净清空旧稳定块。
     */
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

    /**
     * 验证角色流式回复依序经历「带头像联网搜索状态指示器 -> 首气泡弹出 + 无头像打字指示器 -> 流结束全部气泡就位并移除指示器」的状态转换。
     */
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

    /**
     * 验证平滑打字步进器 `advanceSafeCharIndex` 一次性跨过完整 UTF-16 Emoji 代理对，且 `buildPacedReplyPresentation` 不截出半截 `[citation:2]` 标记并在追平目标长度时直接返回原对象。
     */
    @Test fun pacingKeepsSurrogatePairsAndCitationTokensTogether() {
        assertEquals(3, advanceSafeCharIndex("a😀z", current = 1, step = 1))
        val target = ReplyPresentation.build(reply.copy(content = "A[citation:2]B", reasoning = "thought"))
        val paced = buildPacedReplyPresentation(target, displayedAnswerLen = 5, displayedThoughtLen = 3)
        assertEquals("A", paced.answer)
        assertEquals("tho", (paced.steps.single() as ReplyStep.Thought).text)
        assertSame(target, buildPacedReplyPresentation(target, target.answer.length, 7))
    }

    /**
     * 验证紧凑无空行列表（100 项 + 活跃末项）能增量沉淀前 100 项至 `stableBlockRows`，仅留 1 项在 `tailBlockRows`，
     * 且流式/静态块序列完全一致；重复发布相同帧为无分配空操作（保持原列表引用）。
     */
    @Test fun compactListStreamsIncrementallyIntoStableRowsAndSkipsDuplicatePublish() {
        val live = LiveReplyRows(isCharacterSession = false)
        val body = (1..100).joinToString("\n") { "- 第 $it 项要点说明。" } + "\n- 尾项进行中"
        val streaming = reply.copy(status = ReplyStatus.STREAMING, content = body)
        live.frame(streaming)
        assertEquals(100, live.stableBlockRows.size)
        assertEquals(1, live.tailBlockRows.size)
        val stableBefore = live.stableBlockRows
        val tailBefore = live.tailBlockRows

        // 相同快照重复发布必须直接短路，零重解析、零替换列表引用。
        live.frame(streaming)
        assertSame(stableBefore, live.stableBlockRows)
        assertSame(tailBefore, live.tailBlockRows)

        val static = ChatTimelineRows("session").project(listOf(user, streaming.copy(status = ReplyStatus.DONE)))
        assertEquals(
            static.filterIsInstance<ChatListRow.AssistantBlock>(),
            live.stableBlockRows + live.tailBlockRows.map { it.copy(isStreamingTail = false) },
        )
    }

    @Test fun unsplittableTailIsParsedOnlyOncePerChangedFrame() {
        for (body in listOf("```" + "kotlin\n" + "x".repeat(65_000), "**" + "文字。".repeat(400))) {
            val parsed = mutableListOf<String>()
            val live = LiveReplyRows(isCharacterSession = false) {
                parsed.add(it)
                parseMarkdownBlocks(it)
            }
            val streaming = reply.copy(status = ReplyStatus.STREAMING, content = body)
            live.frame(streaming)
            live.frame(streaming)
            assertEquals(listOf(body), parsed)
            assertTrue(live.stableBlockRows.isEmpty())
            assertEquals(parseMarkdownBlocks(body), live.tailBlockRows.map { it.block })
            live.frame(streaming.copy(content = body + "x"))
            assertEquals(listOf(body, body + "x"), parsed)
        }
    }

    /**
     * 验证超长无空行单段（6,000 字）在流式阶段按平衡句界切分为零间距稳定块（活跃尾块严格有界），
     * 绝不切开未闭合 `**加粗**` 或 `$公式$`，并在流结束转静后还原与静态解析一致的块序列。
     */
    @Test fun ultraLongSingleParagraphChunksSafelyWhileStreamingAndRespectsInlineDelimiters() {
        val live = LiveReplyRows(isCharacterSession = false)
        val prose = "夜间古桥旁传来回声。".repeat(600)
        val streaming = reply.copy(status = ReplyStatus.STREAMING, content = prose)
        live.frame(streaming)
        assertTrue("Expected stable chunks for 6000-char streaming prose", live.stableBlockRows.size >= 8)
        val tailText = (live.tailBlockRows.single().block as com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Paragraph).text
        assertTrue("Active streaming tail must stay bounded (< 700 chars), got ${tailText.length}", tailText.length < 700)
        assertEquals(0.dp, live.tailBlockRows.single().topPadding)
        assertEquals(0.dp, live.stableBlockRows[1].topPadding)
        val rejoined = live.stableBlockRows.joinToString("") { (it.block as com.rankchord.nuwa.nativeapp.ui.components.NuwaMdBlock.Paragraph).text } + tailText
        assertEquals(prose, rejoined)

        // 流结束后切换为静态规范块
        live.frame(streaming.copy(status = ReplyStatus.DONE))
        assertTrue(live.stableBlockRows.isEmpty())
        assertEquals(1, live.tailBlockRows.size)

        // 未闭合加粗定界符内部严禁切分
        val openBold = "**" + "夜间古桥旁传来回声。".repeat(80)
        val boldLive = LiveReplyRows(isCharacterSession = false)
        boldLive.frame(reply.copy(status = ReplyStatus.STREAMING, content = openBold))
        assertTrue("Must not split inside an unclosed **bold** span", boldLive.stableBlockRows.isEmpty())
        assertEquals(1, boldLive.tailBlockRows.size)
    }
}
