package com.rankchord.nuwa.nativeapp.ui.screens

import android.text.format.Formatter
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AttachFile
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

/**
 * 模块职责：已压缩历史轮次中随记忆摘要携带的文档/图片附件候选管理列表（Carried Memory Attachments Manager）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`ContextMemorySheet` 展开当前会话的记忆管理面板时挂载本组件。
 * - 下游依赖：折叠态零 I/O 开销；展开后通过 `produceState` 异步调用 `ChatViewModel.memoryAttachmentOptions` 解析附件体积与入选状态，
 *   点击“停用 / 恢复候选”调用 `ChatViewModel.setMemoryAttachmentExcluded` 持久化排除标记。
 *
 * UI线程与业务核心约束：
 * - 默认分页展示前 12 项（点击“显示更多”按 12 项递增），防止含数百个历史附件的超长对话一次性撑大弹窗布局树。
 * - 停用某个记忆附件仅阻止其在后续压缩上下文投影中被自动带入请求（上限 4 份文档 + 6 张图片），绝不删除原始历史消息或已生成的摘要文本。
 */
@Composable
internal fun MemoryAttachmentList(
    session: ChatSession, viewModel: ChatViewModel, english: Boolean, editingEnabled: Boolean,
) {
    var expanded by remember(session.id) { mutableStateOf(false) }
    var limit by remember(session.id) { mutableIntStateOf(12) }
    SessionDisclosure(Icons.Rounded.AttachFile, if (english) "Memory attachments" else "记忆附件",
        expanded, english) { expanded = !expanded }
    SessionExpansion(expanded) {
        Column(Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, bottom = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            AttachmentOptions(session, viewModel, english, editingEnabled, limit) { limit += 12 }
        }
    }
}

@Composable
private fun AttachmentOptions(
    session: ChatSession, viewModel: ChatViewModel, english: Boolean, editingEnabled: Boolean,
    limit: Int, onMore: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val context = LocalContext.current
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
    if (entries.size > limit) TextButton(onClick = onMore) {
        Text(if (english) "Show more" else "显示更多")
    }
}
