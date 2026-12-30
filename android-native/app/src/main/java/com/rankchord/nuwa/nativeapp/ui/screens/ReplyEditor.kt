package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ReplyEdit
import com.rankchord.nuwa.nativeapp.service.ReplyEdits
import com.rankchord.nuwa.nativeapp.ui.components.MessageSelection
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel

@Composable
internal fun ReplyEditSelectionAction(
    row: ChatListRow?, selection: MessageSelection, locale: AppLocale, onEdit: (ChatMessage) -> Unit,
    allowed: (String) -> Boolean,
) {
    val message = when (row) {
        is ChatListRow.AssistantFooter -> row.message.takeUnless { row.presentation.refused }
        is ChatListRow.CharacterBubble -> row.message.takeUnless { row.presentation.refused }
        else -> null
    } ?: return
    if (!allowed(message.id) || !ReplyEdits.eligible(message)) return
    Text(
        if (locale == AppLocale.EN_US) "Edit reply" else "编辑回复",
        fontSize = 14.sp, maxLines = 1, fontWeight = FontWeight.Medium,
        color = LocalNuwaPalette.current.brandText,
        modifier = Modifier.clickable(role = Role.Button) {
            val key = if (row is ChatListRow.AssistantFooter) "a_" + message.id else row?.key ?: return@clickable
            if (selection.active?.document?.key != key) return@clickable
            selection.dismiss()
            onEdit(message)
        }.padding(12.dp),
    )
}

@Composable
internal fun ReplyEditMark(
    message: ChatMessage, locale: AppLocale, onEdit: (ChatMessage) -> Unit, modifier: Modifier = Modifier,
) {
    Text(
        if (locale == AppLocale.EN_US) "Edited" else "已编辑",
        fontSize = 12.sp, lineHeight = 16.sp, color = LocalNuwaPalette.current.labelSecondary,
        modifier = modifier.clip(RoundedCornerShape(6.dp)).clickable(role = Role.Button) { onEdit(message) }
            .padding(horizontal = 3.dp, vertical = 3.dp),
    )
}

@Composable
internal fun ReplyEditor(
    target: ReplyEdits.Draft, locale: AppLocale, character: Boolean, viewModel: ChatViewModel, onDismiss: () -> Unit,
) {
    val english = locale == AppLocale.EN_US
    val palette = LocalNuwaPalette.current
    val initial = remember(target) { target.message.fullTextContent }
    val original = target.message.replyEdit?.original
    var text by remember(target) { mutableStateOf(initial) }
    var failed by remember(text) { mutableStateOf(false) }
    val valid = ReplyEdit.validText(text)
    val title = if (english) "Edit reply" else "编辑回复"
    val restoring = original != null && text == original

    // Restoring only fills the field. Saving confirms it, so a stray tap never changes a reply.
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        NuwaProvideFontScale {
            val compact = LocalConfiguration.current.screenHeightDp < 500
            val keyboard = WindowInsets.ime.getBottom(LocalDensity.current) > 0
            val compactTyping = compact && keyboard
            val scroll = rememberScrollState()
            val actions: @Composable () -> Unit = {
                Row(if (compactTyping) Modifier else Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    if (original != null) TextButton(onClick = { text = if (restoring) initial else original }) {
                        Text(when {
                            restoring -> if (english) "Undo restore" else "撤销恢复"
                            else -> if (english) "Restore original" else "恢复原文"
                        }, maxLines = 1)
                    }
                    if (!compactTyping) Spacer(Modifier.weight(1f))
                    TextButton(onClick = onDismiss) { Text(if (english) "Cancel" else "取消") }
                    TextButton(
                        enabled = valid && text != initial,
                        onClick = {
                            if (viewModel.saveReplyEdit(target, if (restoring) null else text)) onDismiss() else failed = true
                        },
                    ) { Text(if (english) "Save" else "保存") }
                }
            }
            Column(
                Modifier.safeDrawingPadding().padding(horizontal = 16.dp, vertical = if (keyboard) 0.dp else 12.dp)
                    .widthIn(max = if (compactTyping) 760.dp else 540.dp).fillMaxWidth()
                    .clip(RoundedCornerShape(20.dp)).background(palette.cardBg)
                    .padding(horizontal = 18.dp, vertical = if (keyboard) 0.dp else 8.dp),
            ) {
                // Keep the same focused field mounted when the IME appears. In landscape
                // the available height can be smaller than a field and an action bar combined.
                Row(Modifier.weight(1f, fill = false), verticalAlignment = Alignment.CenterVertically) {
                    Column(
                        Modifier.weight(1f)
                            .then(if (compactTyping) Modifier else Modifier.verticalScroll(scroll))
                            .padding(vertical = if (compact) 4.dp else 10.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        if (!compactTyping) {
                            Text(title, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                            SessionNote(when {
                                character && english -> "Edit the entire reply, including all its bubbles. Later messages stay as written."
                                character -> "修改这条回复的全部气泡，后续消息保持原样。"
                                english -> "Future turns use this text. Later replies stay as written."
                                else -> "后续对话会使用修改后的文字，已有消息保持原样。"
                            })
                            if (target.shared) SessionNote(if (english) "All branches sharing this reply will change."
                                else "所有共用这条回复的分支都会更新。")
                            if (target.hasPinnedCopy) SessionNote(if (english) "Review pinned memories separately. They keep their own text."
                                else "相关固定记忆仍保留原内容，可在会话设置中核对。")
                            if (target.disabledSummaries.isNotEmpty()) SessionNote(if (english)
                                "Saving removes restored summaries containing the old text." else "保存时会移除包含旧内容的已还原摘要。")
                        }
                        OutlinedTextField(
                            value = text, onValueChange = { text = it }, modifier = Modifier.fillMaxWidth(),
                            shape = RoundedCornerShape(12.dp), minLines = if (compactTyping) 1 else if (compact) 2 else 4,
                            maxLines = if (compactTyping) 3 else if (compact) 5 else 12, isError = !valid,
                            label = if (compactTyping) null else { { Text(if (english) "Reply text" else "回复正文") } },
                        )
                        if (!valid || failed) Text(
                            when {
                                failed -> if (english) "Couldn’t save. Your draft is still here." else "暂时无法保存，已保留本次修改。"
                                text.length > ReplyEdit.LIMIT -> if (english) "Limit: ${ReplyEdit.LIMIT} characters."
                                    else "请精简到 ${ReplyEdit.LIMIT} 字以内。"
                                else -> if (english) "Enter valid text." else "请输入有效的回复正文。"
                            }, fontSize = 13.sp, color = palette.error,
                        )
                    }
                    if (compactTyping) actions()
                }
                if (!compactTyping) actions()
            }
        }
    }
}
