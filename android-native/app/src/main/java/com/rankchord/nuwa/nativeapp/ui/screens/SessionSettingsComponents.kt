package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeOff
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.outlined.AutoAwesome
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.FileDownload
import androidx.compose.material.icons.outlined.Forum
import androidx.compose.material.icons.rounded.CheckCircleOutline
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.service.CompactionProgress
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.ContextStats
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.contextPressureColor
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaSheetTopDetent
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaTactileClickable

@Composable
internal fun SessionExpansion(visible: Boolean, content: @Composable () -> Unit) {
    AnimatedVisibility(visible,
        enter = expandVertically(tween(200), expandFrom = Alignment.Top) + fadeIn(tween(150)),
        exit = shrinkVertically(tween(160), shrinkTowards = Alignment.Top) + fadeOut(tween(110)),
    ) { content() }
}

private val SessionCardShape = RoundedCornerShape(17.dp)
private val SessionInk: Color
    @Composable get() = if (LocalNuwaPalette.current.isDark) Color(0xFF9CCBFF) else Color(0xFF4174A9)

@Composable
internal fun SessionGroup(content: @Composable () -> Unit) {
    Column(Modifier.fillMaxWidth().clip(SessionCardShape).background(LocalNuwaPalette.current.cardBg)) {
        content()
    }
}

@Composable
internal fun SessionDivider(inset: Boolean = true) {
    HorizontalDivider(Modifier.padding(start = if (inset) 48.dp else 16.dp, end = 16.dp),
        thickness = 0.75.dp, color = LocalNuwaPalette.current.rowDivider)
}

@Composable
internal fun SessionLine(
    icon: ImageVector,
    title: String,
    modifier: Modifier,
    note: String? = null,
    end: @Composable () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val shortWindow = LocalConfiguration.current.screenHeightDp < 500
    Row(
        modifier.fillMaxWidth().heightIn(min = 54.dp)
            .padding(horizontal = 16.dp, vertical = if (shortWindow) 9.dp else 11.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(icon, null, Modifier.size(20.dp), tint = SessionInk)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(title, fontSize = 15.sp, lineHeight = 21.sp, fontWeight = FontWeight.Medium,
                color = palette.labelPrimary)
            if (note != null) SessionNote(note)
        }
        end()
    }
}

@Composable
internal fun SessionNote(text: String, modifier: Modifier = Modifier) {
    Text(text, modifier, fontSize = 12.5.sp, lineHeight = 18.sp, color = LocalNuwaPalette.current.labelSecondary)
}

