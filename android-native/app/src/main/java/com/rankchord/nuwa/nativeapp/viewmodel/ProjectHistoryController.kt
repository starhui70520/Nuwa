package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.data.BoundHistoryPage
import com.rankchord.nuwa.nativeapp.data.CatalogDirection
import com.rankchord.nuwa.nativeapp.data.StudioHistory
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.ProjectHistoryWindow
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * 模块职责：侧边栏创作项目（CreationGroup）折叠目录下有界对话分页窗口的主线程控制器（Bounded Project History Window Controller）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel.showProjectWindows]、[ChatViewModel.loadProjectPage] 以及目录重命名/置顶/删除/导入同步动作。
 * - 下游依赖：通过 `fetch` 在序列化读通道查询 `StudioHistory.project`，将分页结果与会话绑定关系写入 `_creationStudioState.projectWindows`。
 *
 * UI线程与内存边界约束：
 * - 独立于普通聊天列表分页，最多同时保留 [ProjectHistoryWindow.MAX_EXPANDED] 个已展开项目的内存分页窗口，超出部分自动淘汰并取消在途查询协程。
 * - 采用 `CoroutineStart.LAZY` 先在 `requests[group]` 注册任务句柄再启动，防止极快完成的缓存读取与任务注册竞态；
 * - 发生批量删除、重命名或导入前必须调用 [invalidate] 取消全部在途分页读取，防止旧查询结果晚到导致已删除或已移出的会话“诈尸”。
 */
