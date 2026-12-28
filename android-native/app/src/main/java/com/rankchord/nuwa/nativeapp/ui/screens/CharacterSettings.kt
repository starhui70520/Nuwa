package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.outlined.Bookmarks
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.FileOpen
import androidx.compose.material.icons.outlined.OpenInFull
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material.icons.outlined.PhotoLibrary
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.CameraAlt
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import kotlinx.coroutines.delay

internal enum class CharacterPage { Details, Persona, Greeting, Memories }

@Composable
internal fun compactCharacterSheet(): Boolean {
    val config = LocalConfiguration.current
    return config.screenHeightDp < 380 || (config.screenWidthDp < 370 && config.screenHeightDp < 690)
}

@Composable
private fun shortWritingWindow(): Boolean {
    val density = LocalDensity.current
    val keyboard = WindowInsets.ime.getBottom(density)
    val screen = LocalConfiguration.current.screenHeightDp.dp
    return keyboard > 0 && screen - with(density) { keyboard.toDp() } < 200.dp
}

@Composable
internal fun CharacterHeader(
    title: String,
    drag: Modifier,
    onBack: () -> Unit,
    close: Boolean = false,
    action: String? = null,
    enabled: Boolean = true,
    add: Boolean = false,
    onAction: () -> Unit = {},
) {
    // Landscape keyboards can leave less than 100 dp inside the sheet.
    if (shortWritingWindow()) return
    val p = LocalNuwaPalette.current
    val scale = LocalDensity.current.fontScale
    val config = LocalConfiguration.current
    val edge = if (scale > 1.2f && config.screenWidthDp >= 350) 84.dp else 68.dp
    Row(
        Modifier.fillMaxWidth().then(drag).padding(bottom = if (compactCharacterSheet()) 0.dp else if (config.screenHeightDp < 500) 4.dp else 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.width(edge), contentAlignment = Alignment.CenterStart) {
            Box(Modifier.size(46.dp).clip(CircleShape).clickable(role = Role.Button, onClick = onBack),
                contentAlignment = Alignment.Center) {
                Icon(if (close) Icons.Rounded.Close else Icons.AutoMirrored.Rounded.ArrowBack,
                    if (close) "关闭" else "返回", tint = p.labelPrimary, modifier = Modifier.size(23.dp))
            }
        }
        Text(title, Modifier.weight(1f).semantics { heading() }, textAlign = TextAlign.Center,
            fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = p.labelPrimary,
            maxLines = 1, overflow = TextOverflow.Ellipsis)
        Box(Modifier.width(edge), contentAlignment = Alignment.CenterEnd) {
            if (action != null) {
                Box(Modifier.fillMaxWidth().heightIn(min = 46.dp).clip(CircleShape)
                    .clickable(enabled = enabled, role = Role.Button, onClick = onAction),
                    contentAlignment = Alignment.Center) {
                    Row(Modifier.fillMaxWidth().heightIn(min = 35.dp)
                        .background(if (enabled) p.brand else p.controlFill, CircleShape)
                        .padding(vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(3.dp, Alignment.CenterHorizontally)) {
                        if (add) Icon(Icons.Rounded.Add, null, Modifier.size(16.dp), tint = Color.White)
                        Text(action, Modifier.then(if (add) Modifier.semantics { contentDescription = "新增记忆" } else Modifier),
                            fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
                            color = if (enabled) Color.White else p.labelTertiary, maxLines = 1)
                    }
                }
            }
        }
    }
}

@Composable
internal fun CharacterField(
    label: String, value: String, placeholder: String, onChange: (String) -> Unit,
    modifier: Modifier = Modifier, single: Boolean = false,
    minLines: Int = 1, maxLines: Int = Int.MAX_VALUE, next: Boolean = false,
    onFocus: (Boolean) -> Unit = {},
) {
    val p = LocalNuwaPalette.current
    val focus = LocalFocusManager.current
    val small = compactCharacterSheet()
    val line = if (small || (LocalConfiguration.current.screenHeightDp < 500 && LocalDensity.current.fontScale > 1.2f)) 21.sp else 23.sp
    BasicTextField(
        value = value, onValueChange = onChange,
        textStyle = TextStyle(fontSize = 15.sp, lineHeight = line, color = p.labelPrimary),
        singleLine = single, minLines = minLines, maxLines = maxLines,
        cursorBrush = SolidColor(p.brand),
        keyboardOptions = KeyboardOptions(imeAction = when {
            next -> ImeAction.Next
            single -> ImeAction.Done
            else -> ImeAction.Default
        }),
        keyboardActions = KeyboardActions(onDone = { focus.clearFocus() }),
        modifier = modifier.onFocusChanged { onFocus(it.isFocused) }.semantics { contentDescription = label },
        decorationBox = { field ->
            Box(Modifier.fillMaxWidth().then(if (single) Modifier.heightIn(min = if (small) 44.dp else 48.dp) else Modifier),
                contentAlignment = if (single) Alignment.CenterStart else Alignment.TopStart) {
                if (value.isEmpty()) Text(placeholder, color = p.labelTertiary, fontSize = 15.sp, lineHeight = line,
                    maxLines = if (single) 1 else maxLines, overflow = TextOverflow.Ellipsis)
                field()
            }
        },
    )
}

@Composable
internal fun CharacterIdentity(
    name: String, aliases: String, preset: CharacterAvatarPreset, picture: String?, split: Boolean,
    onName: (String) -> Unit, onAliases: (String) -> Unit,
    onPhoto: () -> Unit, onRemovePhoto: () -> Unit,
) {
    val p = LocalNuwaPalette.current
    val small = compactCharacterSheet()
    SettingsGroupCard {
        Row(Modifier.fillMaxWidth().heightIn(min = if (split && !small) 125.dp else 0.dp)
            .padding(horizontal = 15.dp, vertical = if (small) 4.dp else 7.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(15.dp)) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Box(Modifier.size(65.dp).clip(SettingsCardShape).clickable(role = Role.Button, onClick = onPhoto),
                    contentAlignment = Alignment.Center) {
                    if (name.isBlank() && picture.isNullOrBlank()) {
                        Box(Modifier.size(62.dp).background(p.brand.copy(alpha = .095f), CircleShape),
                            contentAlignment = Alignment.Center) {
                            Icon(Icons.Outlined.Person, null, Modifier.size(34.dp), tint = SettingsIconInk)
                        }
                    } else {
                        CharacterAvatarBadge(name, preset, picture, 62.dp)
                    }
                    Box(Modifier.align(Alignment.BottomEnd).size(24.dp)
                        .background(p.brand, CircleShape).border(2.dp, p.cardBg, CircleShape),
                        contentAlignment = Alignment.Center) {
                        Icon(Icons.Rounded.CameraAlt, "选择头像", Modifier.size(13.dp), tint = Color.White)
                    }
                }
                if (!picture.isNullOrBlank()) Text("移除头像",
                    Modifier.clip(CircleShape).clickable(role = Role.Button, onClick = onRemovePhoto)
                        .padding(horizontal = 2.dp, vertical = 6.dp),
                    color = p.labelSecondary, fontSize = 12.sp)
            }
            Column(Modifier.weight(1f)) {
                IdentityField("名称", name, "角色名（必填）", onName, true)
                HorizontalDivider(thickness = .75.dp, color = p.rowDivider)
                IdentityField("别名", aliases, "用顿号分隔", onAliases, false)
            }
        }
    }
}

