package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.UiStyle
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import org.junit.Assert.*
import org.junit.Test

/**
 * 活跃会话时间线投影与首屏尾部 Markdown 预热器（`TimelineProjection`）单元测试。
 *
 * - 模块职责：验证 `TimelineProjection.build` 与 `prepareStyle` 仅针对当前选定分支构建可见消息链、
 *   首屏打开仅预热尾部最近窗口（最多 30 条助手回复）以避免长会话阻塞、切换到经典 UI 时按需预热 SVG 图标与 Markdown AST，以及多线程并发构建下版本号（`version`）严格单调唯一。
 * - 调用链与依赖：被 `ChatViewModel` 在切换会话、导入历史及切换现代/经典 UI 风格时在后台线程调用，产出不可变的 `ActiveTimeline` 快照。
 * - 核心约束：
 *   1. 多分支对话树中仅被 `selectedChildId` 选中的活跃分支参与 `prebuiltPresentations` 构建与 Markdown 预热，未选中兄弟分支保留在 `session.messages` 中但零预热开销。
 *   2. 默认 `prewarmInitialWindow = false` 时零预构建开销；开启首屏预热时对 40 轮（80 条消息）会话仅预热最后 30 条助手回复（`reply 11..40`）。
 *   3. 并发导入与会话切换调用 `build` 时，每次产出的 `ActiveTimeline.version` 必须全局互异（原子递增），杜绝 UI 状态缓存版本号碰撞。
 */
class TimelineProjectionTest {
    @Test fun oneProjectionRepairsLegacyChainsAndDoesNotReuseSameSizeBranches() {
        val projection = TimelineProjection()
        val legacy = ChatSession(id = "legacy", messages = listOf(
            ChatMessage(id = "q", role = "user", content = "Q"),
            ChatMessage(id = "a", role = "assistant", content = "A"),
        ))
        val linear = projection.build(legacy)
        assertEquals("a", linear.messages.first().selectedChildId)
        assertEquals("q", linear.messages.last().parentId)
        assertTrue(linear.versions.isEmpty())
        assertNull(legacy.messages.first().selectedChildId)

        val tree = legacy.copy(rootMessageId = "gone", messages = listOf(
            legacy.messages[0].copy(selectedChildId = "missing"),
            legacy.messages[1].copy(parentId = "q"),
            legacy.messages[1].copy(id = "b", parentId = "q", selectedChildId = "q"),
            legacy.messages[0].copy(id = "other", parentId = "unknown"),
        ))
        val before = projection.build(tree)
        assertEquals(listOf("q", "b"), before.messages.map { it.id }) // missing child and cycle
        assertEquals(listOf("q", "other"), before.versions.getValue("other").ids)
        assertEquals(listOf("a", "b"), before.versions.getValue("a").ids)
        assertEquals(1, before.versions.getValue("b").index)
        val switched = tree.selectVersion("a")
        val after = projection.build(switched)
        assertEquals(listOf("q", "a"), after.messages.map { it.id })
        assertEquals(switched.visibleMessages(), after.messages)
        assertEquals(switched.messageVersions(), after.versions)
    }

    @Test fun duplicateIdsKeepFirstMessageAndDoNotChangeLastChildFallback() {
        val first = ChatMessage(id = "a", parentId = "root", role = "assistant", content = "first")
        val root = ChatMessage(id = "root", role = "user", content = "Q")
        val tree = ChatSession(id = "s", rootMessageId = "root", messages = listOf(
            root, first, first.copy(id = "b"), first.copy(content = "duplicate"),
        ))
        val projection = TimelineProjection()
        assertEquals(listOf("root", "b"), projection.build(tree).messages.map { it.id })
        val selected = tree.copy(messages = listOf(root.copy(selectedChildId = "a")) + tree.messages.drop(1))
        assertSame(first, projection.build(selected).messages.last())

        // A malformed legacy import can reuse a child ID under two parents. The group
        // first encountered later still wins, even when its second child arrived first.
        val mixed = tree.copy(messages = listOf(
            root, root.copy(id = "other"), first,
            first.copy(id = "b", parentId = "other"), first.copy(parentId = "other"),
            first.copy(id = "c"),
        ))
        assertEquals(listOf("b", "a"), projection.build(mixed).versions.getValue("a").ids)
    }

    @Test fun indexingAndVersionExtractionShareTheNormalizedTree() {
        val linear = List(1_000) { i ->
            ChatMessage(id = "m$i", role = if (i % 2 == 0) "user" else "assistant", content = "text",
                parentId = if (i == 0) null else "m${i - 1}")
        }
        var reads = 0
        val counted = object : AbstractList<ChatMessage>() {
            override val size get() = linear.size
            override fun get(index: Int): ChatMessage {
                reads++
                return linear[index]
            }
        }
        val session = ChatSession(id = "large", rootMessageId = "m0", messages = counted)
        val result = TimelineProjection().build(session)
        assertEquals(linear, result.messages)
        assertTrue(result.versions.isEmpty())
        // One root probe, one ID indexing pass and one sibling pass. Extra full scans
        // for normalizing the same tree or rebuilding the set of valid IDs regress here.
        assertTrue("source reads = $reads", reads <= 1 + 2 * linear.size)
    }

