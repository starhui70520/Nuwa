package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.service.WorldbookDraft
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ColumnScope.WorldbookEditor(
    draft: WorldbookDraft,
    characters: List<CharacterCard>,
    registerScroll: (ScrollState) -> Unit,
    update: (WorldbookDraft) -> Unit,
    cancel: () -> Unit,
    save: () -> Unit,
) = with(draft) {
    val palette = LocalNuwaPalette.current
    val loreEditorScroll = rememberScrollState()
    SideEffect { registerScroll(loreEditorScroll) }
    Column(
        modifier = Modifier.weight(1f).verticalScroll(loreEditorScroll),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            TextButton(onClick = cancel) { Text("取消") }
            Text(if (original == null) "新增世界书词条" else "编辑世界书词条", fontSize = 15.5.sp, fontWeight = FontWeight.Bold)
            TextButton(
                enabled = ready,
                onClick = save,
            ) { Text("保存词条", fontWeight = FontWeight.Bold) }
        }

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(
                value = title,
                onValueChange = { update(copy(title = it)) },
                label = { Text("词条标题") },
                singleLine = true,
                modifier = Modifier.weight(1.6f),
            )
            OutlinedTextField(
                value = category,
                onValueChange = { update(copy(category = it)) },
                label = { Text("分类") },
                singleLine = true,
                modifier = Modifier.weight(1f),
            )
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column {
                Text("启用该词条", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                Text("临时关闭后不参与检索，保留设定正文", fontSize = 11.5.sp, color = palette.labelTertiary)
            }
            Switch(checked = enabled, onCheckedChange = { update(copy(enabled = it)) })
        }

        Text("触发与装载策略", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            for (mode in LoreActivationMode.entries) {
                NuwaSelectChip(
                    label = mode.labelZh,
                    selected = activation == mode,
                    onClick = { update(copy(activation = mode)) },
                )
            }
        }

        Text("注入优先级（预算满时优先保留高优先级）", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            listOf(35 to "低 (35)", 70 to "常规 (70)", 95 to "最高 (95)").forEach { (valP, lbl) ->
                NuwaSelectChip(
                    label = lbl,
                    selected = (valP == 35 && priority < 55) || (valP == 70 && priority in 55..85) || (valP == 95 && priority > 85),
                    onClick = { update(copy(priority = valP)) },
                )
            }
        }

        if (activation != LoreActivationMode.ALWAYS) {
            OutlinedTextField(
                value = keywordsRaw,
                onValueChange = { update(copy(keywordsRaw = it)) },
                label = { Text("触发关键词 / 别名（顿号分隔）") },
                placeholder = { Text("例如：核心道具、组织名称、关键地点") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        }

        Text("角色知情权限（信息迷雾隔离）", fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            for (scope in LoreVisibilityScope.entries) {
                NuwaSelectChip(
                    label = scope.labelZh,
                    selected = visibility == scope,
                    onClick = { update(copy(visibility = scope)) },
                )
            }
        }

        if (visibility == LoreVisibilityScope.SPECIFIC_CHARACTERS) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                for (c in characters) {
                    val ok = c.id in allowedChars
                    NuwaSelectChip(
                        label = c.name,
                        selected = ok,
                        onClick = { update(copy(allowedChars = if (ok) allowedChars - c.id else allowedChars + c.id)) },
                    )
                }
            }
        }

        OutlinedTextField(
            value = content,
            onValueChange = { update(copy(content = it)) },
            label = { Text("世界书设定正文") },
            placeholder = { Text("输入该设定的具体规则、背景渊源或隐藏伏笔…") },
            minLines = 4,
            maxLines = 10,
            modifier = Modifier.fillMaxWidth(),
        )
        Spacer(modifier = Modifier.height(24.dp))
    }
}