@Composable
private fun IdentityField(label: String, value: String, hint: String, edit: (String) -> Unit, next: Boolean) {
    val p = LocalNuwaPalette.current
    var focus by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(14.dp)) {
        Text(label, fontSize = 14.sp, fontWeight = FontWeight.Medium,
            color = if (focus) p.brandText else p.labelSecondary)
        CharacterField(if (next) "角色名称，必填" else "别名，多个称呼用顿号分隔",
            value, hint, edit, Modifier.weight(1f), single = true, next = next, onFocus = { focus = it })
    }
}

@Composable
internal fun CharacterTextCard(
    title: String, icon: ImageVector, value: String, placeholder: String, edit: (String) -> Unit,
    lines: Int, max: Int, detail: String? = null, expand: (() -> Unit)? = null, split: Boolean = false,
    after: (@Composable () -> Unit)? = null,
) {
    val p = LocalNuwaPalette.current
    var focused by remember { mutableStateOf(false) }
    val outline by animateColorAsState(if (focused) p.brand.copy(alpha = .76f) else Color.Transparent, label = "character text")
    val count = remember(value) { value.codePointCount(0, value.length) }
    val typing = shortWritingWindow()
    val compact = typing || compactCharacterSheet() || (split && LocalDensity.current.fontScale > 1.20f)
    val panelHeight = if (split && detail != null && !compact) 118.dp else 0.dp
    val anchor = remember { BringIntoViewRequester() }
    val density = LocalDensity.current
    val ime = WindowInsets.ime.getBottom(density)
    var height by remember { mutableIntStateOf(0) }
    LaunchedEffect(typing, focused, ime, height) {
        // Frame a short field with its label once the keyboard has settled. For a long passage,
        // BasicTextField manages the caret independently of the offscreen label.
        if (focused && typing && height in 1..with(density) { 80.dp.roundToPx() }) {
            delay(155)
            anchor.bringIntoView()
        }
    }
    Column(Modifier.fillMaxWidth().heightIn(min = panelHeight)
        .bringIntoViewRequester(anchor).onSizeChanged { height = it.height }
        .clip(SettingsCardShape).background(p.cardBg)
        .border(1.dp, outline, SettingsCardShape).padding(bottom = if (compact) 7.dp else 14.dp)) {
        Row(Modifier.fillMaxWidth().heightIn(min = if (compact) 44.dp else 46.dp)
            .padding(start = 16.dp, end = if (expand != null) 1.dp else 16.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Icon(icon, null, Modifier.size(20.dp), tint = SettingsIconInk)
            Spacer(Modifier.width(9.dp))
            Text(title, Modifier.semantics { heading() }, color = p.labelPrimary, fontSize = 15.sp,
                fontWeight = FontWeight.SemiBold, maxLines = 1)
            Spacer(Modifier.width(8.dp))
            Text(detail ?: "$count 字", Modifier.weight(1f), color = p.labelSecondary,
                fontSize = 12.sp, textAlign = TextAlign.End, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (expand != null) {
                Box(Modifier.size(44.dp).clip(CircleShape).clickable(role = Role.Button, onClick = expand),
                    contentAlignment = Alignment.Center) {
                    Icon(Icons.Outlined.OpenInFull, "展开$title", Modifier.size(17.dp), tint = p.labelSecondary)
                }
            }
        }
        CharacterField(title, value, placeholder, edit, Modifier.fillMaxWidth().padding(horizontal = 16.dp),
            minLines = if (typing) 1 else lines, maxLines = max, onFocus = { focused = it })
        after?.invoke()
    }
}

@Composable
internal fun ColumnScope.CharacterWritingPage(
    title: String, value: String, placeholder: String, onChange: (String) -> Unit,
    drag: Modifier, onUpdateScroll: (() -> Int) -> Unit, onReturn: () -> Unit,
) {
    val scroll = rememberScrollState()
    val p = LocalNuwaPalette.current
    SideEffect { onUpdateScroll { scroll.value } }
    CharacterHeader(title, drag, onReturn, action = "完成", onAction = onReturn)
    BoxWithConstraints(Modifier.weight(1f).fillMaxWidth().padding(bottom = 8.dp)
        .clip(SettingsCardShape).background(p.cardBg)) {
        val height = maxHeight
        Column(Modifier.fillMaxWidth().verticalScroll(scroll)) {
            CharacterField(title, value, placeholder, onChange,
                Modifier.fillMaxWidth().heightIn(min = height)
                    .padding(horizontal = 17.dp, vertical = if (shortWritingWindow()) 6.dp else 17.dp))
        }
    }
}

@Composable
internal fun CharacterActions(
    count: Int, pinned: Int, extracting: Boolean, openMemory: () -> Unit,
    importing: Boolean, canImport: Boolean, onImport: () -> Unit,
    importFeedback: @Composable () -> Unit,
) {
    SettingsGroupCard {
        SettingsNavRow(
            Icons.Outlined.Bookmarks, "角色记忆",
            trailingValue = when {
                extracting -> "提炼中…"
                count == 0 -> "添加"
                pinned == 0 -> "$count 条"
                else -> "$count 条 · $pinned 条常驻"
            },
            onClick = openMemory,
        )
        SettingsRowDivider()
        SettingsNavRow(
            Icons.Outlined.FileOpen, if (importing) "导入中…" else "导入角色卡",
            subtitle = "PNG、JSON、CHARX 或人设截图", enabled = canImport,
            onClick = onImport,
        )
        importFeedback()
    }
}

@Composable
internal fun CharacterImportFeedback(
    progress: String, notice: String?, error: String?,
    useScreenshot: (() -> Unit)?, loreCount: Int, includeLore: Boolean, onIncludeLore: (Boolean) -> Unit,
) {
    if (progress.isBlank() && notice == null && error == null) return
    val p = LocalNuwaPalette.current
    val anchor = remember { BringIntoViewRequester() }
    LaunchedEffect(notice, error) {
        if (notice != null || error != null) anchor.bringIntoView()
    }
    Column(Modifier.fillMaxWidth().bringIntoViewRequester(anchor).padding(horizontal = 16.dp)
        .padding(bottom = 10.dp).semantics { liveRegion = LiveRegionMode.Polite }) {
        Row(Modifier.fillMaxWidth().padding(vertical = 6.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            when {
                notice != null -> Icon(Icons.Rounded.Check, null, Modifier.size(17.dp), tint = p.brandText)
                progress.isNotBlank() -> CircularProgressIndicator(Modifier.size(15.dp), strokeWidth = 2.dp, color = p.brand)
            }
            Text(error ?: notice ?: progress, fontSize = 13.sp, lineHeight = 19.sp,
                color = if (error != null) p.error else p.brandText)
        }
        if (useScreenshot != null) {
            Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).clickable(role = Role.Button, onClick = useScreenshot),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Icon(Icons.Outlined.PhotoLibrary, null, Modifier.size(18.dp), tint = SettingsIconInk)
                Text("将这张截图用作头像", color = p.labelPrimary, fontSize = 14.sp)
            }
        }
        if (loreCount > 0) {
            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
                .toggleable(includeLore, role = Role.Switch, onValueChange = onIncludeLore),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("将 $loreCount 条世界书词条保存为新项目", Modifier.weight(1f), color = p.labelPrimary,
                    fontSize = 14.sp, lineHeight = 21.sp)
                SessionSwitch(includeLore)
            }
        }
    }
}