    /**
     * 验证多回复分支会话仅预热当前选中的 `"second"` 分支，准备现代 UI 风格时不加载经典图标，准备经典 UI 风格时触发一次图标预热与活跃时间线 Markdown 预热。
     */
    @Test fun onlyTheSelectedBranchWarmsTheCache() {
        val session = ChatSession(id = "s", rootMessageId = "question", messages = listOf(
            ChatMessage(id = "question", role = "user", content = "request", selectedChildId = "second"),
            ChatMessage(id = "first", parentId = "question", role = "assistant", content = "hidden"),
            ChatMessage(id = "second", parentId = "question", role = "assistant", content = "shown"),
        ))
        val values = mutableListOf<String>()
        var icons = 0
        val projection = TimelineProjection({ values += it }, { icons++ })
        val snapshot = projection.build(session, prewarmInitialWindow = true)
        assertEquals(listOf("question", "second"), snapshot.messages.map { it.id })
        assertEquals(setOf("second"), snapshot.prebuiltPresentations.keys)
        assertEquals(listOf("shown"), values)
        projection.prepareStyle(UiStyle.MODERN, null)
        assertEquals(0, icons)
        projection.prepareStyle(UiStyle.CLASSIC, snapshot)
        assertEquals(1, icons)
        assertEquals(listOf("shown", "shown"), values)
        assertEquals(3, session.messages.size)
    }

    /**
     * 验证 40 轮（80 条消息）长会话在不开启首屏预热时不产生预构建项，开启 `prewarmInitialWindow = true` 时仅预热尾部最后 30 条助手消息。
     */
    @Test fun aNewTimelineOnlyPreparesTheTail() {
        val session = ChatSession(id = "s", messages = (1..40).flatMap { i ->
            listOf(ChatMessage(role = "user", content = "turn"),
                ChatMessage(role = "assistant", content = "reply $i"))
        })
        val values = mutableListOf<String>()
        val projection = TimelineProjection(warmMarkdown = { values += it })
        assertTrue(projection.build(session).prebuiltPresentations.isEmpty())
        assertTrue(values.isEmpty())
        val result = projection.build(session, prewarmInitialWindow = true)
        assertEquals(80, result.messages.size)
        assertEquals((11..40).map { "reply $it" }, values)
    }

    /**
     * 验证 4 线程池并发执行 160 次 `projection.build` 时生成的全部 160 个 `version` 修订号无一重复。
     */
    @Test fun concurrentImportAndNavigationUseDistinctCacheRevisions() {
        val projection = TimelineProjection()
        val pool = Executors.newFixedThreadPool(4)
        try {
            val session = ChatSession(id = "s")
            val revisions = pool.invokeAll(List(160) { Callable { projection.build(session).version } })
            assertEquals(160, revisions.map { it.get() }.toSet().size)
        } finally {
            pool.shutdownNow()
        }
    }

    @Test fun completedReplySurvivesATitleUpdateWhileItsProjectionIsPending() {
        val projection = TimelineProjection()
        val question = ChatMessage(id = "q", role = "user", selectedChildId = "a")
        val waiting = ChatMessage(id = "a", role = "assistant", parentId = "q", status = ReplyStatus.STREAMING)
        val pending = ChatSession(id = "s", rootMessageId = "q", messages = listOf(question, waiting))
        val completed = pending.copy(messages = listOf(
            question, waiting.copy(status = ReplyStatus.DONE, content = "Received the photo"),
        ))
        val built = projection.build(completed)
        // The title generator finishes after the reply but before the projection reaches Main.
        val renamed = completed.applyMetadataFrom(completed.copy(
            title = "Photo", isPinned = true, updatedAt = completed.updatedAt + 1,
        ))
        val state = ChatUiState(
            activeSessionId = renamed.id,
            activeSession = renamed,
            activeTimeline = projection.build(pending),
        )
        assertTrue(state.activeTimeline!!.messages.last().isStreaming)
        assertFalse(canApplyTimelineProjection(state, pending))
        assertTrue(canApplyTimelineProjection(state, completed))
        val published = state.copy(activeTimeline = built)
        assertEquals("Photo", published.activeSession!!.title)
        assertEquals("Received the photo", published.activeTimeline!!.messages.last().content)
        assertFalse(published.activeTimeline.messages.last().isStreaming)
    }

    @Test fun backgroundProjectionRejectsAReplacedBranchOrCompactionEvenWithTheSameSessionId() {
        val reply = ChatMessage(id = "reply", role = "assistant", content = "before")
        val session = ChatSession(id = "s", rootMessageId = reply.id, messages = listOf(reply))
        val state = ChatUiState(activeSessionId = session.id, activeSession = session)
        for (replaced in listOf(
            session.copy(id = "other"),
            session.copy(hasLoadedMessages = false),
            session.copy(rootMessageId = null),
            session.copy(messages = listOf(reply.copy(content = "after"))),
            session.copy(messages = listOf(reply.copy(selectedChildId = "other"))),
            session.copy(compactions = emptyList()),
            session.copy(compactionsUpdatedAt = 1L),
        )) {
            assertFalse(canApplyTimelineProjection(state.copy(activeSession = replaced), session))
        }
        assertFalse(canApplyTimelineProjection(state.copy(activeSession = null), session))
        val shell = session.metadataOnly()
        assertFalse(canApplyTimelineProjection(state.copy(activeSession = shell), shell))
    }

    /** An old message revision cannot replace a newer one in the same chat. */
    @Test fun backgroundProjectionCannotApplyAfterSessionRevisionChanges() {
        val original = ChatSession(id = "s", messages = listOf(ChatMessage(role = "user", content = "old")))
        val state = ChatUiState(activeSessionId = original.id, activeSession = original)
        assertTrue(canApplyTimelineProjection(state, original))

        val replacement = original.copy(messages = listOf(ChatMessage(role = "user", content = "new")))
        assertFalse(canApplyTimelineProjection(state.copy(activeSession = replacement), original))
        assertFalse(canApplyTimelineProjection(state.copy(activeSessionId = "other"), original))
    }
}
