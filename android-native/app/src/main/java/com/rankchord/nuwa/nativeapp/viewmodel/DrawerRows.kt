package com.rankchord.nuwa.nativeapp.viewmodel

import androidx.compose.runtime.Immutable
import com.rankchord.nuwa.nativeapp.data.HistorySearchNotice
import com.rankchord.nuwa.nativeapp.data.SearchHit
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import java.util.Calendar

/**
 * 模块职责：侧边抽屉历史对话列表的分页状态、预分组扁平行快照及单趟日历分桶构建器（Sidebar Drawer Flat Snapshot & Paging State）。
 *
 * 状态流与事件调用链：
 * - 上游状态源：[ChatViewModel.drawerState] 独立 `StateFlow`，在目录加载、翻页、搜索或会话更新时构建 [DrawerRowsSnapshot]。
 * - 下游消费方：`ui.components.SessionDrawer` 中的 `LazyColumn` 直接消费扁平 [DrawerRow] 列表与稳定 `key`/`contentType`。
 *
 * UI线程与重组性能约束：
 * - 所有状态类型均标注 `@Immutable`；用户在输入框打字或主界面流式输出 Token 时绝不变更 [DrawerUiState]，实现侧边栏零无效重组。
 * - 当可见目录超过 512 条且无全文搜索命中缓存时，[ChatViewModel.scheduleDrawerSnapshotRebuild] 将 [buildDrawerRowsSnapshot] 卸载至 `Dispatchers.Default`，
 *   避免大列表日历分组阻塞主线程帧渲染。
 */

/** 侧边抽屉双向分页游标与滚动位置复位版本状态。 */
@Immutable
data class HistoryPaging(
    val newer: Boolean = false,
    val older: Boolean = false,
    val loading: Boolean = false,
    val positionVersion: Long = 0L,
)

/**
 * 侧边抽屉完整不可变 UI 状态。
 * 核心约束：分页游标（`paging`）与全文检索结果（`searchHitsBySessionId`）严格对应同一版目录快照（`snapshot`）。
 */
@Immutable
data class DrawerUiState(
    val snapshot: DrawerRowsSnapshot = DrawerRowsSnapshot.EMPTY,
    val paging: HistoryPaging = HistoryPaging(),
    val activeSessionId: String? = null,
    val searchQuery: String = "",
    val isSearching: Boolean = false,
    val totalSessionCount: Int = 0,
    val searchHitsBySessionId: Map<String, SearchHit> = emptyMap(),
    val searchNotice: HistorySearchNotice? = null,
)

/** 侧边栏 `LazyColumn` 的多态扁平行模型，提供稳定 `key` 与 `contentType` 以最大化 Compose 列表项复用率。 */
@Immutable
sealed class DrawerRow {
    abstract val key: String
    abstract val contentType: String

    /** 时间分组或置顶分组标题行。 */
    @Immutable
    data class Header(
        override val key: String,
        val label: String,
        val isFirstGroup: Boolean,
    ) : DrawerRow() {
        override val contentType: String get() = "drawer_header"
    }

    /** 单条历史会话摘要行。 */
    @Immutable
    data class Session(
        val summary: SessionSummary,
    ) : DrawerRow() {
        override val key: String get() = summary.id
        override val contentType: String get() = "drawer_session"
    }
}

/** 预分组后的侧边抽屉行列表不可变快照，`version` 单调递增以淘汰过期的后台构建结果。 */
@Immutable
data class DrawerRowsSnapshot(
    val rows: List<DrawerRow> = emptyList(),
    val visibleSessionCount: Int = 0,
    val version: Long = 0L,
) {
    companion object {
        val EMPTY = DrawerRowsSnapshot()
    }
}

/**
 * 对按时间倒序排列的会话摘要列表执行 O(N) 单趟扫描，按“置顶 / 今天 / 昨天 / 7天内 / 30天内 / YYYY-MM”切分为扁平行快照。
 *
 * 性能优化：使用本地日历零点边界，并对相邻同月更早记录缓存 `[cachedMonthStart, cachedMonthEnd)` 区间，避免逐条调用 `Calendar` 重算年月。
 */
