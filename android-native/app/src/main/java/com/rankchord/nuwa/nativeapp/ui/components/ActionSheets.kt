package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Chat
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.CreateNewFolder
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.FolderZip
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.RadioButtonUnchecked
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.IncomingFileRequest
import com.rankchord.nuwa.nativeapp.network.AppUpdateInfo
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.ContextRound
import com.rankchord.nuwa.nativeapp.service.MarkdownExportOptions
import com.rankchord.nuwa.nativeapp.ui.screens.SegmentedCapsuleTabs
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaSheetTopDetent

/**
 * 模块职责：通用导出菜单、外部传入文件分流菜单、自选对话轮次导出弹窗及应用内版本更新对话框集合；
 * 两个导出弹窗在格式为 Markdown 时额外提供「包含深度思考 / 包含消息时间」开关（[MarkdownExportOptionsCard]）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ChatScreen` 与 `SettingsSheet` 根据导出意图、`ChatUiState.pendingIncomingFile` 或 `ChatUiState.pendingUpdate` 弹出对应组件。
 * - 下游回调：将用户操作回传至 `ChatViewModel`（如 `exportSessionsToTempZip`、`acceptPendingIncomingAsImport`、`installPendingUpdate`）；
 *   Markdown 选项开关值来自 `ChatUiState.settings`，切换后经 `updateMarkdownExportOptions` 一并持久化两个开关并回写状态。
 *
 * UI线程、手势阻尼与重组性能约束：
 * - 所有 `ModalBottomSheet` 与 `AlertDialog` 子树均包裹 [NuwaProvideFontScale]，确保独立窗口字号严格遵循应用内字号设置。
 * - [SelectiveRoundsExportSheet] 的轮次列表挂载 [nuwaSheetTopDetent] 二段吸顶阻尼，避免多轮长列表滚回顶部时误触下拉关闭。
 * - 导出打包或 APK 下载进行中（`busyMode != null` 或 `downloading == true`）时锁定遮罩点击关闭按钮，防止中途销毁状态。
 * - Markdown 选项卡片仅在当前格式为 `.md` 时渲染，`.zip` 备份路径不显示、不受其影响。
 */

