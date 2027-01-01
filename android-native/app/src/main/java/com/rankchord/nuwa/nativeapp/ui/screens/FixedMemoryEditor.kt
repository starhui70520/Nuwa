package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.FixedMemory
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.ui.components.MessageSelection
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel

internal data class FixedMemoryDraft(
    val saved: FixedMemory? = null,
    val messageId: String? = null,
    val spanId: String? = null,
    val source: String = "",
    val excerpt: String? = null,
)

internal fun List<FixedMemory>.forSummary(id: String) = firstOrNull {
    !it.isDeleted && it.kind == FixedMemory.SUMMARY && it.sourceSpanId == id
}

internal fun fixedMemoryLabel(english: Boolean, saved: Boolean): String = when {
    saved -> if (english) "Edit memory" else "编辑固定记忆"
    english -> "Always remember"
    else -> "必须记住"
}

/** The selection document contains only visible message text, including the pressed character bubble. */
@Composable
internal fun FixedMemorySelectionAction(
    row: ChatListRow?, selection: MessageSelection, memories: List<FixedMemory>,
    locale: AppLocale, onEdit: (FixedMemoryDraft) -> Unit,
) {
    val message = when (row) {
        is ChatListRow.User -> row.message
        is ChatListRow.AssistantFooter -> row.message
        is ChatListRow.CharacterBubble -> row.message
        else -> return
    }
    if (message.isStreaming || message.status == ReplyStatus.ERROR ||
        (message.role != "user" && message.role != "assistant")) return
    val saved = memories.firstOrNull {
        !it.isDeleted && it.kind == FixedMemory.MESSAGE && message.id in it.sourceMessageIds
    }
    Text(
        fixedMemoryLabel(locale == AppLocale.EN_US, saved != null),
        color = LocalNuwaPalette.current.brandText, fontSize = 14.sp, maxLines = 1,
        fontWeight = FontWeight.Medium,
        modifier = Modifier.clickable(role = Role.Button) {
            val active = selection.active ?: return@clickable
            val doc = active.document
            if (doc.key != (if (row is ChatListRow.AssistantFooter) "a_" + message.id else row.key)) return@clickable
            // A long press initially selects one word. Offer that range separately from the full message.
            val draft = if (saved != null) FixedMemoryDraft(saved) else FixedMemoryDraft(
                messageId = message.id,
                source = doc.copy(TextRange(0, doc.text.length)).trim(),
                excerpt = if (active.all) null else doc.copy(active.range).trim().takeIf { it.isNotBlank() },
            )
            selection.dismiss()
            onEdit(draft)
        }.padding(horizontal = 12.dp, vertical = 12.dp),
    )
}

// Bound the editor layout even when the source is a very large multi-block reply.
private fun String.prefill(): String {
    if (length <= FixedMemory.MAX_TEXT) return this
    val end = FixedMemory.MAX_TEXT
    return take(if (this[end - 1].isHighSurrogate()) end - 1 else end)
}

