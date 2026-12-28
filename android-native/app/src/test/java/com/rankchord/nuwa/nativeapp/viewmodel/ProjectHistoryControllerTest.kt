package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.data.BoundHistoryPage
import com.rankchord.nuwa.nativeapp.data.CatalogDirection
import com.rankchord.nuwa.nativeapp.data.CatalogPage
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.ProjectHistoryWindow
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 创作工坊企划历史对话多窗口分页控制器（`ProjectHistoryController`）单元测试。
 *
 * - 模块职责：验证 `ProjectHistoryController` 在展开/收起多个企划历史折叠组、并发翻页防旧读复活、
 *   翻页加载失败保留原页与重试恢复、展开组数上限 LRU 淘汰（`ProjectHistoryWindow.MAX_EXPANDED`）以及组内新增/删除会话局部更新上的状态一致性。
 * - 调用链与依赖：由 `ChatViewModel` 托管并更新 `_creationStudioState.projectWindows` 与 `bindingsBySessionId`，驱动侧边栏与工坊企划对话列表。
 * - 核心约束：
 *   1. 即使慢查询处于 `NonCancellable` 块中，其返回时若对应企划已被用户收起/删除、或该企划已发起更新一轮的分页读取，旧结果绝不能复活已关闭窗口或覆盖新数据。
 *   2. 向下加载更多历史页失败时仅置 `failed = true` 并保留当前已加载行可读，后续点击重试成功后自动清除失败标记并追加新页。
 *   3. 同时展开的企划窗口数严格限制在 `MAX_EXPANDED`（4 个），单窗口行更新按时间倒序封顶 48 条并置 `older = true`，支持按会话 ID 定向剔除或全量清空。
 */
class ProjectHistoryControllerTest {
    @Test fun pagingRetainsExistingRowsAndOnlyReopensTheOppositeEdgeAfterEviction() = runBlocking {
        val batch = 48
        val limit = ProjectHistoryWindow.MAX_RESIDENT_ROWS
        val history = (1..(limit + batch * 2)).map { row("id-$it", 1000L - it) }
        val controller = ProjectHistoryController(this, state, { _, anchor, dir ->
            val cursor = history.indexOfFirst { it.id == anchor?.id }
            val start = when (dir) {
                CatalogDirection.FIRST -> 0
                CatalogDirection.OLDER -> cursor + 1
                CatalogDirection.NEWER -> (cursor - batch).coerceAtLeast(0)
            }
            val end = if (dir == CatalogDirection.NEWER) cursor else minOf(start + batch, history.size)
            BoundHistoryPage(CatalogPage(history.subList(start, end), start > 0, end < history.size), emptyMap())
        }, { null }, {}, { throw it })
        controller.expand(setOf("1"))
        yield()
        controller.page("1", true)
        yield()
        assertFalse(state.value.projectWindows.getValue("1").newer)
        assertEquals(history.take(batch * 2), controller.rows)
        controller.updateRow("1", history.first())
        assertEquals(history.take(batch * 2), controller.rows)
        repeat(limit / batch - 1) {
            controller.page("1", true)
            yield()
        }
        assertTrue(state.value.projectWindows.getValue("1").newer)
        assertEquals(history.take((limit / batch + 1) * batch).takeLast(limit), controller.rows)
        controller.page("1", false)
        yield()
        val top = state.value.projectWindows.getValue("1")
        assertFalse(top.newer)
        assertTrue(top.older)
        assertEquals(history.take(limit), top.rows)
    }

    private val groups = (1..8).map { CreationGroup("$it", "project $it") }
    private val state = MutableStateFlow(CreationStudioUiState(creationGroups = groups))
    /** 构造指定 ID 与更新时间戳的最小会话摘要测试行。 */
    private fun row(id: String, time: Long = 1) = SessionSummary(id, "title $id", 1, time, false, null)

