package com.rankchord.nuwa.nativeapp.viewmodel

import androidx.compose.runtime.Immutable
import com.rankchord.nuwa.nativeapp.data.HistorySearchNotice
import com.rankchord.nuwa.nativeapp.data.SearchHit
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import java.util.Calendar

@Immutable
data class HistoryPaging(
    val newer: Boolean = false,
    val older: Boolean = false,
    val loading: Boolean = false,
    val positionVersion: Long = 0L,
)

/** Paging and search apply to exactly one snapshot of the catalog. */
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

@Immutable
sealed class DrawerRow {
    abstract val key: String
    abstract val contentType: String

    @Immutable
    data class Header(
        override val key: String,
        val label: String,
        val isFirstGroup: Boolean,
    ) : DrawerRow() {
        override val contentType: String get() = "drawer_header"
    }

    @Immutable
    data class Session(
        val summary: SessionSummary,
    ) : DrawerRow() {
        override val key: String get() = summary.id
        override val contentType: String get() = "drawer_session"
    }
}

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

/** One pass over a recency-sorted catalog. Calendar boundaries use local civil days. */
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