/**
 * 对话或历史归档导出方式选择半屏弹窗（支持系统分享、保存到本机 SAF 以及可选的含原件与压缩摘要私有完整备份）。
 * [markdownOptions] 为提升自设置层的受控 Markdown 导出选项，仅 `isMarkdown` 时显示并通过 [onMarkdownOptionsChange] 回传新值。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ExportActionSheet(
    title: String,
    subtitle: String,
    locale: AppLocale,
    busyMode: String?, // "share" | "save" | "backup" | null
    onShare: () -> Unit,
    onSave: () -> Unit,
    onDismiss: () -> Unit,
    onLocalBackup: (() -> Unit)? = null,
    supportsMarkdown: Boolean = false,
    markdownSubtitle: String? = null,
    onShareMarkdown: (() -> Unit)? = null,
    onSaveMarkdown: (() -> Unit)? = null,
    markdownOptions: MarkdownExportOptions = MarkdownExportOptions(),
    onMarkdownOptionsChange: ((MarkdownExportOptions) -> Unit)? = null,
) {
    val palette = LocalNuwaPalette.current
    val english = locale == AppLocale.EN_US
    var formatTab by remember { mutableStateOf("zip") } // "zip" | "md"
    val isMarkdown = supportsMarkdown && formatTab == "md"
    val activeSubtitle = if (isMarkdown) {
        markdownSubtitle ?: if (english) "Export conversation as a readable Markdown (.md) document"
        else "将对话导出为易阅读的 Markdown (.md) 文档"
    } else subtitle

    ModalBottomSheet(
        onDismissRequest = { if (busyMode == null) onDismiss() },
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.sheetBg,
    ) {
        NuwaProvideFontScale {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(horizontal = 20.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(title, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
            Text(activeSubtitle, fontSize = 13.sp, color = palette.labelSecondary, maxLines = 2)

            if (supportsMarkdown) {
                SegmentedCapsuleTabs(
                    tabs = if (english) {
                        listOf("zip" to "Backup (.zip)", "md" to "Markdown (.md)")
                    } else {
                        listOf("zip" to "Nuwa 备份 (.zip)", "md" to "Markdown 文档 (.md)")
                    },
                    selectedKey = formatTab,
                    onSelect = { if (busyMode == null) formatTab = it },
                )
            }
            if (isMarkdown) {
                MarkdownExportOptionsCard(
                    locale = locale,
                    options = markdownOptions,
                    enabled = busyMode == null,
                    onChange = { onMarkdownOptionsChange?.invoke(it) },
                )
            }

            ActionOptionCard(
                icon = Icons.Rounded.Share,
                title = L10n.t("exportOptionShare", locale),
                description = if (isMarkdown) {
                    if (english) "Share the .md document with another app" else "将 .md 文档发送给其他应用"
                } else L10n.t("exportOptionShareDesc", locale),
                busy = busyMode == "share",
                enabled = busyMode == null,
                onClick = { if (isMarkdown && onShareMarkdown != null) onShareMarkdown() else onShare() },
            )
            ActionOptionCard(
                icon = Icons.Rounded.CreateNewFolder,
                title = L10n.t("exportOptionSave", locale),
                description = if (isMarkdown) {
                    if (english) "Save the .md document to your device" else "将 .md 文档保存到本机文件夹"
                } else L10n.t("exportOptionSaveDesc", locale),
                busy = busyMode == "save",
                enabled = busyMode == null,
                onClick = { if (isMarkdown && onSaveMarkdown != null) onSaveMarkdown() else onSave() },
            )
            if (onLocalBackup != null && !isMarkdown) {
                ActionOptionCard(
                    icon = Icons.Rounded.CreateNewFolder,
                    title = if (english) "Save with documents and memories" else "另存为含文档和记忆的备份",
                    description = if (english) "Includes available originals, summaries and pinned memories. Keep this ZIP private."
                        else "包含本机可用的原件、摘要和固定记忆，请妥善保管。常规分享不含这些记忆。",
                    busy = busyMode == "backup",
                    enabled = busyMode == null,
                    onClick = onLocalBackup,
                )
            }

            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 44.dp)
                    .clip(RoundedCornerShape(12.dp))
                    .clickable(enabled = busyMode == null, onClick = onDismiss)
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(L10n.t("cancel", locale), fontSize = 15.sp, color = palette.labelSecondary, maxLines = 1)
            }
        }
        }
    }
}

/** 外部应用分享或打开传入文件时的意图分流半屏弹窗（自动识别归档候选包并高亮推荐“导入历史对话”或“添加到当前对话”）。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun IncomingFileActionSheet(
    request: IncomingFileRequest,
    locale: AppLocale,
    onAttachToChat: () -> Unit,
    onImportHistory: () -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val english = locale == AppLocale.EN_US
    val likelyImport = request.archiveCandidate
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.sheetBg,
    ) {
        NuwaProvideFontScale {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(horizontal = 20.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Box(
                    modifier = Modifier
                        .size(48.dp)
                        .clip(RoundedCornerShape(12.dp))
                        .background(palette.brand.copy(alpha = 0.14f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = if (request.fileName.endsWith(".zip", true)) Icons.Rounded.FolderZip else Icons.Rounded.Description,
                        contentDescription = null,
                        tint = palette.brandText,
                        modifier = Modifier.size(24.dp),
                    )
                }
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(request.fileName, fontSize = 15.5.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    val size = if (request.fileSize < 0) {
                        if (english) "Unknown size" else "大小未知"
                    } else AttachmentStore.formatFileSize(request.fileSize)
                    Text(size, fontSize = 12.5.sp, color = palette.labelSecondary)
                }
            }

            if (likelyImport) ActionOptionCard(
                icon = Icons.Rounded.History,
                title = if (english) "Import chat history" else "导入历史对话",
                description = if (english) "Read the file and merge local history" else "读取文件并增量合并到本机历史记录",
                emphasized = likelyImport,
                onClick = onImportHistory,
            )
            ActionOptionCard(
                icon = Icons.AutoMirrored.Rounded.Chat,
                title = if (english) "Add to current chat" else "添加到当前对话",
                description = if (english) "Add to draft. Files may be unpacked and uploaded to your selected provider immediately."
                else "添加到草稿，压缩包可能自动解包。附件可能立即上传至当前模型渠道。",
                emphasized = !likelyImport,
                onClick = onAttachToChat,
            )

            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 44.dp)
                    .clip(RoundedCornerShape(12.dp))
                    .clickable(onClick = onDismiss)
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(if (english) "Cancel" else "取消", fontSize = 15.sp, color = palette.labelSecondary, maxLines = 1)
            }
        }
        }
    }
}

/**
 * 自选对话轮次导出半屏弹窗：支持全选/清空、逐轮勾选并切换导出为 Markdown 文本（`.md`）或 Nuwa 备份包（`.zip`）。
 * 仅当前格式为 Markdown 时显示 [MarkdownExportOptionsCard] 两行开关，选项值取自设置并经 [onMarkdownOptionsChange] 即时持久化。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SelectiveRoundsExportSheet(
    rounds: List<ContextRound>,
    onShare: (List<ContextRound>, Boolean) -> Unit,
    onSave: (List<ContextRound>, Boolean) -> Unit,
    onDismiss: () -> Unit,
    locale: AppLocale = AppLocale.ZH_CN,
    markdownOptions: MarkdownExportOptions = MarkdownExportOptions(),
    onMarkdownOptionsChange: ((MarkdownExportOptions) -> Unit)? = null,
) {
    val palette = LocalNuwaPalette.current
    var formatTab by remember { mutableStateOf("md") } // "md" | "zip"
    var selectedIndices by remember(rounds.size) { mutableStateOf(rounds.indices.toSet()) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = palette.sheetBg,
    ) {
        NuwaProvideFontScale {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = "自选聊天内容导出（已选 ${selectedIndices.size}/${rounds.size} 轮）",
                    fontSize = 16.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                Box(modifier = Modifier.size(32.dp).nuwaPillSurface(palette).clickable(onClick = onDismiss), contentAlignment = Alignment.Center) {
                    Icon(Icons.Rounded.Close, contentDescription = "关闭", tint = palette.labelSecondary, modifier = Modifier.size(16.dp))
                }
            }

            SegmentedCapsuleTabs(
                tabs = listOf("md" to "Markdown 文本 (.md)", "zip" to "Nuwa 备份包 (.zip)"),
                selectedKey = formatTab,
                onSelect = { formatTab = it },
            )
            if (formatTab == "md") {
                MarkdownExportOptionsCard(
                    locale = locale,
                    options = markdownOptions,
                    enabled = true,
                    onChange = { onMarkdownOptionsChange?.invoke(it) },
                )
            }

            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("全选", fontSize = 13.sp, color = palette.brandText, modifier = Modifier.clickable { selectedIndices = rounds.indices.toSet() })
                Text("清空", fontSize = 13.sp, color = palette.labelSecondary, modifier = Modifier.clickable { selectedIndices = emptySet() })
            }

            LazyColumn(
                modifier = Modifier
                    .heightIn(max = 360.dp)
                    .nuwaSheetTopDetent(),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                itemsIndexed(rounds) { idx, r ->
                    val checked = idx in selectedIndices
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(12.dp))
                            .background(palette.cardBg)
                            .clickable {
                                selectedIndices = if (checked) selectedIndices - idx else selectedIndices + idx
                            }
                            .padding(12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Icon(
                            imageVector = if (checked) Icons.Rounded.CheckCircle else Icons.Rounded.RadioButtonUnchecked,
                            contentDescription = null,
                            tint = if (checked) palette.brand else palette.labelTertiary,
                            modifier = Modifier.size(20.dp),
                        )
                        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text("第 ${idx + 1} 轮 · ${r.question.content.trim().take(36)}", fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(r.reply.fullTextContent.trim().take(60), fontSize = 12.sp, color = palette.labelSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                    }
                }
            }

            val picked = remember(selectedIndices, rounds) {
                selectedIndices.sorted().mapNotNull { rounds.getOrNull(it) }
            }
            val asMd = formatTab == "md"
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 44.dp)
                        .clip(CircleShape)
                        .background(if (picked.isNotEmpty()) palette.brand else palette.brand.copy(alpha = 0.4f))
                        .clickable(enabled = picked.isNotEmpty()) { onShare(picked, asMd) }
                        .padding(horizontal = 10.dp, vertical = 10.dp),
                    contentAlignment = Alignment.Center,
                ) { Text("发送到其他软件", fontSize = 14.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis) }

                Box(
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 44.dp)
                        .nuwaPillSurface(palette)
                        .clickable(enabled = picked.isNotEmpty()) { onSave(picked, asMd) }
                        .padding(horizontal = 10.dp, vertical = 10.dp),
                    contentAlignment = Alignment.Center,
                ) { Text("保存到本机", fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis) }
            }
        }
        }
    }
}

/** 应用版本更新提示与 APK 下载进度模态对话框（下载期间禁用外部点击与取消关闭）。 */
@Composable
fun AppUpdateDialog(
    info: AppUpdateInfo,
    downloading: Boolean,
    progress: Float,
    onInstall: () -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    AlertDialog(
        onDismissRequest = { if (!downloading) onDismiss() },
        title = { NuwaProvideFontScale { Text("发现新版本 v${info.latestVersion}") } },
        text = {
            NuwaProvideFontScale {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("当前版本 v${info.currentVersion}", fontSize = 12.5.sp, color = palette.labelTertiary)
                if (info.notes.isNotBlank()) {
                    Text(info.notes, fontSize = 13.5.sp, lineHeight = 20.sp, color = palette.labelPrimary)
                }
                if (downloading) {
                    LinearProgressIndicator(
                        progress = { progress },
                        modifier = Modifier.fillMaxWidth().clip(CircleShape),
                        color = palette.brand,
                    )
                    Text("正在下载安装包 ${(progress * 100).toInt()}%...", fontSize = 12.sp, color = palette.labelSecondary)
                }
            }
            }
        },
        confirmButton = {
            NuwaProvideFontScale {
            TextButton(enabled = !downloading, onClick = onInstall) {
                Text(if (downloading) "下载中..." else "立即更新")
            }
            }
        },
        dismissButton = {
            NuwaProvideFontScale {
            TextButton(enabled = !downloading, onClick = onDismiss) { Text("稍后再说") }
            }
        },
    )
}

