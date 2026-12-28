package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.constrainHeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaClassicUi
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable

internal val SettingsCardShape = RoundedCornerShape(16.dp)
internal val SettingsGroupGap = 16.dp
internal val SettingsRowHeight = 52.dp
internal val SettingsIconInk: Color
    @Composable get() = if (LocalNuwaPalette.current.isDark) Color(0xFF91C3FF) else Color(0xFF4677AC)

@Composable
internal fun SettingsPanes(
    split: Boolean,
    first: @Composable () -> Unit,
    second: @Composable () -> Unit,
) {
    val gap = Arrangement.spacedBy(SettingsGroupGap)
    if (split) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = gap) {
            Column(Modifier.weight(1f), verticalArrangement = gap) { first() }
            Column(Modifier.weight(1f), verticalArrangement = gap) { second() }
        }
    } else {
        Column(Modifier.fillMaxWidth(), verticalArrangement = gap) {
            first()
            second()
        }
    }
}

@Composable
internal fun SettingsSection(
    title: String,
    note: String? = null,
    content: @Composable () -> Unit,
) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(7.dp)) {
        SettingsGroupTitle(title)
        SettingsGroupCard(content)
        if (note != null) SettingsNote(note)
    }
}

@Composable
internal fun SettingsGroupTitle(text: String) {
    Text(
        text = text, modifier = Modifier.padding(horizontal = 12.dp),
        fontSize = 13.sp, lineHeight = 18.sp, fontWeight = FontWeight.Medium,
        color = LocalNuwaPalette.current.labelSecondary,
    )
}

@Composable
internal fun SettingsNote(text: String) {
    Text(
        text, modifier = Modifier.padding(horizontal = 12.dp),
        fontSize = 12.5.sp, lineHeight = 18.sp, color = LocalNuwaPalette.current.labelSecondary,
    )
}

@Composable
internal fun SettingsGroupCard(content: @Composable () -> Unit) {
    Column(Modifier.fillMaxWidth().clip(SettingsCardShape).background(LocalNuwaPalette.current.cardBg)) {
        content()
    }
}

@Composable
internal fun SettingsRowDivider(startPadding: Int = 48) {
    HorizontalDivider(
        modifier = Modifier.padding(start = if (LocalNuwaClassicUi.current) 0.dp else startPadding.dp),
        thickness = .75.dp, color = LocalNuwaPalette.current.rowDivider,
    )
}

// Navigation, menus, actions and switches share the same icon and label baseline.
// Touch policy stays with the caller, especially for actions that require explicit consent.
@Composable
internal fun SettingsLine(
    icon: ImageVector,
    title: String,
    modifier: Modifier = Modifier,
    value: String? = null,
    valueColor: Color = LocalNuwaPalette.current.labelSecondary,
    subtitle: String? = null,
    titleColor: Color = LocalNuwaPalette.current.labelPrimary,
    iconColor: Color = SettingsIconInk,
    minHeight: Dp = SettingsRowHeight,
    leading: (@Composable () -> Unit)? = null,
    trailing: (@Composable () -> Unit)? = null,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = modifier.fillMaxWidth().heightIn(min = minHeight)
            .padding(horizontal = 16.dp, vertical = if (subtitle == null) 6.dp else 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (leading != null) leading() else Icon(icon, null, Modifier.size(20.dp), tint = iconColor)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            SettingsLabels(title, value, valueColor, titleColor = titleColor)
            if (subtitle != null) {
                Text(subtitle, fontSize = 12.5.sp, lineHeight = 18.sp, color = palette.labelSecondary)
            }
        }
        trailing?.invoke()
    }
}

@Composable
internal fun SettingsNavRow(
    icon: ImageVector,
    title: String,
    trailingValue: String? = null,
    trailingColor: Color = LocalNuwaPalette.current.labelSecondary,
    subtitle: String? = null,
    enabled: Boolean = true,
    external: Boolean = false,
    endIcon: ImageVector? = null,
    onClick: (() -> Unit)?,
) {
    val palette = LocalNuwaPalette.current
    val muted = palette.labelTertiary
    SettingsLine(
        icon, title,
        modifier = if (onClick == null) Modifier else Modifier.nuwaTactileClickable(
            enabled = enabled, pressedScale = .985f, role = Role.Button, onClick = onClick,
        ),
        value = trailingValue,
        valueColor = trailingColor,
        subtitle = subtitle,
        titleColor = if (enabled) palette.labelPrimary else muted,
        iconColor = if (enabled) SettingsIconInk else muted,
    ) {
        if (onClick != null) {
            Icon(
                endIcon ?: if (external) ClassicWebViewIcons.RightUpOutline14 else ClassicWebViewIcons.ChevronRightOutline14,
                null, Modifier.size(if (endIcon != null) 16.dp else 14.dp), tint = muted,
            )
        }
    }
}

