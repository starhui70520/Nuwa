package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.systemBars
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Description
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.movableContentOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.produceState
import androidx.compose.runtime.key
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.ContextStats
import com.rankchord.nuwa.nativeapp.ui.components.copyToClipboard
import com.rankchord.nuwa.nativeapp.ui.components.summaryLongPress
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import com.rankchord.nuwa.nativeapp.viewmodel.MemoryAccess

/**
 * 模块职责：当前活跃对话的“会话设置与上下文记忆管理”半屏抽屉（Session Settings, Context Pressure & Compaction Memory Sheet）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：用户点击聊天顶栏右侧上下文压力环（`ContextStatusRing`）时由 `ChatScreen` 弹出。
 * - 功能矩阵：
 *   1. 语音朗读快捷静音/停止开关；
 *   2. 上下文 Token 水位概览条（投影估算 Token、最近一次真实测量输入 Token、已压缩/未压缩/近期原文轮次分布、未覆盖缺口与超长规则文件告警）及随摘要携带附件管理（[MemoryAttachmentList]）；
 *   3. 单会话自动压缩开关（角色单聊只显示授权状态）；
 *   4. 跨窗口记忆接力（复制接力词 / 一键新建接力对话）与自选轮次导出入口；
 *   5. 活跃压缩记忆段落折叠浏览、关键词标签展示、摘要手工校订、单段/全量还原原文及已还原段落的一键撤销恢复，底部常驻手动“立即整理记忆 / 停止整理”操作栏。
 *
 * UI线程、手势阻尼与并发约束：
 * - 滚动容器挂载 [SessionPane] 二段吸顶阻尼，避免在长记忆列表中滑回顶部时误触关闭半屏弹窗。
 * - 精确附件体积统计通过 `key(session.id, timeline.version) + produceState` 在后台线程按需调用 `ChatViewModel.resolvedContextStats` 解析，首帧先以 `timeline.contextStats` 无延迟渲染。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ContextMemorySheet(
    viewModel: ChatViewModel,
    onDismiss: () -> Unit,
    onOpenSelectiveExport: () -> Unit,
    onOpenMemorySettings: () -> Unit,
) {
    val state by viewModel.uiState.collectAsState()
    val speechState by viewModel.speechState.collectAsState()
    val studioState by viewModel.creationStudioState.collectAsState()
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    val locale = state.settings.locale
    val session = state.activeSession
    val isCharacterSession = studioState.activeBinding(state.activeSessionId)?.mode == SessionRoleMode.CHARACTER_CHAT
    // 会话先提交，时间线稍后在后台投影。按投影版本更新统计，避免重新启用摘要后仍显示停用状态。
    val timeline = state.activeTimeline?.takeIf { it.sessionId == session?.id }
    val stats = if (session != null && timeline != null && timeline.contextStats.activeCompactions.isNotEmpty()) {
        key(session.id, timeline.version) {
            val resolved by produceState(timeline.contextStats) {
                value = viewModel.resolvedContextStats(session)
            }
            resolved
        }
    } else timeline?.contextStats
    val compactProgress = session?.let { state.compactingProgress[it.id] }
    val isSpeaking = speechState.speakingMessageId != null
    val ttsMuted = state.settings.ttsMuted
    val english = locale == AppLocale.EN_US
    val config = LocalConfiguration.current
    val landscape = config.screenWidthDp > config.screenHeightDp
    val compactHeight = config.screenHeightDp < 500
    val bars = WindowInsets.systemBars.asPaddingValues()
    val height = config.screenHeightDp.dp
    val sheetLimit = minOf(height * .90f, height - bars.calculateTopPadding() - bars.calculateBottomPadding() - 6.dp)
        .coerceAtLeast(0.dp)

    var showAutoCompactCaution by remember(session?.id) { mutableStateOf(false) }
    var showRestoreAllConfirm by remember(session?.id) { mutableStateOf(false) }
    var showOverwriteConfirm by remember(session?.id) { mutableStateOf(false) }
    var showDetails by rememberSaveable(session?.id) { mutableStateOf(false) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        sheetMaxWidth = if (landscape) 840.dp else 560.dp,
        containerColor = palette.sheetBg,
        dragHandle = null,
    ) {
        NuwaProvideFontScale {
            Column(
                Modifier.fillMaxWidth()
                    .heightIn(max = sheetLimit)
                    .navigationBarsPadding(),
            ) {
                if (!compactHeight) {
                    Box(Modifier.padding(top = 10.dp, bottom = 2.dp).align(Alignment.CenterHorizontally)
                        .size(34.dp, 4.dp).clip(CircleShape).background(palette.labelTertiary.copy(alpha = .48f)))
                }
                Box(Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = if (compactHeight) 0.dp else 3.dp)) {
                    Text(if (english) "Chat Settings" else "会话设置", Modifier.align(Alignment.Center),
                        fontSize = 17.sp, lineHeight = 23.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                    Box(Modifier.align(Alignment.CenterEnd).size(48.dp).clip(CircleShape)
                        .clickable(role = Role.Button, onClick = onDismiss), contentAlignment = Alignment.Center) {
                        Icon(Icons.Rounded.Close, if (english) "Close" else "关闭",
                            Modifier.size(30.dp).background(palette.controlFill, CircleShape).padding(6.dp),
                            tint = palette.labelSecondary)
                    }
                }
                key(session?.id) {
                    if (session == null || stats == null) {
                        SessionPane(Modifier.weight(1f, fill = false).padding(horizontal = 16.dp)) {
                            SessionGroup { SessionReadAloud(english, isSpeaking, ttsMuted, viewModel::toggleTtsMuted) }
                            SessionNote(
                                if (english) "Start a chat to manage images, summaries and exports."
                                else "开始对话后，可在这里管理图片、整理记忆和导出对话。",
                                Modifier.padding(start = 8.dp, end = 8.dp, bottom = 10.dp),
                            )
                        }
                    } else {
                        val controls: @Composable () -> Unit = {
                            SessionGroup {
                                SessionReadAloud(english, isSpeaking, ttsMuted, viewModel::toggleTtsMuted)
                                SessionDivider()
                                SessionAutoCompact(
                                    english, isCharacterSession,
                                    enabled = session.autoCompact == true && state.settings.autoCompactEnabled,
                                    authorized = MemoryAccess.allowsSummary(state.settings),
                                    onOpenPermissions = {
                                        onDismiss()
                                        onOpenMemorySettings()
                                    },
                                ) { enable ->
                                    if (enable) showAutoCompactCaution = true
                                    else viewModel.setSessionAutoCompact(session.id, false)
                                }
                                SessionDivider()
                                FixedMemorySection(session, timeline?.messages.orEmpty(), viewModel, locale)
                                SessionDivider()
                                ImageMemorySection(session, viewModel, locale)
                            }
                        }
                        val overview: @Composable () -> Unit = {
                            SessionOverview(stats, locale, showDetails) { showDetails = !showDetails }
                            SessionContextAlerts(stats, locale)
                        }
                        val memory: @Composable () -> Unit = {
                            SessionTools(stats, isCharacterSession, english,
                                onHandoff = {
                                    onDismiss()
                                    viewModel.handoffToNewChat(session.id)
                                },
                                onCopy = {
                                    viewModel.buildHandoffTextAsync(session.id) { text ->
                                        if (!text.isNullOrBlank()) {
                                            copyToClipboard(context, text)
                                            viewModel.showToast(L10n.t("handoffCopiedToast", locale))
                                        }
                                    }
                                },
                                onExport = {
                                    onDismiss()
                                    onOpenSelectiveExport()
                                },
                            )
                            SessionSummaries(
                                viewModel, session, stats, isCharacterSession, locale,
                                editingEnabled = compactProgress == null && state.streamingSessionId != session.id,
                            ) {
                                showRestoreAllConfirm = true
                            }
                        }
                        // 横竖屏重排时保留正在编辑的摘要、固定记忆、图片别名和分页。
                        val placeControls = remember { movableContentOf<@Composable () -> Unit> { it() } }
                        val placeMemory = remember { movableContentOf<@Composable () -> Unit> { it() } }
                        BoxWithConstraints(Modifier.fillMaxWidth().weight(1f, fill = false).padding(horizontal = 16.dp)) {
                            if (landscape && maxWidth >= 640.dp) {
                                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                                    SessionPane(Modifier.weight(1f)) { placeControls(controls) }
                                    SessionPane(Modifier.weight(1f)) {
                                        overview()
                                        placeMemory(memory)
                                    }
                                }
                            } else {
                                SessionPane(Modifier.fillMaxWidth()) {
                                    overview()
                                    placeControls(controls)
                                    placeMemory(memory)
                                }
                            }
                        }

                        SessionCompactFooter(
                            locale, compactProgress, stats.canManualCompact, state.isGenerating, compactHeight,
                            onStop = { viewModel.stopCompaction(session.id) },
                            onStart = {
                                if (stats.disabledCompactions.isNotEmpty()) showOverwriteConfirm = true
                                else viewModel.compactSession(session.id, purgeDisabled = false)
                            },
                        )
                    }
                }
            }
        }
    }

    if (showAutoCompactCaution && session != null) {
        AlertDialog(
            onDismissRequest = { showAutoCompactCaution = false },
            title = { Text(if (english) "Auto-summarize?" else "开启自动整理？") },
            text = {
                val permission = if (MemoryAccess.allowsSummary(state.settings)) ""
                    else if (english) " You also need to allow RankAI summaries in Settings."
                    else "需在设置中允许 RankAI 自动压缩后才会生效。"
                Text((if (english) "Older turns will be summarized before sending. Details may be lost, which can affect creative work. Original messages are kept."
                    else "长对话发送前会先整理早期内容，可能遗漏细节，影响创作连贯性。原消息会保留。") + permission,
                    Modifier.verticalScroll(rememberScrollState()))
            },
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
            text = { Text(desc, Modifier.verticalScroll(rememberScrollState())) },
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
            text = { Text(desc, Modifier.verticalScroll(rememberScrollState())) },
            confirmButton = {
                TextButton(onClick = {
                    showOverwriteConfirm = false
                    viewModel.compactSession(session.id, purgeDisabled = true)
                }) { Text(L10n.t("compactOverwriteDisabledConfirmBtn", locale), color = palette.error) }
            },
            dismissButton = {
                TextButton(onClick = { showOverwriteConfirm = false }) { Text(L10n.t("cancel", locale)) }
            },
        )
    }
}

@Composable
private fun SessionSummaries(
    viewModel: ChatViewModel,
    session: ChatSession,
    stats: ContextStats,
    isCharacterSession: Boolean,
    locale: AppLocale,
    editingEnabled: Boolean,
    onRestoreAll: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val sessionId = session.id
    val english = locale == AppLocale.EN_US

    // 已还原的摘要在重新整理前仍可恢复。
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
                    .clickable { viewModel.enableDisabledCompactions(sessionId) }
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

    if (stats.activeCompactions.isEmpty()) return
    var pin by remember(sessionId) { mutableStateOf<FixedMemoryDraft?>(null) }
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 8.dp).heightIn(min = 36.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = L10n.t("contextStatusMemoryListTitle", locale).replace("{count}", stats.activeCompactions.size.toString()),
                fontSize = 13.sp,
                fontWeight = FontWeight.Medium,
                color = palette.labelSecondary,
                modifier = Modifier.weight(1f),
            )
            if (!isCharacterSession) {
                Text(
                    text = L10n.t("compactMemoryRestoreAll", locale),
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Medium,
                    color = palette.labelSecondary,
                    modifier = Modifier.clickable(role = Role.Button, onClick = onRestoreAll).padding(vertical = 10.dp),
                )
            }
        }

        SessionGroup {
            for (resolved in stats.activeCompactions) {
                val span = resolved.span
                key(span.id) {
                    var expanded by remember { mutableStateOf(false) }
                    var editing by remember { mutableStateOf(false) }
                    var draft by remember(span.summary) { mutableStateOf(span.summary) }
                    val first = resolved.startRoundIndex + 1
                    val last = resolved.endRoundIndex + 1
                    val range = if (first == last) {
                        if (english) "Turn $first" else "第 $first 轮"
                    } else if (english) "Turns $first–$last" else "第 $first–$last 轮"
                    val note = if (span.editedByUser == true) {
                        range + if (english) " · Edited" else " · 已编辑"
                    } else range
                    val saved = session.fixedMemories.forSummary(span.id)
                    val memoryLabel = fixedMemoryLabel(english, saved != null)
                    val onRemember = { pin = FixedMemoryDraft(saved, spanId = span.id, source = span.summary) }
                    SessionDisclosure(Icons.Outlined.Description, span.title, expanded, english, note,
                        longClickLabel = memoryLabel, onLongClick = if (editing) null else onRemember) {
                        expanded = !expanded
                    }
                    SessionExpansion(expanded) {
                        Column(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)) {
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

                            if (editing) {
                                SessionSummaryEditor(
                                    locale, draft, onChange = { draft = it },
                                    onCancel = {
                                        draft = span.summary
                                        editing = false
                                    },
                                    onSave = {
                                        viewModel.updateCompactionSummary(sessionId, span.id, draft)
                                        editing = false
                                    },
                                )
                            } else {
                                Text(span.summary, Modifier.fillMaxWidth().summaryLongPress(memoryLabel, onRemember),
                                    fontSize = 13.sp, lineHeight = 20.sp, color = palette.labelSecondary)
                                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                                    if (!isCharacterSession) {
                                        Box(
                                            modifier = Modifier.nuwaPillSurface(palette, destructive = true).clickable {
                                                viewModel.disableCompactionSpan(sessionId, span.id)
                                            }.padding(horizontal = 12.dp, vertical = 9.dp),
                                        ) { Text(if (english) "Restore text" else "还原原文", fontSize = 12.5.sp, color = palette.error) }
                                    }
                                    Box(
                                        modifier = Modifier.nuwaPillSurface(palette).clickable {
                                            editing = true
                                        }.padding(horizontal = 12.dp, vertical = 9.dp),
                                    ) { Text(L10n.t("compactMemoryEdit", locale), fontSize = 12.5.sp, color = palette.labelPrimary) }
                                }
                            }
                        }
                    }
                    SessionDivider()
                }
            }
            MemoryAttachmentList(session, viewModel, english, editingEnabled)
        }
    }
    pin?.let { draft ->
        FixedMemoryEditor(draft, sessionId, session.fixedMemories, viewModel, locale) { pin = null }
    }
}

@Composable
private fun SessionSummaryEditor(
    locale: AppLocale, draft: String, onChange: (String) -> Unit, onCancel: () -> Unit, onSave: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val config = LocalConfiguration.current
    val compactHeight = config.screenHeightDp < 500
    val editor = remember { BringIntoViewRequester() }
    // Move the editor and its actions into the new scroll container after a layout change.
    LaunchedEffect(config.screenWidthDp, config.screenHeightDp) {
        withFrameNanos { }
        editor.bringIntoView()
    }
    Column(
        Modifier.fillMaxWidth().bringIntoViewRequester(editor).padding(vertical = 4.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        BasicTextField(
            value = draft, onValueChange = onChange,
            textStyle = TextStyle(color = palette.labelPrimary, fontSize = 14.sp, lineHeight = 21.sp),
            cursorBrush = SolidColor(palette.brand),
            modifier = Modifier.fillMaxWidth()
                .heightIn(min = if (compactHeight) 88.dp else 140.dp, max = if (compactHeight) 148.dp else 240.dp)
                .clip(RoundedCornerShape(12.dp)).background(palette.sheetBg).padding(10.dp),
        )
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
            Box(Modifier.nuwaPillSurface(palette).clickable(role = Role.Button, onClick = onCancel)
                .padding(horizontal = 14.dp, vertical = 9.dp)) {
                Text(L10n.t("compactMemoryCancel", locale), fontSize = 13.sp, color = palette.labelSecondary)
            }
            val enabled = draft.isNotBlank()
            Box(Modifier.clip(CircleShape).background(if (enabled) palette.brand else palette.controlFill)
                .clickable(enabled = enabled, role = Role.Button, onClick = onSave)
                .padding(horizontal = 14.dp, vertical = 9.dp)) {
                Text(L10n.t("compactMemorySave", locale), fontSize = 13.sp, fontWeight = FontWeight.Medium,
                    color = if (enabled) Color.White else palette.labelSecondary)
            }
        }
    }
}