    /** 构造包含单条会话行与对应企划绑定元数据的模拟分页查询结果。 */
    private fun result(group: String, id: String) = BoundHistoryPage(
        CatalogPage(listOf(row(id)), hasNewer = false, hasOlder = true),
        mapOf(id to SessionCreationBinding(id, SessionRoleMode.CREATION_SESSION, groupId = group)),
    )

    /**
     * 验证收起企划 `"2"` 并刷新企划 `"1"` 后，早先阻塞的旧读取完成后既不会重新撑开已收起的企划 `"2"`，也不会用旧行覆盖企划 `"1"` 的最新数据与绑定表。
     */
    @Test fun lateReadCannotResurrectClosedOrDeletedGroupOrOverrideNewerRead() = runBlocking {
        val waiting = CompletableDeferred<Unit>()
        var count = 0
        val windows = ProjectHistoryController(this, state, { key, _, _ ->
            count++
            if (count < 3) {
                withContext(NonCancellable) { waiting.await() }
                result(key, "old-$key")
            } else result(key, "fresh-$key")
        }, { null }, {}, { throw it })
        windows.expand(setOf("1", "2"))
        yield()
        assertEquals(2, count)
        windows.expand(setOf("1"))
        windows.page("1", null)
        yield()
        waiting.complete(Unit)
        yield()
        yield()
        assertEquals(setOf("1"), state.value.projectWindows.keys)
        assertEquals(listOf("fresh-1"), windows.rows.map { it.id })
        assertEquals(setOf("fresh-1"), state.value.bindingsBySessionId.keys)
    }

    /**
     * 验证翻页读取抛出异常时标记窗口 `failed = true` 但完整保留原首屏行数据，修复后再次翻页可清除错误状态并成功加载下一页。
     */
    @Test fun failedTurnLeavesThePageReadableAndCanBeRetried() = runBlocking {
        var fail = true
        var failures = 0
        val windows = ProjectHistoryController(this, state, { key, anchor, dir ->
            if (dir == CatalogDirection.OLDER && fail) {
                assertEquals("row", anchor?.id)
                error("injected")
            }
            result(key, if (dir == CatalogDirection.FIRST) "row" else "next")
        }, { null }, {}, { failures++ })
        windows.expand(setOf("1"))
        yield()
        windows.page("1", true)
        yield()
        assertTrue(state.value.projectWindows.getValue("1").failed)
        assertEquals("row", windows.rows.single().id)
        fail = false
        windows.page("1", true)
        yield()
        assertEquals(1, failures)
        assertFalse(state.value.projectWindows.getValue("1").failed)
        assertEquals(listOf("row", "next"), windows.rows.map { it.id })
    }

    /**
     * 验证一次展开 8 个企划时自动裁剪保留最后 4 个（`MAX_EXPANDED`），连续向企划 `"8"` 更新 60 条记录时窗口截断为最新 48 条且标记 `older = true`，并验证单条移除与清空行为。
     */
    @Test fun openingManyGroupsEvictsOldWindowsAndOnlyChangesMembersOfTheTargetGroup() = runBlocking {
        val windows = ProjectHistoryController(this, state, { key, _, _ -> result(key, key) },
            { null }, {}, { throw it })
        windows.expand(groups.map { it.id }.toSet())
        yield()
        assertEquals(ProjectHistoryWindow.MAX_EXPANDED, state.value.projectWindows.size)
        assertEquals(listOf("5", "6", "7", "8"), windows.rows.map { it.id })
        for (i in 1..60) windows.updateRow("8", row("new-$i", i.toLong() + 1))
        val page = state.value.projectWindows.getValue("8")
        assertEquals(48, page.rows.size)
        assertEquals("new-60", page.rows.first().id)
        assertTrue(page.older)
        windows.remove(setOf("new-60"), false)
        assertTrue(windows.rows.none { it.id == "new-60" })
        windows.remove(emptySet(), true)
        assertTrue(windows.rows.isEmpty())
    }
}