@Composable
private fun ActionOptionCard(
    icon: ImageVector,
    title: String,
    description: String,
    busy: Boolean = false,
    enabled: Boolean = true,
    emphasized: Boolean = false,
    onClick: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(16.dp))
            .background(palette.cardBg)
            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
            .clickable(enabled = enabled, onClick = onClick)
            .padding(horizontal = 14.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Box(
            modifier = Modifier
                .size(38.dp)
                .clip(RoundedCornerShape(11.dp))
                .background(if (emphasized) palette.brand else palette.brand.copy(alpha = 0.14f)),
            contentAlignment = Alignment.Center,
        ) {
            if (busy) {
                CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp, color = if (emphasized) Color.White else palette.brand)
            } else {
                Icon(icon, contentDescription = null, tint = if (emphasized) Color.White else palette.brandText, modifier = Modifier.size(20.dp))
            }
        }
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(title, fontSize = 15.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
            Text(description, fontSize = 12.5.sp, color = palette.labelSecondary)
        }
        Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight, contentDescription = null, tint = palette.labelTertiary, modifier = Modifier.size(18.dp))
    }
}

/**
 * Markdown 导出选项卡片：「包含深度思考」「包含消息时间」两行品牌色开关，文案经 [L10n] 中英双语。
 * [options] 为受控值（来源于设置持久化层），每次切换通过 [onChange] 回传整份新选项，不在本地缓存状态；
 * [enabled] 为 `false`（导出进行中）时整卡禁用，避免中途改变正在生成的文档选项。
 */
