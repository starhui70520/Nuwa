package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.BookmarkBorder
import androidx.compose.material.icons.outlined.Bookmarks
import androidx.compose.material.icons.outlined.Edit
import androidx.compose.material.icons.outlined.LocalOffer
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.outlined.Sync
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale

@Composable
internal fun ColumnScope.CharacterMemories(
    cardId: String, isNew: Boolean, entries: List<CharacterMemoryEntry>,
    allowExtract: Boolean, extracting: Boolean,
    drag: Modifier, onUpdateScroll: (() -> Int) -> Unit,
    onBack: () -> Unit, onExtract: () -> Unit,
    onSave: (CharacterMemoryEntry, CharacterMemoryEntry?, () -> Unit) -> Unit,
    onDelete: (CharacterMemoryEntry) -> Unit,
) {
    val p = LocalNuwaPalette.current
    val grid = rememberLazyGridState()
    var form by remember(cardId) { mutableStateOf<CharacterMemoryDraft?>(null) }
    val editing = form
    if (editing != null) {
        BackHandler { form = null }
        MemoryEditor(editing, isNew, drag, onUpdateScroll, { form = it }, { form = null },
            onSave = {
                editing.entry(cardId)?.let { item -> onSave(item, editing.original) { form = null } }
            },
            onDelete = { entry -> onDelete(entry); form = null })
        return
    }
    SideEffect {
        onUpdateScroll { if (grid.firstVisibleItemIndex > 0) 10_000 else grid.firstVisibleItemScrollOffset }
    }
    CharacterHeader("角色记忆", drag, onBack, action = "新增", add = true) { form = CharacterMemoryDraft() }
    BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
        val wide = maxWidth >= 560.dp
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().heightIn(min = 43.dp).padding(start = 8.dp, end = 2.dp),
                verticalAlignment = Alignment.CenterVertically) {
                val pinned = entries.count { it.slotKey.isBlank() && it.isPinned }
                Text(if (isNew) "随角色卡一起保存" else "共 ${entries.size} 条 · $pinned 条常驻",
                    Modifier.weight(1f), fontSize = 13.sp, color = p.labelSecondary)
                if (allowExtract) {
                    Row(Modifier.clip(CircleShape).clickable(enabled = !extracting, role = Role.Button, onClick = onExtract)
                        .heightIn(min = 43.dp).padding(horizontal = 10.dp),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                        if (extracting) CircularProgressIndicator(Modifier.size(15.dp), strokeWidth = 2.dp, color = p.brand)
                        else Icon(Icons.Rounded.AutoAwesome, null, Modifier.size(16.dp), tint = p.brandText)
                        Text(if (extracting) "提炼中…" else "从会话提炼", color = p.brandText, fontSize = 13.sp,
                            fontWeight = FontWeight.Medium)
                    }
                }
            }
            if (entries.isEmpty()) {
                Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                    Column(Modifier.verticalScroll(rememberScrollState()).padding(18.dp),
                        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Icon(Icons.Outlined.Bookmarks, null, Modifier.size(32.dp), tint = SettingsIconInk)
                        Text("还没有角色记忆", color = p.labelPrimary, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                        Text("点右上角「新增」，记下重要的人或事。", color = p.labelSecondary, fontSize = 13.sp)
                    }
                }
            } else LazyVerticalGrid(
                columns = GridCells.Fixed(if (wide) 2 else 1), state = grid,
                modifier = Modifier.fillMaxWidth().weight(1f), contentPadding = PaddingValues(top = 4.dp, bottom = 22.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(11.dp),
            ) {
                items(entries, key = { it.id }) { memory ->
                    MemoryItem(memory, wide, edit = { form = CharacterMemoryDraft(memory) }, pin = {
                        if (memory.slotKey.isBlank()) onSave(memory.copy(isPinned = !memory.isPinned), memory) {}
                    })
                }
            }
        }
    }
}

