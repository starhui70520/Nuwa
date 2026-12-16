package com.rankchord.nuwa.nativeapp.ui.screens

import android.text.format.Formatter
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.service.MemoryAttachments
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.CancellationException

@Composable
internal fun MemoryAttachmentList(
    session: ChatSession, viewModel: ChatViewModel, english: Boolean, editingEnabled: Boolean,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
    var expanded by remember(session.id) { mutableStateOf(false) }
    var limit by remember(session.id) { mutableIntStateOf(12) }
    TextButton(onClick = { expanded = !expanded }) {
        Text(if (english) {
            if (expanded) "Hide memory attachments" else "Manage memory attachments"
        } else {
            if (expanded) "收起记忆附件" else "管理记忆附件"
        })
    }
    if (!expanded) return
    val result by produceState<Result<List<MemoryAttachments.Option>>?>(null, session) {
        value = try {
            Result.success(viewModel.memoryAttachmentOptions(session))
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Result.failure(e)
        }
    }
    val entries = result?.getOrNull()
    val note = when {
        result == null -> if (english) "Loading attachments…" else "正在读取附件…"
        entries == null -> if (english) "Could not load attachments." else "附件读取失败，请重新展开后重试。"
        entries.isEmpty() -> if (english) "These summaries have no attachments." else "已压缩的轮次暂无附件。"
        english -> "The request can include up to four documents and six images. Actual delivery depends on the provider. Excluding a file leaves the original conversation and existing summary text intact."
        else -> "最多选入 4 份文档和 6 张图片，实际发送受渠道限制。停用只影响随记忆带入的附件，原消息和已有摘要文字保留。"
    }
    Text(note, fontSize = 12.sp, color = palette.labelSecondary)
    if (entries == null) return
    for (entry in entries.take(limit)) {
        val status = when {
            entry.excluded -> if (english) "Excluded" else "已停用"
            entry.selected -> if (english) "Selected" else "已选入"
            else -> if (english) "Not selected" else "未选入"
        }
        val source = if (english) "Round ${entry.round}" else "第 ${entry.round} 轮"
        val size = entry.bytes?.let { Formatter.formatShortFileSize(context, it) }
            ?: if (english) "Size unknown" else "大小未知"
        Row(
            Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Column(Modifier.weight(1f)) {
                Text(entry.name, maxLines = 2, overflow = TextOverflow.Ellipsis,
                    fontSize = 14.sp, color = palette.labelPrimary)
                Text("$source · $size · $status", fontSize = 12.sp, color = palette.labelSecondary)
            }
            TextButton(
                onClick = { viewModel.setMemoryAttachmentExcluded(session.id, entry.key, !entry.excluded) },
                enabled = editingEnabled,
            ) {
                Text(if (entry.excluded) {
                    if (english) "Allow" else "恢复候选"
                } else {
                    if (english) "Exclude" else "停用"
                })
            }
        }
    }
    if (entries.size > limit) TextButton(onClick = { limit += 12 }) {
        Text(if (english) "Show more" else "显示更多")
    }
}