@Composable
internal fun CharacterDestructiveAction(label: String, onClick: () -> Unit) {
    val p = LocalNuwaPalette.current
    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        Row(Modifier.heightIn(min = 46.dp).clip(CircleShape).clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = 18.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            Icon(Icons.Outlined.DeleteOutline, null, Modifier.size(17.dp), tint = p.error)
            Text(label, fontSize = 13.5.sp, color = p.error)
        }
    }
}

/** Preserve the text fields' composition and focus when changing between one and two columns. */
@Composable
internal fun CharacterForm(
    split: Boolean, identity: @Composable () -> Unit,
    persona: @Composable () -> Unit, greeting: @Composable () -> Unit,
    actions: @Composable () -> Unit, delete: (@Composable () -> Unit)?,
) {
    val small = compactCharacterSheet()
    Layout(modifier = Modifier.fillMaxWidth(), content = {
        Box { identity() }
        Box { persona() }
        Box { greeting() }
        Box { actions() }
        if (delete != null) Box { delete() }
    }) { items, limits ->
        val gap = (if (small) 8.dp else if (split) 12.dp else 14.dp).roundToPx()
        val full = limits.maxWidth
        val left = if (split) ((full - gap) * .44f).toInt() else full
        val right = if (split) full - left - gap else full
        val positions = IntArray(items.size)
        val cells = items.mapIndexed { index, item ->
            item.measure(Constraints.fixedWidth(if (index == 1 || index == 2) right else left))
        }
        var first = 0
        var second = 0
        cells.forEachIndexed { index, cell ->
            if (split && (index == 1 || index == 2)) {
                positions[index] = second
                second += cell.height + gap
            } else {
                positions[index] = first
                first += cell.height + gap
            }
        }
        layout(full, maxOf(first, second) - gap) {
            cells.forEachIndexed { index, cell ->
                cell.placeRelative(if (split && (index == 1 || index == 2)) left + gap else 0, positions[index])
            }
        }
    }
}