@Composable
internal fun SettingsSwitchRow(
    icon: ImageVector,
    title: String,
    subtitle: String? = null,
    checked: Boolean,
    toggleFromRow: Boolean = true,
    enabled: Boolean = true,
    onCheckedChange: (Boolean) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val touch = if (toggleFromRow) {
        Modifier.toggleable(value = checked, enabled = enabled, role = Role.Switch, onValueChange = onCheckedChange)
    } else Modifier
    SettingsLine(icon, title, modifier = touch, subtitle = subtitle) {
        Switch(
            checked = checked,
            enabled = enabled,
            onCheckedChange = if (toggleFromRow) null else onCheckedChange,
            modifier = if (toggleFromRow) Modifier else Modifier.semantics { contentDescription = title },
            colors = SwitchDefaults.colors(
                checkedThumbColor = Color.White, checkedTrackColor = palette.brand,
                uncheckedTrackColor = palette.controlFill, uncheckedBorderColor = palette.controlBorder,
                uncheckedThumbColor = palette.labelTertiary,
            ),
        )
    }
}

@Composable
internal fun SettingsTextAction(
    label: String,
    destructive: Boolean = false,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Box(
        Modifier.widthIn(min = 48.dp).heightIn(min = 48.dp)
            .nuwaTactileClickable(pressedScale = .97f, role = Role.Button, onClick = onClick)
            .padding(horizontal = 4.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(label, fontSize = 14.sp, lineHeight = 20.sp, fontWeight = FontWeight.Medium,
            color = if (destructive) palette.error else palette.brandText)
    }
}

@Composable
internal fun SettingsSubmitButton(
    label: String,
    enabled: Boolean,
    loading: Boolean,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        Modifier.fillMaxWidth().heightIn(min = 48.dp)
            .clip(RoundedCornerShape(12.dp))
            .background(if (enabled || loading) palette.brand else palette.controlFill)
            .nuwaTactileClickable(enabled = enabled && !loading, pressedScale = .985f, role = Role.Button, onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
    ) {
        if (loading) CircularProgressIndicator(Modifier.size(16.dp), color = Color.White, strokeWidth = 2.dp)
        Text(
            label, color = if (enabled || loading) Color.White else palette.labelSecondary,
            fontSize = 15.sp, lineHeight = 21.sp, fontWeight = FontWeight.Medium, textAlign = TextAlign.Center,
        )
    }
}

// Keep both labels readable when a translated value or larger text no longer fits.
@Composable
internal fun SettingsLabels(
    title: String,
    value: String?,
    valueColor: Color,
    modifier: Modifier = Modifier,
    titleColor: Color = LocalNuwaPalette.current.labelPrimary,
) {
    val classic = LocalNuwaClassicUi.current
    Layout(
        modifier = modifier,
        content = {
            Text(
                title, fontSize = if (classic) 15.sp else 15.5.sp, color = titleColor,
                lineHeight = 22.sp,
            )
            if (value != null) {
                Text(value, fontSize = 14.sp, color = valueColor, lineHeight = 20.sp)
            }
        },
    ) { children, constraints ->
        val bounds = constraints.copy(minWidth = 0, minHeight = 0)
        val name = children[0].measure(bounds)
        val detail = children.getOrNull(1)?.measure(bounds)
        val width = constraints.maxWidth
        val stacked = detail != null && name.width + 12.dp.roundToPx() + detail.width > width
        val gap = 2.dp.roundToPx()
        val height = if (stacked) name.height + gap + (detail?.height ?: 0) else maxOf(name.height, detail?.height ?: 0)
        layout(width, constraints.constrainHeight(height)) {
            name.placeRelative(0, if (stacked) 0 else (height - name.height) / 2)
            if (detail != null) {
                if (stacked) detail.placeRelative(0, name.height + gap)
                else detail.placeRelative(width - detail.width, (height - detail.height) / 2)
            }
        }
    }
}
