package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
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
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.R
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.ui.screens.RankChordAvatarImage
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

private data class SessionGroup(
    val key: String,
    val label: String,
    val items: List<ChatSession>,
)

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun SessionDrawer(
    sessions: List<ChatSession>,
    activeSessionId: String?,
    searchQuery: String,
    searchMatchedIds: Set<String>?,
    isSearching: Boolean,
    settings: AppSettings,
    onSearchChange: (String) -> Unit,
    onNewChat: () -> Unit,
    onSelectSession: (String) -> Unit,
    onTogglePin: (String) -> Unit,
    onBatchSetPinned: (Set<String>, Boolean) -> Unit,
    onBranchSession: (String) -> Unit,
    onRequestRename: (ChatSession) -> Unit,
    onExportSession: (ChatSession) -> Unit,
    onBatchExport: (Set<String>) -> Unit,
    onShareSession: (ChatSession) -> Unit,
    onDeleteSession: (String) -> Unit,
    onBatchDelete: (Set<String>) -> Unit,
    onOpenSettings: () -> Unit,
    onOpenBalance: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val locale = settings.locale
    var multiSelectMode by remember { mutableStateOf(false) }
    var selectedIds by remember { mutableStateOf<Set<String>>(emptySet()) }
    var deleteConfirmSingle by remember { mutableStateOf<ChatSession?>(null) }
    var deleteConfirmBatch by remember { mutableStateOf(false) }

    val visibleSessions = remember(sessions, searchQuery, searchMatchedIds) {
        if (searchQuery.isBlank()) {
            sessions
        } else if (searchMatchedIds != null) {
            sessions.filter { it.id in searchMatchedIds }
        } else {
            val q = searchQuery.trim().lowercase()
            sessions.filter { it.title.lowercase().contains(q) }
        }
    }

    val groups = remember(visibleSessions, locale) {
        groupSessionsByRecency(visibleSessions, locale)
    }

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
                        Icon(Icons.Rounded.Close, contentDescription = "退出多选", tint = palette.labelPrimary, modifier = Modifier.size(18.dp))
                    }
                }
            } else {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 44.dp)
                        .clip(CircleShape)
                        .background(palette.sidebarSearchFill)
                        .border(0.75.dp, palette.controlBorder, CircleShape)
                        .padding(horizontal = 14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Icon(Icons.Rounded.Search, contentDescription = null, tint = palette.labelTertiary, modifier = Modifier.size(18.dp))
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
                            imageVector = Icons.Rounded.Close,
                            contentDescription = "清空搜索",
                            tint = palette.labelTertiary,
                            modifier = Modifier
                                .size(17.dp)
                                .clickable { onSearchChange("") },
                        )
                    }
                }
            }
        }

        // Session List OR Empty States + Overlaid Gradient-Transition Bottom User / Multi-Select Bar
        Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
            when {
                isSearching && visibleSessions.isEmpty() -> {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(bottom = 68.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.brand)
                    }
                }
                sessions.isEmpty() -> {
                    Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(horizontal = 24.dp)
                            .padding(bottom = 68.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(10.dp, Alignment.CenterVertically),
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
                visibleSessions.isEmpty() -> {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(bottom = 68.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(L10n.t("emptySearch", locale), fontSize = 14.sp, color = palette.labelTertiary)
                    }
                }
                else -> {
                    LazyColumn(
                        modifier = Modifier.fillMaxSize(),
                        contentPadding = PaddingValues(start = 12.dp, end = 12.dp, top = 4.dp, bottom = 82.dp),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        groups.forEachIndexed { groupIdx, group ->
                            item(key = "hdr_${group.key}", contentType = "drawer_header") {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(
                                            start = 12.dp,
                                            end = 8.dp,
                                            top = if (groupIdx == 0) 4.dp else 18.dp,
                                            bottom = 6.dp,
                                        ),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                ) {
                                    Text(
                                        text = group.label,
                                        fontSize = 13.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = palette.labelTertiary,
                                    )
                                    if (groupIdx == 0 && !multiSelectMode) {
                                        MultiSelectGlyphButton(
                                            onClick = {
                                                multiSelectMode = true
                                                selectedIds = emptySet()
                                            }
                                        )
                                    }
                                }
                            }
                            items(group.items, key = { it.id }, contentType = { "drawer_session" }) { session ->
                                val isActive = session.id == activeSessionId
                                val isChecked = session.id in selectedIds
                                var showMenu by remember(session.id) { mutableStateOf(false) }

                                Box {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = 46.dp)
                                            .clip(RoundedCornerShape(16.dp))
                                            .background(
                                                when {
                                                    multiSelectMode && isChecked -> palette.sidebarActive.copy(alpha = 0.65f)
                                                    !multiSelectMode && isActive -> palette.sidebarActive
                                                    else -> Color.Transparent
                                                }
                                            )
                                            .combinedClickable(
                                                onClick = {
                                                    if (multiSelectMode) {
                                                        selectedIds = if (isChecked) selectedIds - session.id else selectedIds + session.id
                                                    } else {
                                                        onSelectSession(session.id)
                                                    }
                                                },
                                                onLongClick = {
                                                    if (!multiSelectMode) showMenu = true
                                                },
                                            )
                                            .padding(start = 14.dp, end = if (!multiSelectMode && isActive) 8.dp else 14.dp, top = 6.dp, bottom = 6.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                    ) {
                                        if (multiSelectMode) {
                                            Icon(
                                                imageVector = if (isChecked) Icons.Rounded.CheckCircle else Icons.Rounded.RadioButtonUnchecked,
                                                contentDescription = null,
                                                tint = if (isChecked) palette.brand else palette.labelTertiary,
                                                modifier = Modifier.size(20.dp),
                                            )
                                        } else if (session.isPinned) {
                                            Icon(
                                                imageVector = Icons.Rounded.PushPin,
                                                contentDescription = null,
                                                tint = palette.brandText,
                                                modifier = Modifier.size(13.dp),
                                            )
                                        }

                                        Text(
                                            text = session.title.ifBlank { L10n.t("untitledChat", locale) },
                                            fontSize = 15.5.sp,
                                            fontWeight = if (isActive && !multiSelectMode) FontWeight.Medium else FontWeight.Normal,
                                            color = if (isActive && !multiSelectMode) palette.brandText else palette.labelPrimary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                            modifier = Modifier.weight(1f),
                                        )

                                        if (!multiSelectMode && isActive) {
                                            Box(
                                                modifier = Modifier
                                                    .size(30.dp)
                                                    .clip(CircleShape)
                                                    .clickable { showMenu = true },
                                                contentAlignment = Alignment.Center,
                                            ) {
                                                Icon(
                                                    imageVector = Icons.Rounded.MoreHoriz,
                                                    contentDescription = "更多操作",
                                                    tint = palette.brandText.copy(alpha = 0.85f),
                                                    modifier = Modifier.size(18.dp),
                                                )
                                            }
                                        }
                                    }

                                    if (showMenu) {
                                        DropdownMenu(
                                            expanded = true,
                                            onDismissRequest = { showMenu = false },
                                            containerColor = palette.cardBg,
                                        ) {
                                            DropdownMenuItem(
                                                text = { Text(L10n.t(if (session.isPinned) "unpin" else "pin", locale), color = palette.labelPrimary) },
                                                leadingIcon = { Icon(Icons.Rounded.PushPin, null, tint = palette.labelSecondary, modifier = Modifier.size(18.dp)) },
                                                onClick = { showMenu = false; onTogglePin(session.id) },
                                            )
                                            DropdownMenuItem(
                                                text = { Text(L10n.t("branchSession", locale), color = palette.labelPrimary) },
                                                leadingIcon = { Icon(Icons.AutoMirrored.Rounded.CallSplit, null, tint = palette.labelSecondary, modifier = Modifier.size(18.dp)) },
                                                onClick = { showMenu = false; onBranchSession(session.id) },
                                            )
                                            DropdownMenuItem(
                                                text = { Text(L10n.t("multiSelect", locale), color = palette.labelPrimary) },
                                                leadingIcon = { Icon(Icons.Rounded.CheckCircle, null, tint = palette.labelSecondary, modifier = Modifier.size(18.dp)) },
                                                onClick = {
                                                    showMenu = false
                                                    multiSelectMode = true
                                                    selectedIds = setOf(session.id)
                                                },
                                            )
                                            DropdownMenuItem(
                                                text = { Text(L10n.t("rename", locale), color = palette.labelPrimary) },
                                                leadingIcon = { Icon(Icons.Rounded.Edit, null, tint = palette.labelSecondary, modifier = Modifier.size(18.dp)) },
                                                onClick = { showMenu = false; onRequestRename(session) },
                                            )
                                            DropdownMenuItem(
                                                text = { Text(L10n.t("exportSession", locale), color = palette.labelPrimary) },
                                                leadingIcon = { Icon(Icons.Rounded.Download, null, tint = palette.labelSecondary, modifier = Modifier.size(18.dp)) },
                                                onClick = { showMenu = false; onExportSession(session) },
                                            )
                                            DropdownMenuItem(
                                                text = { Text("分享对话", color = palette.labelPrimary) },
                                                leadingIcon = { Icon(Icons.Rounded.Share, null, tint = palette.labelSecondary, modifier = Modifier.size(18.dp)) },
                                                onClick = { showMenu = false; onShareSession(session) },
                                            )
                                            DropdownMenuItem(
                                                text = { Text(L10n.t("delete", locale), color = palette.error) },
                                                leadingIcon = { Icon(Icons.Rounded.Delete, null, tint = palette.error, modifier = Modifier.size(18.dp)) },
                                                onClick = { showMenu = false; deleteConfirmSingle = session },
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Top soft fade under search header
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

            // Bottom Multi-Select Bar OR User Account Row with smooth vertical gradient transition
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
                if (multiSelectMode) {
                    val allSelectedPinned = selectedIds.isNotEmpty() &&
                        sessions.filter { it.id in selectedIds }.all { it.isPinned }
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
                                .clip(RoundedCornerShape(10.dp))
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
                                .clip(RoundedCornerShape(10.dp))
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
                                .clip(RoundedCornerShape(10.dp))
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
                            .heightIn(min = 50.dp)
                            .clip(RoundedCornerShape(14.dp))
                            .clickable(onClick = onOpenSettings)
                            .padding(horizontal = 4.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        RankChordAvatarImage(
                            urlString = if (settings.isUsingRankAIFree) settings.rcUser?.avatarUrl else null,
                            size = 34.dp,
                        )
                        Text(
                            text = settings.profileDisplayName,
                            fontSize = 15.5.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.labelPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        val balText = settings.visibleBalanceText
                        if (balText != null) {
                            val isLow = settings.cachedBalance?.isLow == true
                            Text(
                                text = balText,
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Medium,
                                color = if (isLow) palette.error else palette.brandText,
                                style = TextStyle(fontFeatureSettings = "tnum"),
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background((if (isLow) palette.error else palette.brand).copy(alpha = 0.14f))
                                    .clickable(onClick = onOpenBalance)
                                    .padding(horizontal = 8.dp, vertical = 3.dp),
                            )
                        }
                        Icon(Icons.Rounded.MoreHoriz, contentDescription = "设置", tint = palette.labelTertiary, modifier = Modifier.size(18.dp))
                    }
                }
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
private fun MultiSelectGlyphButton(onClick: () -> Unit) {
    val palette = LocalNuwaPalette.current
    Column(
        modifier = Modifier
            .size(width = 32.dp, height = 28.dp)
            .clip(RoundedCornerShape(8.dp))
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

private fun groupSessionsByRecency(sessions: List<ChatSession>, locale: AppLocale): List<SessionGroup> {
    val pinned = mutableListOf<ChatSession>()
    val today = mutableListOf<ChatSession>()
    val yesterday = mutableListOf<ChatSession>()
    val last7 = mutableListOf<ChatSession>()
    val last30 = mutableListOf<ChatSession>()
    val byMonth = LinkedHashMap<String, MutableList<ChatSession>>()

    val cal = Calendar.getInstance()
    cal.set(Calendar.HOUR_OF_DAY, 0); cal.set(Calendar.MINUTE, 0); cal.set(Calendar.SECOND, 0); cal.set(Calendar.MILLISECOND, 0)
    val startOfToday = cal.timeInMillis
    val startOfYesterday = startOfToday - 86_400_000L
    val startOf7Days = startOfToday - 7L * 86_400_000L
    val startOf30Days = startOfToday - 30L * 86_400_000L
    val monthFmt = SimpleDateFormat("yyyy-MM", Locale.US)

    for (s in sessions) {
        when {
            s.isPinned -> pinned.add(s)
            s.updatedAt >= startOfToday -> today.add(s)
            s.updatedAt >= startOfYesterday -> yesterday.add(s)
            s.updatedAt >= startOf7Days -> last7.add(s)
            s.updatedAt >= startOf30Days -> last30.add(s)
            else -> {
                val ym = monthFmt.format(Date(s.updatedAt))
                byMonth.getOrPut(ym) { mutableListOf() }.add(s)
            }
        }
    }

    val out = mutableListOf<SessionGroup>()
    val isEn = locale == AppLocale.EN_US
    if (pinned.isNotEmpty()) out.add(SessionGroup("pinned", if (isEn) "Pinned" else "置顶", pinned))
    if (today.isNotEmpty()) out.add(SessionGroup("today", if (isEn) "Today" else "今天", today))
    if (yesterday.isNotEmpty()) out.add(SessionGroup("yesterday", if (isEn) "Yesterday" else "昨天", yesterday))
    if (last7.isNotEmpty()) out.add(SessionGroup("7d", if (isEn) "Last 7 Days" else "7 天内", last7))
    if (last30.isNotEmpty()) out.add(SessionGroup("30d", if (isEn) "Last 30 Days" else "30 天内", last30))
    for ((ym, list) in byMonth) {
        out.add(SessionGroup("m_$ym", ym, list))
    }
    return out
}