@Composable
private fun MarkdownExportOptionsCard(
    locale: AppLocale,
    options: MarkdownExportOptions,
    enabled: Boolean,
    onChange: (MarkdownExportOptions) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(16.dp))
            .background(palette.cardBg)
            .border(0.75.dp, palette.controlBorder, RoundedCornerShape(16.dp))
            .padding(horizontal = 14.dp, vertical = 4.dp),
    ) {
        MarkdownExportOptionSwitchRow(
            label = L10n.t("exportMarkdownIncludeThinking", locale),
            checked = options.includeThinking,
            enabled = enabled,
            onCheckedChange = { onChange(options.copy(includeThinking = it)) },
        )
        MarkdownExportOptionSwitchRow(
            label = L10n.t("exportMarkdownIncludeTimestamps", locale),
            checked = options.includeTimestamps,
            enabled = enabled,
            onCheckedChange = { onChange(options.copy(includeTimestamps = it)) },
        )
    }
}

/** 单行「标签 + 品牌 Switch」选项行；整行可点击切换，排版沿用导出面板卡片的 12dp 横向间距与 15sp 字号。 */
@Composable
private fun MarkdownExportOptionSwitchRow(
    label: String,
    checked: Boolean,
    enabled: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) {
    val palette = LocalNuwaPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .clickable(enabled = enabled) { onCheckedChange(!checked) }
            .padding(horizontal = 2.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(label, fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary, modifier = Modifier.weight(1f))
        Switch(
            checked = checked,
            onCheckedChange = onCheckedChange,
            enabled = enabled,
            colors = SwitchDefaults.colors(checkedThumbColor = Color.White, checkedTrackColor = palette.brand),
        )
    }
}
