package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Download
import androidx.compose.material.icons.rounded.Upload
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable

@Composable
internal fun ColumnScope.ProjectDetails(
    name: String, onName: (String) -> Unit,
    description: String, onDescription: (String) -> Unit,
    characters: List<CharacterCard>, selected: Set<String>, onSelect: (Set<String>) -> Unit,
    onCreateCharacter: () -> Unit,
    onImport: () -> Unit, onExport: (() -> Unit)?, onDelete: () -> Unit,
    registerScroll: (() -> Int) -> Unit,
) {
    val scroll = rememberScrollState()
    SideEffect { registerScroll { scroll.value } }
    BoxWithConstraints(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.TopCenter) {
        val split = useTwoSettingsColumns(maxWidth.value, LocalDensity.current.fontScale)
        val compact = split && maxHeight < 280.dp
        Column(
            Modifier.widthIn(max = if (split) 1040.dp else 620.dp)
                .fillMaxWidth().verticalScroll(scroll).padding(top = 4.dp, bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(SettingsGroupGap),
        ) {
            SettingsPanes(
                split = split,
                first = {
                    ProjectFields(name, onName, description, onDescription, compact)
                    if (split) ProjectFiles(onImport, onExport)
                },
                second = {
                    ProjectCast(
                        characters, selected, onSelect,
                        canAdd = name.isNotBlank(), onAdd = onCreateCharacter,
                    )
                    if (!split) ProjectFiles(onImport, onExport)
                },
            )
            if (onExport != null) CharacterDestructiveAction("删除项目", onDelete)
        }
    }
}

@Composable
private fun ProjectFields(
    name: String, onName: (String) -> Unit,
    description: String, onDescription: (String) -> Unit,
    compact: Boolean,
) {
    val palette = LocalNuwaPalette.current
    val nameFocus = remember { FocusRequester() }
    val descriptionFocus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    // The field handles selection. A tap on the label or empty padding should also start editing.
    fun Modifier.focusOnTap(target: FocusRequester) = pointerInput(target, keyboard) {
        detectTapGestures(onTap = {
            target.requestFocus()
            keyboard?.show()
        })
    }
    SettingsGroupCard {
        Row(
            Modifier.fillMaxWidth().focusOnTap(nameFocus)
                .padding(horizontal = 16.dp, vertical = if (compact) 0.dp else 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(18.dp),
        ) {
            Text("项目名称", fontSize = 15.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
            CharacterField(
                "项目名称", name, "给项目起个名字", onName,
                Modifier.weight(1f).focusRequester(nameFocus), single = true, next = true,
            )
        }
        SettingsRowDivider(startPadding = 16)
        Column(
            Modifier.fillMaxWidth().focusOnTap(descriptionFocus)
                .padding(horizontal = 16.dp, vertical = if (compact) 10.dp else 14.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("项目简介", fontSize = 15.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                Text("选填", fontSize = 12.sp, color = palette.labelTertiary)
            }
            CharacterField(
                "项目简介", description, "写下故事背景、世界观或创作风格…", onDescription,
                Modifier.fillMaxWidth().focusRequester(descriptionFocus).padding(top = if (compact) 5.dp else 8.dp),
                minLines = if (compact) 2 else 3, maxLines = 7,
            )
        }
    }
}

@Composable
private fun ProjectFiles(onImport: () -> Unit, onExport: (() -> Unit)?) {
    SettingsGroupCard {
        SettingsNavRow(Icons.Rounded.Upload, "导入项目或世界书", trailingValue = "JSON", onClick = onImport)
        if (onExport != null) {
            SettingsRowDivider()
            SettingsNavRow(Icons.Rounded.Download, "导出当前项目", trailingValue = "JSON", onClick = onExport)
        }
    }
}

@Composable
private fun ProjectCast(
    characters: List<CharacterCard>,
    selected: Set<String>,
    onSelect: (Set<String>) -> Unit,
    canAdd: Boolean,
    onAdd: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val missing = remember(selected, characters) { selected - characters.mapTo(hashSetOf()) { it.id } }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(7.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            SettingsGroupTitle("登场角色")
            if (characters.isNotEmpty()) {
                val status = if (selected.isEmpty()) "全部可用" else "已选 ${selected.size - missing.size} / ${characters.size}"
                Text(status, fontSize = 12.sp, color = palette.labelSecondary)
            }
        }
        SettingsGroupCard {
            characters.forEach { card ->
                val checked = card.id in selected
                Row(
                    Modifier.fillMaxWidth().toggleable(checked, role = Role.Checkbox) {
                        onSelect(if (it) selected + card.id else selected - card.id)
                    }.heightIn(min = 62.dp).padding(horizontal = 16.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    CharacterAvatarBadge(card.name, card.avatarPreset, card.avatarUri, size = 38.dp)
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(card.name, fontSize = 15.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary,
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (card.combinedPersona.isNotBlank()) {
                            Text(card.combinedPersona, fontSize = 13.sp, lineHeight = 18.sp, color = palette.labelSecondary,
                                maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                    }
                    Box(
                        Modifier.size(21.dp).then(
                            if (checked) Modifier.background(palette.brand, CircleShape)
                            else Modifier.border(1.5.dp, palette.controlBorder, CircleShape),
                        ), contentAlignment = Alignment.Center,
                    ) {
                        if (checked) Icon(Icons.Rounded.Check, null, Modifier.size(15.dp), tint = Color.White)
                    }
                }
                SettingsRowDivider(startPadding = 66)
            }
            val tint = if (canAdd) palette.brandText else palette.labelTertiary
            SettingsLine(
                Icons.Rounded.Add, "新建角色卡", titleColor = tint, iconColor = tint,
                subtitle = if (characters.isEmpty() && !canAdd) "填写项目名称后即可添加" else null,
                modifier = Modifier.nuwaTactileClickable(enabled = canAdd, role = Role.Button, onClick = onAdd),
            )
        }
        if (missing.isNotEmpty()) {
            SettingsNote("有 ${missing.size} 个已关联的角色不可用。清空名单后，项目将允许使用全部角色。")
            SettingsTextAction(if (missing.size == selected.size) "改为允许全部角色" else "移除失效关联") {
                onSelect(selected - missing)
            }
        } else if (characters.isNotEmpty() && selected.isEmpty()) {
            SettingsNote("未指定角色时，项目可使用全部角色。")
        }
    }
}