@Composable
internal fun FixedMemoryEditor(
    target: FixedMemoryDraft, sessionId: String, memories: List<FixedMemory>,
    viewModel: ChatViewModel, locale: AppLocale, onDismiss: () -> Unit,
) {
    val english = locale == AppLocale.EN_US
    val palette = LocalNuwaPalette.current
    val item = target.saved
    var excerptOnly by remember(target) { mutableStateOf(false) }
    val original = item?.text ?: if (excerptOnly) target.excerpt.orEmpty() else target.source
    val initial = remember(original) { original.prefill() }
    var draft by remember(target, excerptOnly) { mutableStateOf(initial) }
    val value = draft.trim()
    val used = memories.sumOf { if (it.id != item?.id && it.enabled) it.text.length else 0 }
    val available = if (item?.enabled == false) FixedMemory.MAX_TEXT
        else (FixedMemory.MAX_TOTAL - used).coerceIn(0, FixedMemory.MAX_TEXT)
    val full = item == null && memories.count { !it.isDeleted } >= FixedMemory.MAX_ITEMS
    val stale = item != null && memories.none { it == item }
    var failed by remember(target, draft) { mutableStateOf(false) }
    var deleting by remember(target) { mutableStateOf(false) }
    val error = when {
        stale -> if (english) "This memory changed. Reopen it to review the latest version."
            else "这条记忆已变动，请重新打开查看。"
        full -> if (english) "The chat has ${FixedMemory.MAX_ITEMS} memories. Delete one to add another."
            else "已有 ${FixedMemory.MAX_ITEMS} 条固定记忆，请先删除一条。"
        available == 0 -> if (english) "Disable another memory to free up space." else "启用的记忆已满，请先停用其他条目。"
        value.length > available -> if (english) "Shorten this memory to $available characters."
            else "请将这条记忆精简到 $available 字以内。"
        failed -> if (english) "Couldn’t save. Your draft is still here." else "暂时无法保存，已保留本次修改。"
        else -> null
    }
    val title = when {
        item != null -> fixedMemoryLabel(english, true)
        target.spanId != null || target.messageId != null -> fixedMemoryLabel(english, false)
        english -> "Add pinned memory"
        else -> "添加固定记忆"
    }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        NuwaProvideFontScale {
            val compact = LocalConfiguration.current.screenHeightDp < 500
            val ime = WindowInsets.ime.getBottom(LocalDensity.current) > 0
            Column(
                Modifier.imePadding().padding(horizontal = 16.dp, vertical = if (ime) 0.dp else 12.dp)
                    .widthIn(max = 480.dp).fillMaxWidth()
                    .clip(RoundedCornerShape(20.dp)).background(palette.cardBg)
                    .padding(horizontal = 18.dp, vertical = if (ime) 0.dp else 8.dp),
            ) {
                Column(
                    Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())
                        .padding(vertical = if (compact) 4.dp else 10.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(title, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                    SessionNote(when {
                        item?.enabled == false -> if (english) "Off. Saving edits keeps this memory off."
                            else "这条记忆已停用，保存修改后仍会保持停用。"
                        english -> "Sent to the model in this chat, even after summarization. The original stays unchanged."
                        else -> "仅在本会话中随消息发送给模型，整理记忆后依然保留。原文不会改变。"
                    })
                    if (original.length > FixedMemory.MAX_TEXT) {
                        SessionNote(if (english) "Only the first ${initial.length} characters are filled in. Review before saving."
                            else "原文较长，只填入了前 ${initial.length} 字，请核对后保存。")
                    }
                    OutlinedTextField(
                        value = draft, onValueChange = { draft = it }, modifier = Modifier.fillMaxWidth(),
                        shape = RoundedCornerShape(12.dp), minLines = if (compact) 2 else 4,
                        maxLines = if (compact) 4 else 9, isError = error != null,
                        label = { Text(if (english) "What to remember" else "记忆内容") },
                    )
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        if (target.excerpt != null && item == null && draft == initial) {
                            TextButton(onClick = { excerptOnly = !excerptOnly }) {
                                Text(when {
                                    excerptOnly -> if (english) "Use whole message" else "使用整条消息"
                                    english -> "Use selection"
                                    else -> "只用选区"
                                })
                            }
                        }
                        Spacer(Modifier.weight(1f))
                        Text("${value.length} / $available", fontSize = 12.sp,
                            color = if (error != null) palette.error else palette.labelSecondary)
                    }
                    if (error != null) Text(error, color = palette.error, fontSize = 13.sp, lineHeight = 18.sp)
                }
                // Actions remain reachable with the landscape keyboard open.
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    if (item != null) {
                        IconButton(enabled = !stale, onClick = { deleting = true }) {
                            Icon(Icons.Rounded.DeleteOutline, if (english) "Delete memory" else "删除固定记忆",
                                tint = palette.error)
                        }
                    }
                    Spacer(Modifier.weight(1f))
                    TextButton(onClick = onDismiss) { Text(L10n.t("cancel", locale)) }
                    TextButton(
                        enabled = !stale && !full && value.isNotEmpty() && value.length <= available && value != item?.text,
                        onClick = {
                            if (viewModel.saveFixedMemory(sessionId, value, memoryId = item?.id,
                                    messageId = target.messageId.takeIf { item == null },
                                    spanId = target.spanId.takeIf { item == null })) {
                                onDismiss()
                            } else failed = true
                        },
                    ) { Text(L10n.t("compactMemorySave", locale)) }
                }
            }
        }
    }
    if (deleting && item != null && !stale) {
        AlertDialog(
            onDismissRequest = { deleting = false },
            title = { Text(if (english) "Delete pinned memory?" else "删除这条固定记忆？") },
            text = { Text(if (english) "This removes the memory from this chat. Original messages and attachments are kept."
                else "这条记忆将从当前会话移除，原消息和附件会保留。", Modifier.verticalScroll(rememberScrollState())) },
            confirmButton = {
                TextButton(onClick = {
                    viewModel.removeFixedMemory(sessionId, item.id)
                    onDismiss()
                }) { Text(if (english) "Delete" else "删除", color = palette.error) }
            },
            dismissButton = { TextButton(onClick = { deleting = false }) { Text(L10n.t("cancel", locale)) } },
        )
    }
}