@Composable
private fun MemoryItem(memory: CharacterMemoryEntry, wide: Boolean, edit: () -> Unit, pin: () -> Unit) {
    val p = LocalNuwaPalette.current
    val live = memory.slotKey.isNotBlank()
    val pinned = memory.isPinned && !live
    Column(Modifier.fillMaxWidth().clip(SettingsCardShape).background(p.cardBg)
        .clickable(role = Role.Button, onClickLabel = "编辑记忆", onClick = edit)
        .padding(start = 16.dp, end = 16.dp, bottom = 15.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(memory.category, fontSize = 13.5.sp, color = SettingsIconInk,
                fontWeight = FontWeight.SemiBold, maxLines = 1)
            Spacer(Modifier.width(7.dp))
            Row(Modifier.weight(1f).heightIn(min = 45.dp), verticalAlignment = Alignment.CenterVertically) {
                Row(Modifier.clip(CircleShape)
                    .then(if (live) Modifier else Modifier.toggleable(pinned, role = Role.Checkbox,
                        onValueChange = { pin() })).heightIn(min = 44.dp).padding(horizontal = 8.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    val ink = if (pinned) p.brandText else p.labelSecondary
                    Icon(when { live -> Icons.Outlined.Sync; pinned -> Icons.Rounded.PushPin; else -> Icons.Outlined.PushPin },
                        null, Modifier.size(15.dp), tint = ink)
                    Text(when { live -> "实时 · ${memory.slotKey}"; pinned -> "常驻"; else -> "按需" },
                        color = ink, fontSize = 12.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            Icon(Icons.Outlined.Edit, "编辑记忆", Modifier.size(17.dp), tint = p.labelTertiary)
        }
        Text(memory.content, color = p.labelPrimary, fontSize = 15.sp, lineHeight = 23.sp,
            minLines = if (wide) 2 else 1, maxLines = 5, overflow = TextOverflow.Ellipsis)
        if (memory.keywords.isNotEmpty()) {
            Row(Modifier.padding(top = 10.dp), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Icon(Icons.Outlined.LocalOffer, "关键词", Modifier.size(13.dp), tint = p.labelTertiary)
                Text(memory.keywords.joinToString("  ·  "), fontSize = 12.sp, color = p.labelSecondary,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
private fun ColumnScope.MemoryEditor(
    draft: CharacterMemoryDraft, isNew: Boolean, drag: Modifier,
    onUpdateScroll: (() -> Int) -> Unit, change: (CharacterMemoryDraft) -> Unit,
    cancel: () -> Unit, onSave: () -> Unit, onDelete: (CharacterMemoryEntry) -> Unit,
) {
    val p = LocalNuwaPalette.current
    val scroll = rememberScrollState()
    val original = draft.original
    var deleting by remember { mutableStateOf(false) }
    SideEffect { onUpdateScroll { scroll.value } }
    CharacterHeader(if (original == null) "新增记忆" else "编辑记忆", drag, cancel,
        action = if (original == null) "添加" else "保存", enabled = draft.text.isNotBlank(),
        onAction = onSave)
    BoxWithConstraints(Modifier.weight(1f).fillMaxWidth()) {
        val split = maxWidth >= 560.dp
        // Keep both text inputs mounted on rotation. Measure groups with finite widths, including
        // nested settings labels, which cannot be measured by an unbounded intrinsic pass.
        Layout(modifier = Modifier.verticalScroll(scroll).fillMaxWidth().padding(bottom = 18.dp), content = {
            Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                CharacterTextCard("记忆内容", Icons.Outlined.BookmarkBorder, draft.text, "写下希望角色记住的事…",
                    { change(draft.copy(text = it)) }, lines = if (split) 4 else 5, max = 12, split = split)
                SettingsGroupCard {
                    Column(Modifier.padding(horizontal = 16.dp, vertical = 9.dp)) {
                        Text("关键词", fontSize = 14.sp, color = p.labelPrimary, fontWeight = FontWeight.Medium)
                        CharacterField("关键词", draft.keywords, "选填，多个词用顿号分隔",
                            { change(draft.copy(keywords = it)) }, Modifier.fillMaxWidth(), single = true)
                    }
                }
            }
            Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                SettingsGroupCard {
                    Column(Modifier.fillMaxWidth().padding(15.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text("分类", fontSize = 14.sp, fontWeight = FontWeight.Medium, color = p.labelPrimary)
                        MemoryCategories(draft.category) { change(draft.copy(category = it)) }
                    }
                    SettingsRowDivider(16)
                    if (draft.canPin) {
                        SettingsLine(
                            Icons.Outlined.PushPin, "常驻记忆",
                            modifier = Modifier.toggleable(draft.pinned, role = Role.Switch,
                                onValueChange = { change(draft.copy(pinned = it)) }),
                            subtitle = if (draft.pinned) "每次与角色对话时都带上这条记忆" else "根据对话内容按需调用",
                        ) { SessionSwitch(draft.pinned) }
                    } else {
                        SettingsLine(Icons.Outlined.Sync, "实时状态", value = original?.slotKey,
                            subtitle = "随对话更新，无需设为常驻")
                    }
                }
                if (isNew) SettingsNote("这条记忆会随角色卡一起保存。")
                if (original != null) CharacterDestructiveAction("删除记忆") { deleting = true }
            }
        }) { groups, constraints ->
            val gap = 16.dp.roundToPx()
            val full = constraints.maxWidth
            val width = if (split) (full - gap) / 2 else full
            val first = groups[0].measure(Constraints.fixedWidth(width))
            val second = groups[1].measure(Constraints.fixedWidth(if (split) full - width - gap else full))
            val height = if (split) maxOf(first.height, second.height) else first.height + gap + second.height
            layout(full, height) {
                first.placeRelative(0, 0)
                if (split) second.placeRelative(width + gap, 0) else second.placeRelative(0, first.height + gap)
            }
        }
    }
    if (deleting && original != null) {
        AlertDialog(onDismissRequest = { deleting = false },
            title = { NuwaProvideFontScale { Text("删除这条记忆？") } },
            text = { NuwaProvideFontScale { Text(original.content, maxLines = 3, overflow = TextOverflow.Ellipsis) } },
            dismissButton = { TextButton(onClick = { deleting = false }) { Text("取消") } },
            confirmButton = { TextButton(onClick = { deleting = false; onDelete(original) }) { Text("删除", color = p.error) } })
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun MemoryCategories(current: String, select: (String) -> Unit) {
    val p = LocalNuwaPalette.current
    FlowRow(Modifier.fillMaxWidth().selectableGroup(),
        horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        for (item in CharacterMemoryEntry.CATEGORIES) {
            val active = item == current
            Box(Modifier.clip(RoundedCornerShape(12.dp))
                .background(if (active) p.brand.copy(alpha = .13f) else p.controlFill)
                .selectable(active, role = Role.RadioButton) { select(item) }
                .heightIn(min = 40.dp).padding(horizontal = 12.dp, vertical = 6.dp),
                contentAlignment = Alignment.Center) {
                Text(item, fontSize = 14.sp, fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                    color = if (active) p.brandText else p.labelSecondary)
            }
        }
    }
}