fun buildDrawerRowsSnapshot(
    sessions: List<SessionSummary>,
    locale: AppLocale,
    nowMs: Long = System.currentTimeMillis(),
    version: Long = 0L,
): DrawerRowsSnapshot {
    if (sessions.isEmpty()) return DrawerRowsSnapshot(emptyList(), 0, version)

    val pinned = ArrayList<SessionSummary>()
    val today = ArrayList<SessionSummary>()
    val yesterday = ArrayList<SessionSummary>()
    val last7 = ArrayList<SessionSummary>()
    val last30 = ArrayList<SessionSummary>()
    val byMonth = LinkedHashMap<String, ArrayList<SessionSummary>>()

    val cal = Calendar.getInstance()
    cal.timeInMillis = nowMs
    cal.set(Calendar.HOUR_OF_DAY, 0)
    cal.set(Calendar.MINUTE, 0)
    cal.set(Calendar.SECOND, 0)
    cal.set(Calendar.MILLISECOND, 0)
    val startOfToday = cal.timeInMillis
    cal.add(Calendar.DAY_OF_MONTH, -1)
    val startOfYesterday = cal.timeInMillis
    cal.timeInMillis = startOfToday
    cal.add(Calendar.DAY_OF_MONTH, -7)
    val startOf7Days = cal.timeInMillis
    cal.timeInMillis = startOfToday
    cal.add(Calendar.DAY_OF_MONTH, -30)
    val startOf30Days = cal.timeInMillis

    // Reuse the window for adjacent rows in the same calendar month.
    var cachedMonthStart = Long.MAX_VALUE
    var cachedMonthEnd = Long.MIN_VALUE
    var cachedMonthList: ArrayList<SessionSummary>? = null

    for (s in sessions) {
        val ts = s.updatedAt
        when {
            s.isPinned -> pinned.add(s)
            ts >= startOfToday -> today.add(s)
            ts >= startOfYesterday -> yesterday.add(s)
            ts >= startOf7Days -> last7.add(s)
            ts >= startOf30Days -> last30.add(s)
            else -> {
                if (ts in cachedMonthStart until cachedMonthEnd && cachedMonthList != null) {
                    cachedMonthList.add(s)
                } else {
                    cal.timeInMillis = ts
                    val year = cal.get(Calendar.YEAR)
                    val month1 = cal.get(Calendar.MONTH) + 1
                    cal.set(Calendar.DAY_OF_MONTH, 1)
                    cal.set(Calendar.HOUR_OF_DAY, 0)
                    cal.set(Calendar.MINUTE, 0)
                    cal.set(Calendar.SECOND, 0)
                    cal.set(Calendar.MILLISECOND, 0)
                    val mStart = cal.timeInMillis
                    cal.add(Calendar.MONTH, 1)
                    val mEnd = cal.timeInMillis
                    val ym = if (month1 < 10) "$year-0$month1" else "$year-$month1"
                    val list = byMonth.getOrPut(ym) { ArrayList() }
                    list.add(s)
                    cachedMonthStart = mStart
                    cachedMonthEnd = mEnd
                    cachedMonthList = list
                }
            }
        }
    }

    val isEn = locale == AppLocale.EN_US
    val rows = ArrayList<DrawerRow>(sessions.size + byMonth.size + 6)
    var firstGroupEmitted = false

    fun appendGroup(key: String, label: String, items: List<SessionSummary>) {
        if (items.isEmpty()) return
        rows.add(DrawerRow.Header(key = "hdr_$key", label = label, isFirstGroup = !firstGroupEmitted))
        firstGroupEmitted = true
        for (item in items) {
            rows.add(DrawerRow.Session(item))
        }
    }

    appendGroup("pinned", if (isEn) "Pinned" else "置顶", pinned)
    appendGroup("today", if (isEn) "Today" else "今天", today)
    appendGroup("yesterday", if (isEn) "Yesterday" else "昨天", yesterday)
    appendGroup("7d", if (isEn) "Last 7 Days" else "7 天内", last7)
    appendGroup("30d", if (isEn) "Last 30 Days" else "30 天内", last30)
    for ((ym, list) in byMonth) {
        appendGroup("m_$ym", ym, list)
    }

    return DrawerRowsSnapshot(
        rows = rows,
        visibleSessionCount = sessions.size,
        version = version,
    )
}
