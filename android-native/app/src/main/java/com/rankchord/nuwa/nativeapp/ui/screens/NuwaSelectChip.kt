package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface

/**
 * 模块职责：角色工坊、世界书编辑器及筛选栏通用的单选/多选胶囊标签组件（Selectable Pill Chip）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`WorldbookEditor`、`CharacterCreationSheets`、`ContextMemorySheet` 等表单选项组。
 * - 视觉约束：统一复用 [nuwaPillSurface] 胶囊填充与描边令牌，选中态加粗高亮品牌色，保证最小 32dp 触控高度。
 */
@Composable
internal fun NuwaSelectChip(
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
    leadingIcon: ImageVector? = null,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val contentColor = if (selected) palette.brandText else palette.labelSecondary
    Row(
        modifier = modifier
            .heightIn(min = 32.dp)
            .nuwaPillSurface(palette = palette, selected = selected, shape = CircleShape)
            .clickable(onClick = onClick)
            .padding(horizontal = 11.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        if (leadingIcon != null) {
            Icon(
                imageVector = leadingIcon,
                contentDescription = null,
                tint = if (selected) palette.brand else palette.labelTertiary,
                modifier = Modifier.size(14.dp),
            )
        }
        Text(
            text = label,
            fontSize = 12.sp,
            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
            color = contentColor,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
