package com.rankchord.nuwa.nativeapp.ui.components

import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.viewmodel.DrawerRow
import com.rankchord.nuwa.nativeapp.viewmodel.buildDrawerRowsSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Calendar

class DrawerGroupingPerfTest {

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
