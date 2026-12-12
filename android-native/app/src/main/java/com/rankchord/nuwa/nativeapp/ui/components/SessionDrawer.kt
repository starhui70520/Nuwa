package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.CallSplit
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Download
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.MoreHoriz
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material.icons.rounded.RadioButtonUnchecked
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.data.SearchHit
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import com.rankchord.nuwa.nativeapp.ui.screens.RankChordAvatarImage
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import java.util.Calendar

private val SessionRowShape = RoundedCornerShape(16.dp)
private val ActionButtonShape = RoundedCornerShape(10.dp)
private val AccountRowShape = RoundedCornerShape(14.dp)
private val MultiSelectGlyphShape = RoundedCornerShape(8.dp)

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

/**
 * O(N) zero-`SimpleDateFormat` recency bucketer with O(1)-amortized monotonic month tracking
 * (1:1 parity with iOS `SessionListStore`). Groups 2,000+ historical sessions in <0.3ms
 * with zero per-item `Date` / `SimpleDateFormat` / `Calendar` allocations.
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

    // Monotonic month window cache: sorted descending catalogs hit the same [mStart, mEnd) ~99% of the time.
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

@Composable
fun SessionDrawer(
    snapshot: DrawerRowsSnapshot,
    totalSessionCount: Int,
    activeSessionId: String?,
    searchQuery: String,
    isSearching: Boolean,
    searchHitsBySessionId: Map<String, SearchHit> = emptyMap(),
    settings: AppSettings,
    onSearchChange: (String) -> Unit,
    onNewChat: () -> Unit,
    onSelectSession: (String, String?) -> Unit,
    onTogglePin: (String) -> Unit,
    onBatchSetPinned: (Set<String>, Boolean) -> Unit,
    onBranchSession: (String) -> Unit,
    onRequestRename: (SessionSummary) -> Unit,
    onExportSession: (SessionSummary) -> Unit,
    onBatchExport: (Set<String>) -> Unit,
    onShareSession: (SessionSummary) -> Unit,
    onDeleteSession: (String) -> Unit,
    onBatchDelete: (Set<String>) -> Unit,
    onOpenSettings: () -> Unit,
    onOpenBalance: () -> Unit,
    headerContent: (@Composable () -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val classicUi = LocalNuwaClassicUi.current
    val locale = settings.locale
    val listState = rememberLazyListState()
    var multiSelectMode by remember { mutableStateOf(false) }
    var selectedIds by remember { mutableStateOf<Set<String>>(emptySet()) }
    var menuSessionId by remember { mutableStateOf<String?>(null) }
    var deleteConfirmSingle by remember { mutableStateOf<SessionSummary?>(null) }
    var deleteConfirmBatch by remember { mutableStateOf(false) }
    val untitledLabel = remember(locale) { L10n.t("untitledChat", locale) }

    Column(
        modifier = modifier
            .fillMaxHeight()
            .background(palette.sidebarFill)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        // Top Search Capsule OR Multi-select header
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp)
                .padding(top = 10.dp, bottom = 12.dp),
        ) {
            if (multiSelectMode) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        text = if (locale == AppLocale.EN_US) "${selectedIds.size} selected" else "已选择 ${selectedIds.size} 个对话",
                        fontSize = 17.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                    )
                    Box(
                        modifier = Modifier
                            .size(36.dp)
                            .nuwaGlassSurface(palette, CircleShape, elevation = 4.dp)
                            .clickable {
                                multiSelectMode = false
                                selectedIds = emptySet()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            if (classicUi) ClassicWebViewIcons.CloseOutline16 else Icons.Rounded.Close,
                            contentDescription = "退出多选",
                            tint = palette.labelPrimary,
                            modifier = Modifier.size(if (classicUi) 16.dp else 18.dp),
                        )
                    }
                }
            } else {
                val searchBorderColor = if (classicUi) {
                    if (palette.isDark) Color(0x14FFFFFF) else Color(0x0D000000)
                } else {
                    palette.controlBorder
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 44.dp)
                        .clip(CircleShape)
                        .background(palette.sidebarSearchFill)
                        .border(if (classicUi) 1.dp else 0.75.dp, searchBorderColor, CircleShape)
                        .padding(horizontal = 14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Icon(
                        if (classicUi) ClassicWebViewIcons.SearchOutline16 else Icons.Rounded.Search,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(if (classicUi) 16.dp else 18.dp),
                    )
                    BasicTextField(
                        value = searchQuery,
                        onValueChange = onSearchChange,
                        singleLine = true,
                        textStyle = TextStyle(color = palette.labelPrimary, fontSize = 15.sp),
                        cursorBrush = SolidColor(palette.brand),
                        modifier = Modifier.weight(1f),
                        decorationBox = { inner ->
                            if (searchQuery.isEmpty()) {
                                Text(L10n.t("searchPlaceholder", locale), fontSize = 15.sp, color = palette.labelTertiary)
                            }
                            inner()
                        },
                    )
                    if (searchQuery.isNotEmpty()) {
                        Icon(
                            imageVector = if (classicUi) ClassicWebViewIcons.CloseFill14 else Icons.Rounded.Close,
                            contentDescription = "清空搜索",
                            tint = palette.labelTertiary,
                            modifier = Modifier
                                .size(if (classicUi) 15.dp else 17.dp)
                                .clickable { onSearchChange("") },
                        )
                    }
                }
            }
        }

        // Session List OR Empty States (Classic v0.1.39 uses clean flex column; Modern uses overlaid gradient transition)
        val footerContent: @Composable () -> Unit = {
            if (multiSelectMode) {
                val allSelectedPinned = remember(selectedIds, snapshot.version) {
                    if (selectedIds.isEmpty()) {
                        false
                    } else {
                        var matched = 0
                        var allPinned = true
                        for (r in snapshot.rows) {
                            if (r is DrawerRow.Session && r.summary.id in selectedIds) {
                                matched += 1
                                if (!r.summary.isPinned) {
                                    allPinned = false
                                    break
                                }
                                if (matched == selectedIds.size) break
                            }
                        }
                        matched > 0 && allPinned
                    }
                }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 44.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .height(44.dp)
                            .clip(ActionButtonShape)
                            .clickable(enabled = selectedIds.isNotEmpty()) {
                                onBatchSetPinned(selectedIds, !allSelectedPinned)
                                multiSelectMode = false
                                selectedIds = emptySet()
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = L10n.t(if (allSelectedPinned) "unpin" else "pin", locale),
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Medium,
                            color = if (selectedIds.isEmpty()) palette.labelTertiary else palette.labelPrimary,
                        )
                    }
                    Box(modifier = Modifier.width(0.75.dp).height(18.dp).background(palette.controlBorder))
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .height(44.dp)
                            .clip(ActionButtonShape)
                            .clickable(enabled = selectedIds.isNotEmpty()) {
                                val ids = selectedIds
                                multiSelectMode = false
                                selectedIds = emptySet()
                                onBatchExport(ids)
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = "导出",
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Medium,
                            color = if (selectedIds.isEmpty()) palette.labelTertiary else palette.labelPrimary,
                        )
                    }
                    Box(modifier = Modifier.width(0.75.dp).height(18.dp).background(palette.controlBorder))
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .height(44.dp)
                            .clip(ActionButtonShape)
                            .clickable(enabled = selectedIds.isNotEmpty()) { deleteConfirmBatch = true },
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = L10n.t("delete", locale),
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Medium,
                            color = if (selectedIds.isEmpty()) palette.labelTertiary else palette.error,
                        )
                    }
                }
            } else {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = if (classicUi) 48.dp else 50.dp)
                        .clip(AccountRowShape)
                        .clickable(onClick = onOpenSettings)
                        .padding(horizontal = 4.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    RankChordAvatarImage(
                        urlString = if (settings.isUsingRankAIFree) settings.rcUser?.avatarUrl else null,
                        size = if (classicUi) 32.dp else 34.dp,
                        useDeepSeekDefault = settings.isUsingDeepSeekAccount,
                    )
                    Text(
                        text = settings.profileDisplayName,
                        fontSize = if (classicUi) 15.sp else 15.5.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    val balText = settings.visibleBalanceText
                    if (balText != null) {
                        val isLow = settings.cachedBalance?.isLow == true
                        val balTint = when {
                            isLow -> palette.error
                            classicUi -> if (palette.isDark) Color(0xFF85A5FF) else Color(0xFF4D6BFE)
                            else -> palette.brandText
                        }
                        val balBg = when {
                            isLow -> palette.error.copy(alpha = 0.14f)
                            classicUi -> Color(0xFF4D6BFE).copy(alpha = if (palette.isDark) 0.18f else 0.10f)
                            else -> palette.brand.copy(alpha = 0.14f)
                        }
                        Text(
                            text = balText,
                            fontSize = 12.sp,
                            fontWeight = FontWeight.Medium,
                            color = balTint,
                            style = TextStyle(fontFeatureSettings = "tnum"),
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(balBg)
                                .clickable(onClick = onOpenBalance)
                                .padding(horizontal = 8.dp, vertical = 3.dp),
                        )
                    }
                    Icon(
                        if (classicUi) ClassicWebViewIcons.EllipsisOutline16 else Icons.Rounded.MoreHoriz,
                        contentDescription = "设置",
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(if (classicUi) 16.dp else 18.dp),
                    )
                }
            }
        }

        Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
            val emptyBottomPad = if (classicUi) 12.dp else 68.dp
            when {
                isSearching && snapshot.visibleSessionCount == 0 -> {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(bottom = emptyBottomPad),
                        contentAlignment = Alignment.Center,
                    ) {
                        CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.brand)
                    }
                }
                totalSessionCount == 0 -> {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(
                            start = 12.dp,
                            end = 12.dp,
                            top = 4.dp,
                            bottom = emptyBottomPad,
                        ),
                        horizontalAlignment = Alignment.CenterHorizontally,
                    ) {
                        if (!multiSelectMode && searchQuery.isBlank() && headerContent != null) {
                            item(key = "__character_creation_hub_empty__", contentType = "studio_hub") {
                                Box(modifier = Modifier.fillMaxWidth().padding(bottom = 16.dp)) {
                                    headerContent()
                                }
                            }
                        }
                        item(key = "__empty_placeholder__", contentType = "empty_state") {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 12.dp, vertical = 28.dp),
                                horizontalAlignment = Alignment.CenterHorizontally,
                                verticalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                Text(L10n.t("emptyTitle", locale), fontSize = 16.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                                Text(
                                    text = L10n.t("emptySubtitle", locale),
                                    fontSize = 14.sp,
                                    color = palette.labelTertiary,
                                    textAlign = TextAlign.Center,
                                    lineHeight = 20.sp,
                                )
                                Spacer(modifier = Modifier.height(6.dp))
                                Box(
                                    modifier = Modifier
                                        .heightIn(min = 40.dp)
                                        .clip(CircleShape)
                                        .background(palette.brand)
                                        .clickable(onClick = onNewChat)
                                        .padding(horizontal = 20.dp, vertical = 10.dp),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text(L10n.t("newChat", locale), fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                                }
                            }
                        }
                    }
                }
                snapshot.visibleSessionCount == 0 -> {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(bottom = emptyBottomPad),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(L10n.t("emptySearch", locale), fontSize = 14.sp, color = palette.labelTertiary)
                    }
                }
                else -> {
                    LazyColumn(
                        state = listState,
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(
                            start = 12.dp,
                            end = 12.dp,
                            top = 4.dp,
                            bottom = if (classicUi) 10.dp else 82.dp,
                        ),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        if (!multiSelectMode && searchQuery.isBlank() && headerContent != null) {
                            item(key = "__character_creation_hub__", contentType = "studio_hub") {
                                headerContent()
                            }
                        }
                        items(
                            items = snapshot.rows,
                            key = { it.key },
                            contentType = { it.contentType },
                        ) { row ->
                            when (row) {
                                is DrawerRow.Header -> {
                                    DrawerHeaderRow(
                                        label = row.label,
                                        isFirstGroup = row.isFirstGroup,
                                        showMultiSelect = row.isFirstGroup && !multiSelectMode,
                                        palette = palette,
                                        classicUi = classicUi,
                                        onEnterMultiSelect = {
                                            menuSessionId = null
                                            multiSelectMode = true
                                            selectedIds = emptySet()
                                        },
                                    )
                                }
                                is DrawerRow.Session -> {
                                    val summary = row.summary
                                    val isActive = summary.id == activeSessionId
                                    val isChecked = multiSelectMode && (summary.id in selectedIds)
                                    val showMenu = menuSessionId == summary.id
                                    val searchHit = if (searchQuery.isNotBlank()) searchHitsBySessionId[summary.id] else null
                                    DrawerSessionRow(
                                        summary = summary,
                                        untitledLabel = untitledLabel,
                                        isActive = isActive,
                                        multiSelectMode = multiSelectMode,
                                        isChecked = isChecked,
                                        showMenu = showMenu,
                                        searchHit = searchHit,
                                        locale = locale,
                                        palette = palette,
                                        classicUi = classicUi,
                                        onClick = {
                                            if (multiSelectMode) {
                                                selectedIds = if (isChecked) selectedIds - summary.id else selectedIds + summary.id
                                            } else {
                                                onSelectSession(
                                                    summary.id,
                                                    searchHit?.takeIf { !it.matchedTitle }?.messageId,
                                                )
                                            }
                                        },
                                        onOpenMenu = {
                                            if (!multiSelectMode) menuSessionId = summary.id
                                        },
                                        onDismissMenu = {
                                            if (menuSessionId == summary.id) menuSessionId = null
                                        },
                                        onTogglePin = {
                                            menuSessionId = null
                                            onTogglePin(summary.id)
                                        },
                                        onBranchSession = {
                                            menuSessionId = null
                                            onBranchSession(summary.id)
                                        },
                                        onStartMultiSelect = {
                                            menuSessionId = null
                                            multiSelectMode = true
                                            selectedIds = setOf(summary.id)
                                        },
                                        onRequestRename = {
                                            menuSessionId = null
                                            onRequestRename(summary)
                                        },
                                        onExportSession = {
                                            menuSessionId = null
                                            onExportSession(summary)
                                        },
                                        onShareSession = {
                                            menuSessionId = null
                                            onShareSession(summary)
                                        },
                                        onRequestDelete = {
                                            menuSessionId = null
                                            deleteConfirmSingle = summary
                                        },
                                    )
                                }
                            }
                        }
                    }

                    if (!classicUi) {
                        // Top soft fade under search header (Modern only)
                        val topFadeBrush = remember(palette.sidebarFill) {
                            Brush.verticalGradient(
                                0.0f to palette.sidebarFill,
                                0.55f to palette.sidebarFill.copy(alpha = 0.45f),
                                1.0f to palette.sidebarFill.copy(alpha = 0f),
                            )
                        }
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopCenter)
                                .fillMaxWidth()
                                .height(14.dp)
                                .background(topFadeBrush),
                        )
                    }
                }
            }

            if (!classicUi) {
                // Bottom Multi-Select Bar OR User Account Row with smooth vertical gradient transition (Modern)
                val footerGradientBrush = remember(palette.sidebarFill) {
                    Brush.verticalGradient(
                        0.0f to palette.sidebarFill.copy(alpha = 0f),
                        0.22f to palette.sidebarFill.copy(alpha = 0.52f),
                        0.44f to palette.sidebarFill.copy(alpha = 0.90f),
                        0.64f to palette.sidebarFill,
                        1.0f to palette.sidebarFill,
                    )
                }
                Column(
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .fillMaxWidth()
                        .background(footerGradientBrush)
                        .padding(horizontal = 16.dp)
                        .padding(top = 26.dp, bottom = 10.dp),
                ) {
                    footerContent()
                }
            }
        }

        if (classicUi) {
            // Classic v0.1.39 clean solid bottom flex footer (no gradient covering rows)
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(palette.sidebarFill)
                    .padding(horizontal = 16.dp, vertical = 10.dp),
            ) {
                footerContent()
            }
        }
    }

    deleteConfirmSingle?.let { target ->
        AlertDialog(
            onDismissRequest = { deleteConfirmSingle = null },
            title = { Text("永久删除对话") },
            text = { Text("删除后，该对话将不可恢复。确认删除吗？") },
            confirmButton = {
                TextButton(onClick = {
                    onDeleteSession(target.id)
                    deleteConfirmSingle = null
                }) { Text("删除", color = palette.error) }
            },
            dismissButton = {
                TextButton(onClick = { deleteConfirmSingle = null }) { Text("取消") }
            },
        )
    }

    if (deleteConfirmBatch) {
        AlertDialog(
            onDismissRequest = { deleteConfirmBatch = false },
            title = { Text("删除选中的 ${selectedIds.size} 个对话") },
            text = { Text("删除后将无法恢复，确认继续吗？") },
            confirmButton = {
                TextButton(onClick = {
                    onBatchDelete(selectedIds)
                    selectedIds = emptySet()
                    multiSelectMode = false
                    deleteConfirmBatch = false
                }) { Text("删除", color = palette.error) }
            },
            dismissButton = {
                TextButton(onClick = { deleteConfirmBatch = false }) { Text("取消") }
            },
        )
    }
}

@Composable
private fun DrawerHeaderRow(
    label: String,
    isFirstGroup: Boolean,
    showMultiSelect: Boolean,
    palette: NuwaPalette,
    classicUi: Boolean = false,
    onEnterMultiSelect: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(
                start = if (classicUi) 10.dp else 12.dp,
                end = 8.dp,
                top = if (isFirstGroup) 4.dp else if (classicUi) 14.dp else 18.dp,
                bottom = if (classicUi) 3.dp else 6.dp,
            ),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = label,
            fontSize = 13.sp,
            fontWeight = FontWeight.Medium,
            color = palette.labelTertiary,
        )
        if (showMultiSelect) {
            if (classicUi) {
                Box(
                    modifier = Modifier
                        .size(width = 32.dp, height = 28.dp)
                        .clip(MultiSelectGlyphShape)
                        .clickable(onClick = onEnterMultiSelect),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = ClassicWebViewIcons.MultiSelectOutline16,
                        contentDescription = "多选",
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(16.dp),
                    )
                }
            } else {
                MultiSelectGlyphButton(onClick = onEnterMultiSelect)
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun DrawerSessionRow(
    summary: SessionSummary,
    untitledLabel: String,
    isActive: Boolean,
    multiSelectMode: Boolean,
    isChecked: Boolean,
    showMenu: Boolean,
    searchHit: SearchHit?,
    locale: AppLocale,
    palette: NuwaPalette,
    classicUi: Boolean = false,
    onClick: () -> Unit,
    onOpenMenu: () -> Unit,
    onDismissMenu: () -> Unit,
    onTogglePin: () -> Unit,
    onBranchSession: () -> Unit,
    onStartMultiSelect: () -> Unit,
    onRequestRename: () -> Unit,
    onExportSession: () -> Unit,
    onShareSession: () -> Unit,
    onRequestDelete: () -> Unit,
) {
    val bgColor = when {
        multiSelectMode && isChecked -> palette.sidebarActive.copy(alpha = 0.65f)
        !multiSelectMode && isActive -> palette.sidebarActive
        else -> Color.Transparent
    }
    val activeLabelColor = if (classicUi) palette.sidebarActiveText else palette.brandText
    val showEllipsisBtn = !multiSelectMode && (classicUi || isActive)
    Box {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = if (classicUi) 44.dp else 46.dp)
                .clip(SessionRowShape)
                .background(bgColor)
                .combinedClickable(
                    onClick = onClick,
                    onLongClick = onOpenMenu,
                )
                .padding(
                    start = 14.dp,
                    end = if (showEllipsisBtn) 8.dp else 14.dp,
                    top = 6.dp,
                    bottom = 6.dp,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            if (multiSelectMode) {
                if (classicUi) {
                    Box(
                        modifier = Modifier
                            .size(18.dp)
                            .clip(CircleShape)
                            .background(if (isChecked) palette.brand else Color.Transparent)
                            .then(
                                if (!isChecked) Modifier.border(1.5.dp, palette.labelTertiary, CircleShape)
                                else Modifier
                            ),
                        contentAlignment = Alignment.Center,
                    ) {
                        if (isChecked) {
                            Icon(
                                imageVector = ClassicWebViewIcons.CheckMark12,
                                contentDescription = null,
                                tint = Color.White,
                                modifier = Modifier.size(12.dp),
                            )
                        }
                    }
                } else {
                    Icon(
                        imageVector = if (isChecked) Icons.Rounded.CheckCircle else Icons.Rounded.RadioButtonUnchecked,
                        contentDescription = null,
                        tint = if (isChecked) palette.brand else palette.labelTertiary,
                        modifier = Modifier.size(20.dp),
                    )
                }
            } else if (summary.isPinned) {
                Icon(
                    imageVector = if (classicUi) ClassicWebViewIcons.PinOutline16 else Icons.Rounded.PushPin,
                    contentDescription = null,
                    tint = if (isActive && classicUi) activeLabelColor else palette.brandText,
                    modifier = Modifier.size(13.dp),
                )
            }

            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                val rawTitle = summary.title.ifBlank { untitledLabel }
                val titleColor = if (isActive && !multiSelectMode) activeLabelColor else palette.labelPrimary
                if (searchHit != null && searchHit.matchedTitle && searchHit.highlightEnd > searchHit.highlightStart) {
                    val annotatedTitle = remember(rawTitle, searchHit, palette.brandText, titleColor) {
                        val s = searchHit.snippetText
                        val hs = searchHit.highlightStart.coerceIn(0, s.length)
                        val he = searchHit.highlightEnd.coerceIn(hs, s.length)
                        buildAnnotatedString {
                            append(s.substring(0, hs))
                            withStyle(SpanStyle(color = palette.brandText, fontWeight = FontWeight.SemiBold)) {
                                append(s.substring(hs, he))
                            }
                            append(s.substring(he))
                        }
                    }
                    Text(
                        text = annotatedTitle,
                        fontSize = if (classicUi) 16.sp else 15.5.sp,
                        fontWeight = if (classicUi) FontWeight.Normal else if (isActive && !multiSelectMode) FontWeight.Medium else FontWeight.Normal,
                        color = titleColor,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                } else {
                    Text(
                        text = rawTitle,
                        fontSize = if (classicUi) 16.sp else 15.5.sp,
                        fontWeight = if (classicUi) FontWeight.Normal else if (isActive && !multiSelectMode) FontWeight.Medium else FontWeight.Normal,
                        color = titleColor,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }

                if (searchHit != null && !searchHit.matchedTitle && searchHit.snippetText.isNotEmpty()) {
                    val annotatedSnippet = remember(searchHit, palette.brandText, palette.labelTertiary) {
                        val s = searchHit.snippetText
                        val hs = searchHit.highlightStart.coerceIn(0, s.length)
                        val he = searchHit.highlightEnd.coerceIn(hs, s.length)
                        buildAnnotatedString {
                            append(s.substring(0, hs))
                            if (he > hs) {
                                withStyle(SpanStyle(color = palette.brandText, fontWeight = FontWeight.SemiBold)) {
                                    append(s.substring(hs, he))
                                }
                            }
                            append(s.substring(he))
                        }
                    }
                    Text(
                        text = annotatedSnippet,
                        fontSize = 12.sp,
                        lineHeight = 16.sp,
                        color = palette.labelTertiary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            if (showEllipsisBtn) {
                Box(
                    modifier = Modifier
                        .size(30.dp)
                        .clip(CircleShape)
                        .clickable(onClick = onOpenMenu),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = if (classicUi) ClassicWebViewIcons.EllipsisOutline16 else Icons.Rounded.MoreHoriz,
                        contentDescription = "更多操作",
                        tint = if (isActive) activeLabelColor.copy(alpha = 0.85f) else palette.labelTertiary,
                        modifier = Modifier.size(if (classicUi) 16.dp else 18.dp),
                    )
                }
            }
        }

        if (showMenu) {
            DropdownMenu(
                expanded = true,
                onDismissRequest = onDismissMenu,
                containerColor = palette.cardBg,
            ) {
                DropdownMenuItem(
                    text = { Text(L10n.t(if (summary.isPinned) "unpin" else "pin", locale), color = palette.labelPrimary) },
                    leadingIcon = { Icon(if (classicUi) ClassicWebViewIcons.PinOutline16 else Icons.Rounded.PushPin, null, tint = palette.labelSecondary, modifier = Modifier.size(if (classicUi) 16.dp else 18.dp)) },
                    onClick = onTogglePin,
                )
                DropdownMenuItem(
                    text = { Text(L10n.t("branchSession", locale), color = palette.labelPrimary) },
                    leadingIcon = { Icon(Icons.AutoMirrored.Rounded.CallSplit, null, tint = palette.labelSecondary, modifier = Modifier.size(18.dp)) },
                    onClick = onBranchSession,
                )
                DropdownMenuItem(
                    text = { Text(L10n.t("multiSelect", locale), color = palette.labelPrimary) },
                    leadingIcon = { Icon(if (classicUi) ClassicWebViewIcons.MultiSelectOutline16 else Icons.Rounded.CheckCircle, null, tint = palette.labelSecondary, modifier = Modifier.size(if (classicUi) 16.dp else 18.dp)) },
                    onClick = onStartMultiSelect,
                )
                DropdownMenuItem(
                    text = { Text(L10n.t("rename", locale), color = palette.labelPrimary) },
                    leadingIcon = { Icon(if (classicUi) ClassicWebViewIcons.EditOutline16 else Icons.Rounded.Edit, null, tint = palette.labelSecondary, modifier = Modifier.size(if (classicUi) 16.dp else 18.dp)) },
                    onClick = onRequestRename,
                )
                DropdownMenuItem(
                    text = { Text(L10n.t("exportSession", locale), color = palette.labelPrimary) },
                    leadingIcon = { Icon(if (classicUi) ClassicWebViewIcons.DownloadOutline16 else Icons.Rounded.Download, null, tint = palette.labelSecondary, modifier = Modifier.size(if (classicUi) 16.dp else 18.dp)) },
                    onClick = onExportSession,
                )
                DropdownMenuItem(
                    text = { Text("分享对话", color = palette.labelPrimary) },
                    leadingIcon = { Icon(Icons.Rounded.Share, null, tint = palette.labelSecondary, modifier = Modifier.size(18.dp)) },
                    onClick = onShareSession,
                )
                DropdownMenuItem(
                    text = { Text(L10n.t("delete", locale), color = palette.error) },
                    leadingIcon = { Icon(if (classicUi) ClassicWebViewIcons.TrashOutline16 else Icons.Rounded.Delete, null, tint = palette.error, modifier = Modifier.size(if (classicUi) 16.dp else 18.dp)) },
                    onClick = onRequestDelete,
                )
            }
        }
    }
}

@Composable
private fun MultiSelectGlyphButton(onClick: () -> Unit) {
    val palette = LocalNuwaPalette.current
    Column(
        modifier = Modifier
            .size(width = 32.dp, height = 28.dp)
            .clip(MultiSelectGlyphShape)
            .clickable(onClick = onClick),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterVertically),
    ) {
        repeat(2) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp)) {
                Box(modifier = Modifier.size(5.dp).border(1.2.dp, palette.labelTertiary, CircleShape))
                Box(modifier = Modifier.width(8.dp).height(1.5.dp).clip(CircleShape).background(palette.labelTertiary))
            }
        }
    }
}