@Composable
internal fun SessionSwitch(checked: Boolean) {
    val palette = LocalNuwaPalette.current
    Switch(checked, onCheckedChange = null, colors = SwitchDefaults.colors(
        checkedThumbColor = Color.White, checkedTrackColor = palette.brand,
        uncheckedTrackColor = palette.controlFill, uncheckedBorderColor = palette.controlBorder,
        uncheckedThumbColor = palette.labelTertiary,
    ))
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun Modifier.disclosure(
    expanded: Boolean, english: Boolean, onClick: () -> Unit, label: String? = null,
    longClickLabel: String? = null, onLongClick: (() -> Unit)? = null,
): Modifier {
    val status = if (english) {
        if (expanded) "Expanded" else "Collapsed"
    } else if (expanded) "已展开" else "已收起"
    val line = semantics { stateDescription = status }
    return if (onLongClick == null) line.clickable(role = Role.Button, onClickLabel = label, onClick = onClick)
    else line.combinedClickable(role = Role.Button, onClickLabel = label, onClick = onClick,
        onLongClickLabel = longClickLabel, onLongClick = onLongClick)
}

@Composable
internal fun SessionChevron(expanded: Boolean) {
    val angle by animateFloatAsState(if (expanded) 180f else 0f, label = "sessionDetails")
    Icon(Icons.Rounded.ExpandMore, null, Modifier.size(20.dp).rotate(angle), tint = SessionInk)
}

@Composable
internal fun SessionDisclosure(
    icon: ImageVector,
    title: String,
    expanded: Boolean,
    english: Boolean,
    note: String? = null,
    longClickLabel: String? = null,
    onLongClick: (() -> Unit)? = null,
    onClick: () -> Unit,
) {
    SessionLine(icon, title, Modifier.disclosure(expanded, english, onClick,
        longClickLabel = longClickLabel, onLongClick = onLongClick), note) {
        SessionChevron(expanded)
    }
}

@Composable
internal fun SessionReadAloud(english: Boolean, speaking: Boolean, muted: Boolean, toggle: () -> Unit) {
    val active = speaking || !muted
    SessionLine(
        if (active) Icons.AutoMirrored.Rounded.VolumeUp else Icons.AutoMirrored.Rounded.VolumeOff,
        if (english) "Read replies aloud" else "自动朗读回复",
        Modifier.toggleable(active, role = Role.Switch) { toggle() },
        when {
            speaking -> if (english) "Turn off to stop and mute" else "正在朗读，关闭后停止并静音"
            else -> if (english) "Applies to all chats" else "适用于所有会话"
        },
    ) { SessionSwitch(active) }
}

@Composable
internal fun SessionAutoCompact(
    english: Boolean,
    character: Boolean,
    enabled: Boolean,
    authorized: Boolean,
    onOpenPermissions: () -> Unit,
    onChange: (Boolean) -> Unit,
) {
    val pending = !authorized && (character || enabled)
    val note = when {
        pending && character -> if (english) "RankAI needs permission to summarize this chat." else "尚未授权 RankAI 自动压缩"
        pending -> null
        character -> if (english) "Summarize earlier turns in long chats." else "长对话会自动生成早期内容的摘要"
        else -> if (english) "Summarize earlier turns. Nuwa pays."
            else "压缩早期对话，费用由平台承担"
    }
    val touch = when {
        !character -> Modifier.toggleable(enabled, role = Role.Switch, onValueChange = onChange)
        pending -> Modifier.clickable(role = Role.Button, onClick = onOpenPermissions)
        else -> Modifier
    }
    SessionLine(Icons.Outlined.AutoAwesome, if (english) "Auto-summarize" else "自动整理记忆", touch, note) {
        when {
            !character -> SessionSwitch(enabled)
            pending -> PermissionLink(english)
            else -> Text(if (english) "On" else "已开启", fontSize = 13.sp, color = SessionInk)
        }
    }
    // 授权是渠道级选择，不和会话开关合并。只导航到已有设置，不代用户授权。
    if (pending && !character) {
        Row(
            Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = onOpenPermissions)
                .heightIn(min = 48.dp).padding(start = 48.dp, end = 16.dp, bottom = 8.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            SessionNote(if (english) "Paused until you allow RankAI summaries."
                else "尚未授权 RankAI，自动整理未生效", Modifier.weight(1f))
            PermissionLink(english)
        }
    }
}

@Composable
private fun PermissionLink(english: Boolean) {
    val tint = LocalNuwaPalette.current.brandText
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(if (english) "Settings" else "去设置", color = tint, fontSize = 13.sp)
        Icon(Icons.Rounded.ChevronRight, null, Modifier.size(16.dp), tint = tint)
    }
}

@Composable
private fun OverviewMetric(value: String, label: String, modifier: Modifier) {
    Column(modifier, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Text(value, fontSize = 20.sp, lineHeight = 25.sp, fontWeight = FontWeight.SemiBold,
            color = if (LocalNuwaPalette.current.isDark) Color(0xFFCFE5FF) else Color(0xFF204971))
        Text(label, fontSize = 12.sp, lineHeight = 17.sp, textAlign = TextAlign.Center, color = SessionInk)
    }
}

@Composable
private fun OverviewRule() {
    Spacer(Modifier.width(1.dp).height(26.dp).background(SessionInk.copy(alpha = .16f)))
}

