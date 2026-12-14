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
import com.rankchord.nuwa.nativeapp.ui.screens.SegmentedCapsuleTabs
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaPillSurface
import com.rankchord.nuwa.nativeapp.ui.theme.nuwaSheetTopDetent

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ExportActionSheet(
    title: String,
    subtitle: String,
    locale: AppLocale,
    busyMode: String?, // "share" | "save" | null
    onShare: () -> Unit,
    onSave: () -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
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
            Text(subtitle, fontSize = 13.sp, color = palette.labelSecondary, maxLines = 2)

            ActionOptionCard(
                icon = Icons.Rounded.Share,
                title = L10n.t("exportOptionShare", locale),
                description = L10n.t("exportOptionShareDesc", locale),
                busy = busyMode == "share",
                enabled = busyMode == null,
                onClick = onShare,
            )
            ActionOptionCard(
                icon = Icons.Rounded.CreateNewFolder,
                title = L10n.t("exportOptionSave", locale),
                description = L10n.t("exportOptionSaveDesc", locale),
                busy = busyMode == "save",
                enabled = busyMode == null,
                onClick = onSave,
            )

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

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun IncomingFileActionSheet(
    request: IncomingFileRequest,
    onAttachToChat: () -> Unit,
    onImportHistory: () -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val likelyImport = request.detectedBackupSessions != null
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
                    val detail = when {
                        request.detectedBackupSessions != null -> "检测到 Nuwa / DeepSeek 对话备份（${request.detectedBackupSessions} 个会话）"
                        request.detectedZipEntryCount != null -> "压缩包（含 ${request.detectedZipEntryCount} 个文件）"
                        else -> AttachmentStore.formatFileSize(request.fileSize)
                    }
                    Text("${AttachmentStore.formatFileSize(request.fileSize)} · $detail", fontSize = 12.5.sp, color = palette.labelSecondary)
                }
            }

            ActionOptionCard(
                icon = Icons.Rounded.History,
                title = "导入历史对话",
                description = "增量合并到 Nuwa 历史记录，不覆盖现有本地对话",
                emphasized = likelyImport,
                onClick = onImportHistory,
            )
            ActionOptionCard(
                icon = Icons.AutoMirrored.Rounded.Chat,
                title = "添加到当前对话",
                description = "作为附件（或自动解包文档）发送到当前对话输入框",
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
                Text("取消", fontSize = 15.sp, color = palette.labelSecondary, maxLines = 1)
            }
        }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SelectiveRoundsExportSheet(
    rounds: List<ContextRound>,
    onShare: (List<ContextRound>, Boolean) -> Unit,
    onSave: (List<ContextRound>, Boolean) -> Unit,
    onDismiss: () -> Unit,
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
