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

/** Main thread owner of the bounded project windows, independent of ordinary chat paging. */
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
    val rows get() = windows.values.flatMap { it.rows }
    private val order = compareByDescending<SessionSummary> { it.updatedAt }.thenByDescending { it.id }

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
                val rows = page.rows.map { latest(it.id) ?: it }
                val window = ProjectHistoryWindow(rows, page.hasNewer, page.hasOlder)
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

    fun rewrite(transform: (SessionSummary) -> SessionSummary) {
        studio.update { cur ->
            if (cur.projectWindows.isEmpty()) cur else cur.copy(projectWindows = cur.projectWindows.mapValues { (_, w) ->
                w.copy(rows = w.rows.map(transform).sortedWith(order))
            })
        }
    }

    /** Do not let a still running page read resurrect a renamed, moved or deleted row. */
    fun invalidate() {
        requests.values.toList().forEach { it.cancel() }
        requests.clear()
        studio.update { cur ->
            if (cur.projectWindows.isEmpty()) cur else cur.copy(projectWindows = cur.projectWindows.mapValues { (_, w) ->
                if (w.loading) w.copy(loading = false, failed = true) else w
            })
        }
    }

    fun refresh() {
        windows.keys.toList().forEach { page(it, null) }
    }

    fun remove(ids: Set<String>, clear: Boolean) {
        studio.update { cur ->
            if (cur.projectWindows.isEmpty()) cur else cur.copy(projectWindows = cur.projectWindows.mapValues { (_, w) ->
                if (clear) ProjectHistoryWindow() else w.copy(rows = w.rows.filterNot { it.id in ids })
            })
        }
    }

    fun updateRow(group: String, row: SessionSummary) {
        val old = windows[group] ?: return
        val wasVisible = old.rows.any { it.id == row.id }
        if (!wasVisible && old.newer) return
        val rows = (old.rows.filterNot { it.id == row.id } + row).sortedWith(order)
        val window = old.copy(
            rows = rows.take(StudioHistory.PROJECT_SIZE),
            older = old.older || rows.size > StudioHistory.PROJECT_SIZE,
        )
        studio.update { it.copy(projectWindows = it.projectWindows + (group to window)) }
    }
}