/** The pressure scale is a display reference, not the selected model's limit or the auto-summary threshold. */
@Composable
internal fun SessionOverview(stats: ContextStats, locale: AppLocale, expanded: Boolean, onExpand: () -> Unit) {
    val palette = LocalNuwaPalette.current
    val english = locale == AppLocale.EN_US
    val tokens = ContextCompaction.formatTokens(stats.estimatedProjectedTokens)
    Column(Modifier.fillMaxWidth().clip(SessionCardShape)
        .background(if (palette.isDark) Color(0xFF1C3045) else Color(0xFFE4F1FF))) {
        val detailsLabel = if (english) {
            if (expanded) "Hide context details" else "Show context details"
        } else if (expanded) "收起上下文详情" else "查看上下文详情"
        BoxWithConstraints(Modifier.fillMaxWidth().disclosure(expanded, english, onExpand, detailsLabel)) {
            val narrow = maxWidth < 300.dp * LocalDensity.current.fontScale
            Row(Modifier.fillMaxWidth().padding(start = 10.dp, end = 12.dp, top = 14.dp, bottom = 14.dp),
                verticalAlignment = Alignment.CenterVertically) {
                if (narrow) {
                    Column(Modifier.weight(1f).padding(start = 6.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        Text(if (english) "${stats.totalRounds} turns · ${stats.compactedRounds} summarized"
                            else "共 ${stats.totalRounds} 轮 · 已整理 ${stats.compactedRounds} 轮",
                            fontSize = 15.sp, lineHeight = 21.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                        SessionNote(if (english) "Approx. $tokens tokens" else "预计 $tokens tokens")
                    }
                } else {
                    OverviewMetric(stats.totalRounds.toString(), if (english) "Turns" else "对话轮数", Modifier.weight(1f))
                    OverviewRule()
                    OverviewMetric(stats.compactedRounds.toString(), if (english) "Summarized" else "已整理轮数", Modifier.weight(1f))
                    OverviewRule()
                    OverviewMetric(tokens, if (english) "Est. tokens" else "Token 估算", Modifier.weight(1f))
                }
                SessionChevron(expanded)
            }
        }
        SessionExpansion(expanded) {
            Column(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 16.dp),
                verticalArrangement = Arrangement.spacedBy(7.dp)) {
                Box(Modifier.fillMaxWidth().height(4.dp).clip(CircleShape).background(SessionInk.copy(alpha = .12f))) {
                    Box(Modifier.fillMaxWidth(stats.pressure.toFloat().coerceIn(0f, 1f)).fillMaxHeight()
                        .clip(CircleShape).background(contextPressureColor(stats.pressure)))
                }
                val window = ContextCompaction.formatTokens(ContextCompaction.DISPLAY_CONTEXT_WINDOW_TOKENS)
                SessionNote(if (english) "Text estimate · $tokens tokens. The $window scale is for reference."
                    else "历史文字约 $tokens tokens，进度条以 $window 为参考")
                val measured = stats.lastMeasuredInputTokens?.let {
                    L10n.t("contextStatusMeasured", locale)
                        .replace("{round}", stats.lastMeasuredRound.toString())
                        .replace("{tokens}", ContextCompaction.formatTokens(it)) +
                        if (stats.measuredBeforeChange) L10n.t("contextStatusOlder", locale) else ""
                } ?: L10n.t("contextStatusMissing", locale)
                SessionNote(measured)
                SessionNote(if (english) "${stats.uncompactedRounds} turns kept in full, including ${stats.recentOriginalRounds} recent turns."
                    else "保留原文 ${stats.uncompactedRounds} 轮，含最近 ${stats.recentOriginalRounds} 轮")
                SessionNote(L10n.t("contextStatusNote", locale)
                    .replace("{docs}", stats.carriedDocs.toString()).replace("{images}", stats.carriedImages.toString()))
            }
        }
    }
}

@Composable
private fun SessionAction(
    icon: ImageVector, text: String, modifier: Modifier, onClick: () -> Unit,
) {
    Row(
        modifier.heightIn(min = 52.dp).nuwaTactileClickable(pressedScale = .98f, role = Role.Button, onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(icon, null, Modifier.size(18.dp), tint = SessionInk)
        Text(text, fontSize = 14.sp, lineHeight = 20.sp, fontWeight = FontWeight.Medium,
            color = LocalNuwaPalette.current.labelPrimary)
    }
}

@Composable
internal fun SessionTools(
    stats: ContextStats, character: Boolean, english: Boolean,
    onHandoff: () -> Unit, onCopy: () -> Unit, onExport: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val export = if (english) "Export turns" else "自选导出"
    if (character) {
        if (stats.totalRounds > 0) SessionGroup {
            SessionLine(Icons.Outlined.FileDownload, export,
                Modifier.nuwaTactileClickable(pressedScale = .985f, role = Role.Button, onClick = onExport),
                if (english) "Choose which turns to save" else "选择要保存的对话轮次") {
                Icon(Icons.Rounded.ChevronRight, null, Modifier.size(20.dp), tint = palette.labelTertiary)
            }
        }
        return
    }
    SessionGroup {
        val count = stats.activeCompactions.size
        val note = when {
            count > 0 -> if (english) "Bring recent turns and " + (if (count == 1) "one summary." else "$count summaries.") + " Keep the original chat."
                else "带上 $count 段摘要和近期对话，原会话保留"
            else -> if (english) "Continue from recent turns. This chat stays here."
                else "带上近期对话，原会话保留"
        }
        SessionLine(Icons.Outlined.Forum, if (english) "Continue in a new chat" else "带记忆开新对话",
            Modifier.nuwaTactileClickable(pressedScale = .985f, role = Role.Button, onClick = onHandoff), note) {
            Icon(Icons.Rounded.ChevronRight, null, Modifier.size(20.dp), tint = palette.labelTertiary)
        }
        SessionDivider(inset = false)
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            SessionAction(Icons.Outlined.ContentCopy, if (english) "Copy memory" else "复制记忆", Modifier.weight(1f), onCopy)
            if (stats.totalRounds > 0) {
                Spacer(Modifier.width(1.dp).height(18.dp).background(palette.rowDivider))
                SessionAction(Icons.Outlined.FileDownload, export, Modifier.weight(1f), onExport)
            }
        }
    }
}

@Composable
internal fun SessionPane(modifier: Modifier, content: @Composable () -> Unit) {
    Column(
        modifier.nuwaSheetTopDetent().verticalScroll(rememberScrollState()).padding(vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) { content() }
}

/** These notices affect what the next request contains. Keep them visible even with the details closed. */
@Composable
internal fun SessionContextAlerts(stats: ContextStats, locale: AppLocale) {
    val english = locale == AppLocale.EN_US
    val inset = Modifier.padding(horizontal = 8.dp)
    if (stats.uncoveredRoundRanges.isNotEmpty()) {
        val ranges = stats.uncoveredRoundRanges.joinToString(", ", limit = 5, truncated = "…") {
            if (it.first == it.last) it.first.toString() else "${it.first}–${it.last}"
        }
        SessionNote(L10n.t("contextStatusGaps", locale).replace("{ranges}", ranges), inset)
    }
    if (stats.activeCompactions.isEmpty()) return
    if (stats.omittedDocuments + stats.omittedImages > 0 || stats.carriedImages > 0) {
        val omitted = when {
            stats.omittedDocuments + stats.omittedImages == 0 -> ""
            english -> "${stats.omittedDocuments} documents and ${stats.omittedImages} images were omitted. "
            else -> "有 ${stats.omittedDocuments} 份文档、${stats.omittedImages} 张图片未随摘要带入。"
        }
        SessionNote(omitted + if (english) "Summaries do not read text in images. Save important rules as text."
            else "整理时不识别图中文字，重要规则建议转为文本。", inset)
    }
    if (stats.oversizedRuleDocuments > 0) {
        SessionNote(if (english)
            "${stats.oversizedRuleDocuments} rule files exceed 80 KiB. Only excerpts may enter the summary."
        else "${stats.oversizedRuleDocuments} 份规则文本超过 80 KiB，整理时可能仅采用摘录，原件不会随摘要重发。", inset)
    }
}

@Composable
internal fun SessionCompactFooter(
    locale: AppLocale, progress: CompactionProgress?, canCompact: Boolean, generating: Boolean,
    compactHeight: Boolean, onStop: () -> Unit, onStart: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val english = locale == AppLocale.EN_US
    if (progress == null && !canCompact) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = if (compactHeight) 6.dp else 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally)) {
            Icon(Icons.Rounded.CheckCircleOutline, null, Modifier.size(16.dp), tint = SessionInk)
            SessionNote(if (english) "No turns need summarizing yet" else "当前无需整理记忆")
        }
        return
    }
    HorizontalDivider(thickness = 0.75.dp, color = palette.controlBorder)
    Row(
        Modifier.fillMaxWidth().background(palette.cardBg)
            .padding(horizontal = 16.dp, vertical = if (compactHeight) 3.dp else 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        val hint = when {
            progress != null -> L10n.t("compactMemoryProgress", locale)
                .replace("{done}", progress.done.toString()).replace("{total}", progress.total.toString())
            generating -> if (english) "Wait for the reply to finish" else "回复完成后可整理记忆"
            else -> L10n.t("contextStatusAutoHint", locale)
        }
        SessionNote(hint, Modifier.weight(1f))
        val stopping = progress != null
        val enabled = stopping || !generating
        val fill = when {
            stopping -> palette.error.copy(alpha = .1f)
            enabled -> palette.brand
            else -> palette.controlFill
        }
        Box(
            Modifier.heightIn(min = 48.dp).clip(CircleShape).background(fill)
                .nuwaTactileClickable(enabled, role = Role.Button, onClick = if (stopping) onStop else onStart)
                .padding(horizontal = 18.dp, vertical = 9.dp), contentAlignment = Alignment.Center,
        ) {
            Text(L10n.t(if (stopping) "compactMemoryStopButton" else "compactMemoryNowButton", locale),
                fontSize = 14.sp, lineHeight = 20.sp, fontWeight = FontWeight.SemiBold,
                color = when { stopping -> palette.error; enabled -> Color.White; else -> palette.labelSecondary })
        }
    }
}