internal class ProjectHistoryController(
    private val scope: CoroutineScope,
    private val studio: MutableStateFlow<CreationStudioUiState>,
    private val fetch: suspend (String, SessionSummary?, CatalogDirection) -> BoundHistoryPage,
    private val latest: (String) -> SessionSummary?,
    private val onChanged: () -> Unit,
    private val onFailure: (Exception) -> Unit,
) {
    private val requests = mutableMapOf<String, Job>()
    private val windows get() = studio.value.projectWindows
    /** 当前所有已展开项目窗口中的可见会话摘要扁平集合，供主目录索引合并寻址。 */
    val rows get() = windows.values.flatMap { it.rows }
    private val order = compareByDescending<SessionSummary> { it.updatedAt }.thenByDescending { it.id }

    /** 更新当前展开的项目 ID 集合（截断至上限 `MAX_EXPANDED`），释放已折叠项目的窗口并为新展开项目加载首屏。 */
    fun expand(groups: Set<String>) {
        val shown = groups.filter { studio.value.groupById(it) != null }
            .takeLast(ProjectHistoryWindow.MAX_EXPANDED).toSet()
        val dropped = windows.keys - shown
        if (dropped.isNotEmpty()) {
            dropped.forEach { requests.remove(it)?.cancel() }
            studio.update { it.copy(projectWindows = it.projectWindows - dropped) }
            onChanged()
        }
        for (id in shown) if (id !in windows) page(id, null)
    }

    /**
     * 加载指定项目分组的对话分页：`older == null` 重新加载最新首屏，`true` 向旧记录翻页，`false` 向新记录翻页。
     */
    fun page(group: String, older: Boolean?) {
        val old = windows[group] ?: ProjectHistoryWindow()
        if (studio.value.groupById(group) == null || (group !in windows && windows.size >= ProjectHistoryWindow.MAX_EXPANDED)) return
        if (older != null && (old.loading || if (older) !old.older else !old.newer)) return
        val anchor = when (older) {
            true -> old.rows.lastOrNull()
            false -> old.rows.firstOrNull()
            null -> null
        }
        val dir = when {
            anchor == null -> CatalogDirection.FIRST
            older == true -> CatalogDirection.OLDER
            else -> CatalogDirection.NEWER
        }
        requests.remove(group)?.cancel()
        studio.update { it.copy(projectWindows = it.projectWindows + (group to old.copy(loading = true, failed = false))) }
        // Register the job before a fast fake or cached read can complete.
        val job = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                val result = fetch(group, anchor, dir)
                if (requests[group] !== coroutineContext[Job] || group !in windows) return@launch
                val page = result.page
                val incoming = page.rows.map { latest(it.id) ?: it }
                val merged = if (dir == CatalogDirection.FIRST || old.rows.isEmpty()) {
                    incoming
                } else {
                    (old.rows + incoming)
                        .associateBy { it.id }
                        .values
                        .sortedWith(order)
                }
                val clipped = merged.size > ProjectHistoryWindow.MAX_RESIDENT_ROWS
                val rows = when {
                    !clipped -> merged
                    dir == CatalogDirection.OLDER -> merged.takeLast(ProjectHistoryWindow.MAX_RESIDENT_ROWS)
                    else -> merged.take(ProjectHistoryWindow.MAX_RESIDENT_ROWS)
                }
                // The query's anchor is already in the merged window. Only an actual
                // eviction (or an existing gap) justifies loading the opposite edge.
                val window = ProjectHistoryWindow(
                    rows = rows,
                    newer = if (dir == CatalogDirection.OLDER) old.newer || clipped else page.hasNewer,
                    older = if (dir == CatalogDirection.NEWER) old.older || clipped else page.hasOlder,
                )
                studio.update { cur ->
                    cur.copy(
                        projectWindows = cur.projectWindows + (group to window),
                        bindingsBySessionId = cur.bindingsBySessionId + result.bindings,
                    )
                }
                onChanged()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                if (requests[group] !== coroutineContext[Job]) return@launch
                val current = windows[group] ?: return@launch
                studio.update { it.copy(projectWindows = it.projectWindows + (group to current.copy(loading = false, failed = true))) }
                onFailure(error)
            } finally {
                if (requests[group] === coroutineContext[Job]) requests.remove(group)
            }
        }
        requests[group] = job
        job.start()
    }

    /** 对所有已打开项目窗口中的会话摘要执行原地元数据变换并保持时间倒序（如批量置顶或关闭自动压缩）。 */
    fun rewrite(transform: (SessionSummary) -> SessionSummary) {
        studio.update { cur ->
            if (cur.projectWindows.isEmpty()) cur else cur.copy(projectWindows = cur.projectWindows.mapValues { (_, w) ->
                w.copy(rows = w.rows.map(transform).sortedWith(order))
            })
        }
    }

    /** 立即取消所有在途分页查询并清理加载态，防止慢查询结果将已重命名、移出或删除的记录重新写回窗口。 */
    fun invalidate() {
        requests.values.toList().forEach { it.cancel() }
        requests.clear()
        studio.update { cur ->
            if (cur.projectWindows.isEmpty()) cur else cur.copy(projectWindows = cur.projectWindows.mapValues { (_, w) ->
                if (w.loading) w.copy(loading = false, failed = true) else w
            })
        }
    }

    /** 重新刷新当前所有已展开项目窗口的首屏数据。 */
    fun refresh() {
        windows.keys.toList().forEach { page(it, null) }
    }

    /** 从所有已展开项目窗口中同步剔除已删除会话 `ids`（或 `clear == true` 时重置窗口）。 */
    fun remove(ids: Set<String>, clear: Boolean) {
        studio.update { cur ->
            if (cur.projectWindows.isEmpty()) cur else cur.copy(projectWindows = cur.projectWindows.mapValues { (_, w) ->
                if (clear) ProjectHistoryWindow() else w.copy(rows = w.rows.filterNot { it.id in ids })
            })
        }
    }

    /** 更新单条摘要要保留已经加载的分页，避免流式回复将已滚动的窗口截回第一页。 */
    fun updateRow(group: String, row: SessionSummary) {
        val old = windows[group] ?: return
        val wasVisible = old.rows.any { it.id == row.id }
        if (!wasVisible && old.newer) return
        val rows = (old.rows.filterNot { it.id == row.id } + row).sortedWith(order)
        val capacity = old.rows.size.coerceIn(StudioHistory.PROJECT_SIZE, ProjectHistoryWindow.MAX_RESIDENT_ROWS)
        val window = old.copy(
            rows = rows.take(capacity),
            older = old.older || rows.size > capacity,
        )
        studio.update { it.copy(projectWindows = it.projectWindows + (group to window)) }
    }
}
