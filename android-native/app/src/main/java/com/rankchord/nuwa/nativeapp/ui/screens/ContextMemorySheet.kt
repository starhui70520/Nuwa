package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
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
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeOff
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.produceState
import androidx.compose.runtime.key
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.ui.components.copyToClipboard
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.contextPressureColor
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaGlassSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaSheetTopDetent
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlin.math.max

/**
 * 模块职责：当前活跃对话的“会话设置与上下文记忆管理”半屏抽屉（Session Settings, Context Pressure & Compaction Memory Sheet）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：用户点击聊天顶栏右侧上下文压力环（`ContextStatusRing`）时由 `ChatScreen` 弹出。
 * - 功能矩阵：
 *   1. 语音朗读快捷静音/停止开关；
 *   2. 上下文 Token 水位概览条（投影估算 Token、最近一次真实测量输入 Token、已压缩/未压缩/近期原文轮次分布、未覆盖缺口与超长规则文件告警）及随摘要携带附件管理（[MemoryAttachmentList]）；
 *   3. 单会话自动压缩开关（角色单聊锁定开启并隐藏开关）；
 *   4. 跨窗口记忆接力（复制接力词 / 一键新建接力对话）与自选轮次导出入口；
 *   5. 活跃压缩记忆段落折叠浏览、关键词标签展示、摘要手工校订、单段/全量还原原文及已还原段落的一键撤销恢复，底部常驻手动“立即整理记忆 / 停止整理”操作栏。
 *
 * UI线程、手势阻尼与并发约束：
 * - 滚动容器挂载 [nuwaSheetTopDetent] 二段吸顶阻尼，避免在长记忆列表中滑回顶部时误触关闭半屏弹窗。
 * - 精确附件体积统计通过 `key(session?.id) + produceState` 在后台线程按需调用 `ChatViewModel.resolvedContextStats` 解析，首帧先以 `timeline.contextStats` 无延迟渲染。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ContextMemorySheet(
    viewModel: ChatViewModel,
    onDismiss: () -> Unit,
    onOpenSelectiveExport: () -> Unit,
) {
    val state by viewModel.uiState.collectAsState()
    val speechState by viewModel.speechState.collectAsState()
    val studioState by viewModel.creationStudioState.collectAsState()
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    val locale = state.settings.locale
    val session = state.activeSession
    val isCharacterSession = studioState.activeBinding(state.activeSessionId)?.mode == SessionRoleMode.CHARACTER_CHAT
    val timeline = state.activeTimeline
    val stats = key(session?.id) {
        val resolved by produceState(timeline?.contextStats, session) {
            value = if (session != null && !timeline?.contextStats?.activeCompactions.isNullOrEmpty()) {
                viewModel.resolvedContextStats(session)
            } else timeline?.contextStats
        }
        resolved
    }
    val hasSessionContext = session != null && stats != null
    val compactProgress = session?.let { state.compactingProgress[it.id] }
    val isSpeaking = speechState.speakingMessageId != null
    val ttsMuted = state.settings.ttsMuted
    val speakerActive = isSpeaking || !ttsMuted

    var showAutoCompactCaution by remember { mutableStateOf(false) }
    var showRestoreAllConfirm by remember { mutableStateOf(false) }
    var showOverwriteConfirm by remember { mutableStateOf(false) }
    val expandedSpans = remember { mutableStateMapOf<String, Boolean>() }
    val editingSpans = remember { mutableStateMapOf<String, Boolean>() }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.sheetBg,
    ) {
        NuwaProvideFontScale {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .then(if (hasSessionContext) Modifier.fillMaxHeight(0.88f) else Modifier)
                .navigationBarsPadding(),
        ) {
            // Header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Spacer(modifier = Modifier.size(36.dp))
                Text(
                    text = if (locale == AppLocale.EN_US) "Chat Settings" else "会话设置",
                    fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Box(
                    modifier = Modifier
                        .size(36.dp)
                        .nuwaGlassSurface(palette, CircleShape, elevation = 4.dp)
                        .clickable(onClick = onDismiss),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelPrimary, modifier = Modifier.size(18.dp))
                }
            }

            // Scrollable Cards
            Column(
                modifier = Modifier
                    .then(if (hasSessionContext) Modifier.weight(1f) else Modifier)
                    .nuwaSheetTopDetent()
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = 16.dp, vertical = 8.dp)
                    .padding(bottom = if (hasSessionContext) 0.dp else 16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                // Card 0: Voice Read-Aloud Quick Control (always available, synced with SessionSettingsModal)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(16.dp))
                        .background(palette.cardBg)
                        .padding(16.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(
                            text = if (locale == AppLocale.EN_US) "Read Aloud" else "语音朗读",
                            fontSize = 15.5.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.labelPrimary,
                        )
                        val speakDesc = when {
                            isSpeaking -> if (locale == AppLocale.EN_US) "Reading current reply" else "正在朗读当前回复"
                            ttsMuted -> if (locale == AppLocale.EN_US) "Muted, auto-play disabled" else "已静音，不会自动播报"
                            else -> if (locale == AppLocale.EN_US) "Enabled for reply playback" else "已开启，可朗读回复"
                        }
                        Text(speakDesc, fontSize = 12.5.sp, color = palette.labelTertiary, lineHeight = 18.sp)
                    }
                    Row(
                        modifier = Modifier
                            .then(
                                if (speakerActive) {
                                    Modifier.clip(CircleShape).background(palette.brand)
                                } else {
                                    Modifier.nuwaPillSurface(palette)
                                }
                            )
                            .clickable(onClick = viewModel::toggleTtsMuted)
                            .padding(horizontal = 14.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Icon(
                            imageVector = if (speakerActive) Icons.AutoMirrored.Rounded.VolumeUp else Icons.AutoMirrored.Rounded.VolumeOff,
                            contentDescription = null,
                            tint = if (speakerActive) Color.White else palette.labelPrimary,
                            modifier = Modifier.size(16.dp),
                        )
                        val btnText = when {
                            isSpeaking -> if (locale == AppLocale.EN_US) "Stop" else "停止朗读"
                            ttsMuted -> if (locale == AppLocale.EN_US) "Muted" else "已静音"
                            else -> if (locale == AppLocale.EN_US) "On" else "已开启"
                        }
                        Text(
                            text = btnText,
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Medium,
                            color = if (speakerActive) Color.White else palette.labelPrimary,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                }

                if (session == null || stats == null) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(palette.cardBg)
                            .padding(16.dp),
                    ) {
                        Text(
                            text = if (locale == AppLocale.EN_US) {
                                "Once you start a conversation, context usage, auto-compact, and memory management will appear here."
                            } else {
                                "开始对话后，这里将实时显示上下文水位、自动压缩与记忆管理。"
                            },
                            fontSize = 13.5.sp,
                            color = palette.labelTertiary,
                            lineHeight = 20.sp,
                        )
                    }
                } else {
                // Card 1: Context Overview
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(16.dp))
                        .background(palette.cardBg)
                        .padding(16.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    val tokLabel = L10n.t("contextStatusCurrentTokens", locale)
                        .replace("{tokens}", ContextCompaction.formatTokens(stats.estimatedProjectedTokens))
                    Text(tokLabel, fontSize = 16.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)

                    val fillRatio = max(0.04f, stats.pressure.toFloat().coerceIn(0f, 1f))
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(7.dp)
                            .clip(CircleShape)
                            .background(palette.controlFill),
                    ) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth(fillRatio)
                                .fillMaxHeight()
                                .clip(CircleShape)
                                .background(contextPressureColor(stats.pressure)),
                        )
                    }

                    val measured = stats.lastMeasuredInputTokens?.let { tokens ->
                        L10n.t("contextStatusMeasured", locale)
                            .replace("{round}", stats.lastMeasuredRound.toString())
                            .replace("{tokens}", ContextCompaction.formatTokens(tokens)) +
                            if (stats.measuredBeforeChange) L10n.t("contextStatusOlder", locale) else ""
                    } ?: L10n.t("contextStatusMissing", locale)
                    Text(measured, fontSize = 14.sp, color = palette.labelPrimary)
                    val breakdown = L10n.t("contextStatusBreakdown", locale)
                        .replace("{total}", stats.totalRounds.toString())
                        .replace("{compacted}", stats.compactedRounds.toString())
                        .replace("{raw}", stats.uncompactedRounds.toString())
                        .replace("{tail}", stats.recentOriginalRounds.toString())
                    Text(breakdown, fontSize = 13.sp, color = palette.labelSecondary)
                    if (stats.uncoveredRoundRanges.isNotEmpty()) {
                        val ranges = stats.uncoveredRoundRanges.joinToString(", ", limit = 5, truncated = "…") {
                            if (it.first == it.last) it.first.toString() else "${it.first}–${it.last}"
                        }
                        Text(L10n.t("contextStatusGaps", locale).replace("{ranges}", ranges),
                            fontSize = 13.sp, color = palette.labelSecondary)
                    }
                    Text(L10n.t("contextStatusNote", locale)
                        .replace("{docs}", stats.carriedDocs.toString()).replace("{images}", stats.carriedImages.toString()),
                        fontSize = 12.sp, color = palette.labelSecondary)
                    if (stats.activeCompactions.isNotEmpty()) {
                        if (stats.omittedDocuments + stats.omittedImages > 0 || stats.carriedImages > 0) {
                            val detail = if (locale == AppLocale.EN_US)
                                "${stats.omittedDocuments} documents and ${stats.omittedImages} images were not selected. Text summaries cannot read image text. Convert important rules to text."
                            else "有 ${stats.omittedDocuments} 份文档、${stats.omittedImages} 张图片未随摘要带入。压缩不识别图中文字，重要规则建议转为文本。"
                            Text(detail, fontSize = 12.sp, color = palette.labelSecondary)
                        }
                        if (stats.oversizedRuleDocuments > 0) {
                            Text(if (locale == AppLocale.EN_US)
                                "${stats.oversizedRuleDocuments} rule files exceed 80 KiB. Only excerpts may enter the summary."
                            else "${stats.oversizedRuleDocuments} 份规则文本超过 80 KiB，压缩时可能仅采用摘录，原件不会随摘要重发。",
                                fontSize = 12.sp, color = palette.labelSecondary)
                        }
                        MemoryAttachmentList(
                            session, viewModel, english = locale == AppLocale.EN_US,
                            editingEnabled = compactProgress == null && state.streamingSessionId != session.id,
                        )
                    }
                }

                // Card 2: Per-Session Auto-Compact Switch (hidden in Character sessions where compaction is fixed ON)
                if (!isCharacterSession) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(palette.cardBg)
                            .padding(16.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Text(L10n.t("contextStatusAutoCompactLabel", locale), fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                            Text(L10n.t("contextStatusAutoCompactDesc", locale), fontSize = 12.5.sp, color = palette.labelTertiary, lineHeight = 18.sp)
                        }
                        val autoOn = session.autoCompact == true && state.settings.autoCompactEnabled
                        Switch(
                            checked = autoOn,
                            onCheckedChange = { next ->
                                if (next) {
                                    showAutoCompactCaution = true
                                } else {
                                    viewModel.setSessionAutoCompact(session.id, false)
                                }
                            },
                            colors = SwitchDefaults.colors(checkedThumbColor = Color.White, checkedTrackColor = palette.brand),
                        )
                    }
                }

                // Card 3: Handoff to New Chat + Selective Rounds Export (hidden handoff for single-thread character chat)
                if (!isCharacterSession || stats.totalRounds > 0) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(palette.cardBg)
                            .padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        if (!isCharacterSession) {
                            Text(L10n.t("handoffLabel", locale), fontSize = 15.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                            val handoffDesc = if (stats.activeCompactions.isNotEmpty()) {
                                L10n.t("handoffDescWithMemory", locale).replace("{count}", stats.activeCompactions.size.toString())
                            } else {
                                L10n.t("handoffDescNoMemory", locale)
                            }
                            Text(handoffDesc, fontSize = 12.5.sp, color = palette.labelSecondary, lineHeight = 18.sp)
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Box(
                                    modifier = Modifier
                                        .nuwaPillSurface(palette)
                                        .clickable {
                                            viewModel.buildHandoffTextAsync(session.id) { text ->
                                                if (!text.isNullOrBlank()) {
                                                    copyToClipboard(context, text)
                                                    viewModel.showToast(L10n.t("handoffCopiedToast", locale))
                                                }
                                            }
                                        }
                                        .padding(horizontal = 14.dp, vertical = 7.dp),
                                ) {
                                    Text(L10n.t("handoffCopyBtn", locale), fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                                }
                                Box(
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .background(palette.brand)
                                        .clickable {
                                            onDismiss()
                                            viewModel.handoffToNewChat(session.id)
                                        }
                                        .padding(horizontal = 14.dp, vertical = 7.dp),
                                ) {
                                    Text(L10n.t("handoffNewChatBtn", locale), fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                                }
                            }
                        }
                        if (stats.totalRounds > 0) {
                            Box(
                                modifier = Modifier
                                    .nuwaPillSurface(palette)
                                    .clickable {
                                        onDismiss()
                                        onOpenSelectiveExport()
                                    }
                                    .padding(horizontal = 14.dp, vertical = 7.dp),
                            ) {
                                Text(if (locale == AppLocale.EN_US) "Export selected turns" else "自选导出", fontSize = 13.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                            }
                        }
                    }
                }

                // Disabled Compactions Undo Banner
                if (stats.disabledCompactions.isNotEmpty()) {
                    val cnt = stats.disabledCompactions.size
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(14.dp))
                            .background(palette.brand.copy(alpha = if (palette.isDark) 0.16f else 0.08f))
                            .border(0.75.dp, palette.brand.copy(alpha = 0.28f), RoundedCornerShape(14.dp))
                            .padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(
                            text = L10n.t("compactMemoryUndoRestoreHint", locale).replace("{count}", cnt.toString()),
                            fontSize = 13.sp,
                            color = palette.labelPrimary,
                        )
                        Box(
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(palette.brand)
                                .clickable { viewModel.enableDisabledCompactions(session.id) }
                                .padding(horizontal = 14.dp, vertical = 6.dp),
                        ) {
                            Text(
                                text = L10n.t("compactMemoryUndoRestoreBtn", locale).replace("{count}", cnt.toString()),
                                fontSize = 12.5.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = Color.White,
                            )
                        }
                    }
                }

                // Memory Blocks Header + Restore All
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(top = 4.dp, start = 4.dp, end = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        text = L10n.t("contextStatusMemoryListTitle", locale).replace("{count}", stats.activeCompactions.size.toString()),
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Medium,
                        color = palette.labelTertiary,
                    )
                    if (!isCharacterSession && stats.activeCompactions.isNotEmpty()) {
                        Text(
                            text = L10n.t("compactMemoryRestoreAll", locale),
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Medium,
                            color = palette.error,
                            modifier = Modifier.clickable { showRestoreAllConfirm = true },
                        )
                    }
                }

                if (stats.activeCompactions.isEmpty()) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(16.dp))
                            .background(palette.cardBg)
                            .padding(16.dp),
                    ) {
                        Text(
                            text = L10n.t("contextStatusMemoryEmptyManual", locale),
                            fontSize = 13.5.sp,
                            color = palette.labelTertiary,
                            lineHeight = 20.sp,
                        )
                    }
                } else {
                    for (resolved in stats.activeCompactions) {
                        val span = resolved.span
                        val isExp = expandedSpans[span.id] == true
                        val isEd = editingSpans[span.id] == true
                        var draft by remember(span.id, span.summary) { mutableStateOf(span.summary) }

                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(16.dp))
                                .background(palette.cardBg)
                                .padding(14.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clickable { expandedSpans[span.id] = !isExp },
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                Text(span.title, fontSize = 14.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, modifier = Modifier.weight(1f))
                                if (span.editedByUser == true) {
                                    Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(palette.brand))
                                }
                                Text(
                                    text = L10n.t(if (isExp) "compactMemoryCollapse" else "compactMemoryExpand", locale),
                                    fontSize = 12.5.sp,
                                    color = palette.brandText,
                                )
                            }

                            AnimatedVisibility(visible = isExp) {
                                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    if (!span.keywords.isNullOrEmpty()) {
                                        Row(
                                            modifier = Modifier.horizontalScroll(rememberScrollState()),
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            for (kw in span.keywords) {
                                                Text(
                                                    text = kw,
                                                    fontSize = 11.5.sp,
                                                    color = palette.brandText,
                                                    modifier = Modifier
                                                        .clip(CircleShape)
                                                        .background(palette.brand.copy(alpha = 0.11f))
                                                        .padding(horizontal = 8.dp, vertical = 3.dp),
                                                )
                                            }
                                        }
                                    }

                                    if (isEd) {
                                        BasicTextField(
                                            value = draft,
                                            onValueChange = { draft = it },
                                            textStyle = TextStyle(color = palette.labelPrimary, fontSize = 13.sp, lineHeight = 20.sp),
                                            cursorBrush = SolidColor(palette.brand),
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .heightIn(min = 140.dp, max = 240.dp)
                                                .clip(RoundedCornerShape(12.dp))
                                                .background(palette.sheetBg)
                                                .padding(10.dp),
                                        )
                                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                                            Box(
                                                modifier = Modifier.nuwaPillSurface(palette).clickable {
                                                    draft = span.summary
                                                    editingSpans[span.id] = false
                                                }.padding(horizontal = 12.dp, vertical = 5.dp),
                                            ) { Text(L10n.t("compactMemoryCancel", locale), fontSize = 12.5.sp, color = palette.labelSecondary) }
                                            Box(
                                                modifier = Modifier.clip(CircleShape).background(palette.brand).clickable {
                                                    viewModel.updateCompactionSummary(session.id, span.id, draft)
                                                    editingSpans[span.id] = false
                                                }.padding(horizontal = 12.dp, vertical = 5.dp),
                                            ) { Text(L10n.t("compactMemorySave", locale), fontSize = 12.5.sp, fontWeight = FontWeight.Medium, color = Color.White) }
                                        }
                                    } else {
                                        Text(span.summary, fontSize = 13.sp, lineHeight = 20.sp, color = palette.labelSecondary)
                                        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                                            if (!isCharacterSession) {
                                                Box(
                                                    modifier = Modifier.nuwaPillSurface(palette, destructive = true).clickable {
                                                        viewModel.disableCompactionSpan(session.id, span.id)
                                                    }.padding(horizontal = 12.dp, vertical = 5.dp),
                                                ) { Text(L10n.t("compactMemoryRestore", locale), fontSize = 12.5.sp, color = palette.error) }
                                            }
                                            Box(
                                                modifier = Modifier.nuwaPillSurface(palette).clickable {
                                                    editingSpans[span.id] = true
                                                }.padding(horizontal = 12.dp, vertical = 5.dp),
                                            ) { Text(L10n.t("compactMemoryEdit", locale), fontSize = 12.5.sp, color = palette.labelPrimary) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                }
            }

            // Sticky Bottom Footer (shown when inside an active conversation)
            if (session != null && stats != null) {
            HorizontalDivider(thickness = 0.75.dp, color = palette.controlBorder)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(palette.cardBg)
                    .padding(horizontal = 16.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                val hint = when {
                    compactProgress != null -> L10n.t("compactMemoryProgress", locale)
                        .replace("{done}", compactProgress.done.toString())
                        .replace("{total}", compactProgress.total.toString())
                    !stats.canManualCompact -> L10n.t("contextStatusUpToDate", locale)
                    else -> L10n.t("contextStatusAutoHint", locale)
                }
                Text(hint, fontSize = 12.5.sp, color = palette.labelSecondary, modifier = Modifier.weight(1f))

                if (compactProgress != null) {
                    Box(
                        modifier = Modifier
                            .nuwaPillSurface(palette, destructive = true)
                            .clickable { viewModel.stopCompaction(session.id) }
                            .padding(horizontal = 16.dp, vertical = 8.dp),
                    ) {
                        Text(L10n.t("compactMemoryStopButton", locale), fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = palette.error)
                    }
                } else {
                    val enabled = stats.canManualCompact && !state.isGenerating
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(if (enabled) palette.brand else palette.brand.copy(alpha = 0.35f))
                            .clickable(enabled = enabled) {
                                if (stats.disabledCompactions.isNotEmpty()) {
                                    showOverwriteConfirm = true
                                } else {
                                    viewModel.compactSession(session.id, purgeDisabled = false)
                                }
                            }
                            .padding(horizontal = 16.dp, vertical = 8.dp),
                    ) {
                        Text(L10n.t("compactMemoryNowButton", locale), fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                    }
                }
            }
            }
        }
        }
    }

    if (showAutoCompactCaution && session != null) {
        AlertDialog(
            onDismissRequest = { showAutoCompactCaution = false },
            title = { Text(L10n.t("autoCompactCautionTitle", locale)) },
            text = { Text(L10n.t("autoCompactCautionDesc", locale)) },
            confirmButton = {
                TextButton(onClick = {
                    showAutoCompactCaution = false
                    viewModel.setSessionAutoCompact(session.id, true)
                }) { Text(L10n.t("autoCompactCautionConfirmBtn", locale)) }
            },
            dismissButton = {
                TextButton(onClick = { showAutoCompactCaution = false }) { Text(L10n.t("cancel", locale)) }
            },
        )
    }

    if (showRestoreAllConfirm && session != null && stats != null) {
        val desc = L10n.t("compactMemoryRestoreAllConfirmDesc", locale)
            .replace("{spans}", stats.activeCompactions.size.toString())
            .replace("{rounds}", stats.compactedRounds.toString())
        AlertDialog(
            onDismissRequest = { showRestoreAllConfirm = false },
            title = { Text(L10n.t("compactMemoryRestoreAllConfirmTitle", locale)) },
            text = { Text(desc) },
            confirmButton = {
                TextButton(onClick = {
                    showRestoreAllConfirm = false
                    viewModel.disableAllCompactions(session.id)
                }) { Text(L10n.t("compactMemoryRestoreAllConfirmBtn", locale), color = palette.error) }
            },
            dismissButton = {
                TextButton(onClick = { showRestoreAllConfirm = false }) { Text(L10n.t("cancel", locale)) }
            },
        )
    }

    if (showOverwriteConfirm && session != null && stats != null) {
        val desc = L10n.t("compactOverwriteDisabledConfirmDesc", locale)
            .replace("{count}", stats.disabledCompactions.size.toString())
        AlertDialog(
            onDismissRequest = { showOverwriteConfirm = false },
            title = { Text(L10n.t("compactOverwriteDisabledConfirmTitle", locale)) },
            text = { Text(desc) },
            confirmButton = {
                TextButton(onClick = {
                    showOverwriteConfirm = false
                    viewModel.compactSession(session.id, purgeDisabled = true)
                }) { Text(L10n.t("compactOverwriteDisabledConfirmBtn", locale)) }
            },
            dismissButton = {
                TextButton(onClick = { showOverwriteConfirm = false }) { Text(L10n.t("cancel", locale)) }
            },
        )
    }
}
