package com.rankchord.nuwa.nativeapp.ui.components

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.viewmodel.DrawerRow
import com.rankchord.nuwa.nativeapp.viewmodel.buildDrawerRowsSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Calendar

/**
 * 侧边栏历史会话时间分组与万级会话快照性能测试套件（`DrawerGroupingPerfTest`）。
 *
 * - 模块职责：验证 `buildDrawerRowsSnapshot` 按置顶、今天、昨天、7 天内、30 天内及 `YYYY-MM` 月份归档生成扁平化列表行（`DrawerRow`）的中英文分组准确性与超大规模吞吐性能。
 * - 调用链与依赖：被 `ChatViewModel` 在后台构建侧边栏快照（`_drawerState`）并交由 `SessionDrawer` `LazyColumn` 直接渲染。
 * - 核心约束：
 *   1. 置顶会话无论更新时间多早一律归入顶部分组并按置顶时间排前，仅首个分组 Header 的 `isFirstGroup = true`。
 *   2. 30 天之前的历史会话按自然年月（`YYYY-MM`）合并同类分组；2,071 条与 10,000 条历史会话的全量扁平快照构建必须分别控制在 25ms 与 80ms 以内。
 */
class DrawerGroupingPerfTest {

    /**
     * 验证置顶、今日、昨日、7 天内、30 天内及跨年历史月份在中英文双语环境下生成精确的分组标题序列与首组标记。
     */
    @Test
    fun groupsPinnedRecencyAndMonthsAccurately() {
        val cal = Calendar.getInstance().apply {
            set(2026, Calendar.DECEMBER, 11, 14, 30, 0)
            set(Calendar.MILLISECOND, 0)
        }
        val nowMs = cal.timeInMillis
        val dayMs = 86_400_000L

        val summaries = listOf(
            SessionSummary("p1", "Pinned Old", nowMs - 200 * dayMs, nowMs - 200 * dayMs, isPinned = true, pinnedAt = nowMs),
            SessionSummary("t1", "Today 1", nowMs - 3600_000L, nowMs - 3600_000L, isPinned = false, pinnedAt = null),
            SessionSummary("y1", "Yesterday 1", nowMs - dayMs, nowMs - dayMs, isPinned = false, pinnedAt = null),
            SessionSummary("w1", "5 Days Ago", nowMs - 5 * dayMs, nowMs - 5 * dayMs, isPinned = false, pinnedAt = null),
            SessionSummary("m0", "20 Days Ago", nowMs - 20 * dayMs, nowMs - 20 * dayMs, isPinned = false, pinnedAt = null),
            SessionSummary("oct1", "Oct Late", nowMs - 45 * dayMs, nowMs - 45 * dayMs, isPinned = false, pinnedAt = null),
            SessionSummary("oct2", "Oct Early", nowMs - 55 * dayMs, nowMs - 55 * dayMs, isPinned = false, pinnedAt = null),
            SessionSummary("jan1", "Jan 2025", Calendar.getInstance().apply { set(2025, Calendar.JANUARY, 15, 12, 0, 0) }.timeInMillis, Calendar.getInstance().apply { set(2025, Calendar.JANUARY, 15, 12, 0, 0) }.timeInMillis, isPinned = false, pinnedAt = null),
        )

        val zh = buildDrawerRowsSnapshot(summaries, AppLocale.ZH_CN, nowMs = nowMs, version = 7L)
        assertEquals(8, zh.visibleSessionCount)
        assertEquals(7L, zh.version)
        val zhHeaders = zh.rows.filterIsInstance<DrawerRow.Header>()
        assertEquals(
            listOf("置顶", "今天", "昨天", "7 天内", "30 天内", "2026-10", "2025-01"),
            zhHeaders.map { it.label },
        )
        assertTrue(zhHeaders.first().isFirstGroup)
        assertTrue(zhHeaders.drop(1).none { it.isFirstGroup })

        val en = buildDrawerRowsSnapshot(summaries, AppLocale.EN_US, nowMs = nowMs, version = 8L)
        assertEquals(
            listOf("Pinned", "Today", "Yesterday", "Last 7 Days", "Last 30 Days", "2026-10", "2025-01"),
            en.rows.filterIsInstance<DrawerRow.Header>().map { it.label },
        )
    }

    /**
     * 压测 2,071 条与 10,000 条跨年历史会话在 `buildDrawerRowsSnapshot` 中的单次分组扁平化耗时，确保无卡顿。
     */
    @Test
    fun groups2071And10000HistoricalSessionsInSubMillisecondRange() {
        val nowMs = 1_796_918_400_000L
        val summaries2071 = List(2071) { idx ->
            val ts = nowMs - idx * 36_000_000L // ~10 hours apart spanning ~2.3 years
            SessionSummary(
                id = "s_$idx",
                title = "历史对话 #$idx",
                createdAt = ts,
                updatedAt = ts,
                isPinned = idx < 3,
                pinnedAt = if (idx < 3) nowMs - idx * 1000L else null,
            )
        }
        // Warmup JIT
        repeat(5) { buildDrawerRowsSnapshot(summaries2071, AppLocale.ZH_CN, nowMs = nowMs) }

        val t0 = System.nanoTime()
        val snap = buildDrawerRowsSnapshot(summaries2071, AppLocale.ZH_CN, nowMs = nowMs, version = 1L)
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0
        assertEquals(2071, snap.visibleSessionCount)
        assertEquals(2071, snap.rows.count { it is DrawerRow.Session })
        assertTrue("Expected < 25ms for 2,071 sessions, took ${elapsedMs}ms", elapsedMs < 25.0)
        println("DrawerGroupingPerfTest: 2,071 sessions grouped in ${"%.3f".format(elapsedMs)} ms (${snap.rows.size} flat rows)")

        val summaries10k = List(10_000) { idx ->
            val ts = nowMs - idx * 14_400_000L
            SessionSummary(
                id = "m_$idx",
                title = "Mega #$idx",
                createdAt = ts,
                updatedAt = ts,
                isPinned = false,
                pinnedAt = null,
            )
        }
        val t1 = System.nanoTime()
        val snap10k = buildDrawerRowsSnapshot(summaries10k, AppLocale.ZH_CN, nowMs = nowMs, version = 2L)
        val elapsed10kMs = (System.nanoTime() - t1) / 1_000_000.0
        assertEquals(10_000, snap10k.visibleSessionCount)
        assertTrue("Expected < 80ms for 10,000 sessions, took ${elapsed10kMs}ms", elapsed10kMs < 80.0)
        println("DrawerGroupingPerfTest: 10,000 sessions grouped in ${"%.3f".format(elapsed10kMs)} ms (${snap10k.rows.size} flat rows)")
    }
}
