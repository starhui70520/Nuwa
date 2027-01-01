package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.IntSize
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
    val draft = remember(target) { TextFieldState(initial, TextRange.Zero) }
    val text = draft.text.toString()
    var failed by remember(text) { mutableStateOf(false) }
    val valid = ReplyEdit.validText(text)
    val title = if (english) "Edit reply" else "编辑回复"
    val restoring = original != null && text == original

    ReplyEditorFrame(onDismiss) {
        val config = LocalConfiguration.current
        val shortLandscape = config.screenWidthDp > config.screenHeightDp && config.screenHeightDp < 500
        var focused by remember { mutableStateOf(false) }
        val scroll = rememberScrollState()
        // Keep a focused phone editor in one layout even when the IME briefly disappears
        // during rotation. The measured height also covers split screen and large keyboards.
        val compact = maxHeight < 500.dp
        val minimal = maxHeight < 248.dp || (shortLandscape && focused)
        val noticeMaxHeight = (maxHeight - 200.dp).coerceAtLeast(48.dp)
        val sideActions = minimal && maxWidth >= (if (original == null) 360.dp else 440.dp)
        val actions: @Composable () -> Unit = {
            Row(if (sideActions) Modifier else Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                if (original != null) TextButton(onClick = {
                    // Restoring only fills the field. Saving confirms the change.
                    draft.setTextAndPlaceCursorAtEnd(if (restoring) initial else original)
                }) {
                    Text(when {
                        restoring -> if (english) "Undo restore" else "撤销恢复"
                        else -> if (english) "Restore original" else "恢复原文"
                    }, maxLines = 1)
                }
                if (!sideActions) Spacer(Modifier.weight(1f))
                TextButton(onClick = onDismiss) { Text(if (english) "Cancel" else "取消") }
                TextButton(
                    enabled = valid && text != initial,
                    onClick = {
                        if (viewModel.saveReplyEdit(target, if (restoring) null else text)) onDismiss() else failed = true
                    },
                ) { Text(if (english) "Save" else "保存") }
            }
        }

        Surface(
            modifier = Modifier.padding(vertical = if (minimal) 0.dp else 12.dp)
                .widthIn(max = if (sideActions) 760.dp else 540.dp).fillMaxWidth(),
            shape = RoundedCornerShape(20.dp),
            color = palette.cardBg,
        ) {
            Column(
                Modifier.padding(
                    horizontal = if (minimal) 12.dp else 18.dp,
                    vertical = if (minimal) 0.dp else 8.dp,
                )
            ) {
                // Keep the same focused field mounted when the IME appears. In landscape
                // the available height can be smaller than a field and an action bar combined.
                Row(Modifier.weight(1f, fill = false), verticalAlignment = Alignment.CenterVertically) {
                    Column(
                        Modifier.weight(1f).padding(vertical = if (compact) 4.dp else 10.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        if (!minimal) {
                            // Let long notices scroll independently and reserve room for the
                            // input and buttons, including when rotating back to portrait.
                            Column(
                                Modifier.heightIn(max = noticeMaxHeight).verticalScroll(scroll),
                                verticalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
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
                        }
                        ReplyDraftField(
                            draft, compact, minimal, !valid, if (english) "Reply text" else "回复正文",
                            modifier = Modifier.fillMaxWidth().weight(1f, fill = false)
                                .onFocusChanged { focused = it.isFocused },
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
                    if (sideActions) actions()
                }
                if (!sideActions) actions()
            }
        }
    }
}

// A wrap-content window can subtract the previous dialog bounds from the IME insets.
// Keep the window full sized and constrain only the card to the actual safe area.
@Composable
private fun ReplyEditorFrame(onDismiss: () -> Unit, content: @Composable BoxWithConstraintsScope.() -> Unit) {
    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        NuwaProvideFontScale {
            Box(Modifier.fillMaxSize()) {
                Box(Modifier.matchParentSize().pointerInput(onDismiss) { detectTapGestures { onDismiss() } })
                BoxWithConstraints(
                    Modifier.fillMaxSize().safeDrawingPadding().padding(horizontal = 16.dp),
                    contentAlignment = Alignment.Center,
                    content = content,
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ReplyDraftField(
    draft: TextFieldState,
    compact: Boolean,
    minimal: Boolean,
    error: Boolean,
    label: String,
    modifier: Modifier = Modifier,
) {
    val palette = LocalNuwaPalette.current
    val interactions = remember { MutableInteractionSource() }
    val colors = OutlinedTextFieldDefaults.colors()
    val scroll = rememberScrollState()
    var viewport by remember { mutableStateOf(IntSize.Zero) }
    var layout by remember { mutableStateOf<TextLayoutResult?>(null) }

    // A smaller viewport can hide an unchanged caret. Reveal only the selected line
    // on resize, leaving ordinary manual scrolling and IME composition alone.
    LaunchedEffect(viewport) {
        val result = layout ?: return@LaunchedEffect
        if (viewport.height == 0 || result.layoutInput.text.text != draft.text.toString()) return@LaunchedEffect
        val cursor = result.getCursorRect(draft.selection.end)
        val offset = scroll.value
        when {
            cursor.top < offset -> scroll.scrollTo(cursor.top.toInt())
            cursor.bottom > offset + viewport.height ->
                scroll.scrollTo(kotlin.math.ceil(cursor.bottom).toInt() - viewport.height)
        }
    }
    val style = MaterialTheme.typography.bodyLarge
    BasicTextField(
        state = draft,
        modifier = modifier.padding(top = if (minimal) 0.dp else 8.dp),
        interactionSource = interactions,
        textStyle = style.copy(color = palette.labelPrimary, lineHeight = if (minimal) 20.sp else style.lineHeight),
        cursorBrush = SolidColor(if (error) palette.error else palette.brandText),
        lineLimits = TextFieldLineLimits.MultiLine(
            minHeightInLines = if (minimal) 1 else if (compact) 2 else 4,
            maxHeightInLines = if (compact) 5 else 12,
        ),
        scrollState = scroll,
        onTextLayout = { result -> layout = result() },
        decorator = { field ->
            OutlinedTextFieldDefaults.DecorationBox(
                value = draft.text.toString(),
                innerTextField = { Box(Modifier.fillMaxWidth().onSizeChanged { viewport = it }) { field() } },
                enabled = true,
                singleLine = false,
                visualTransformation = VisualTransformation.None,
                interactionSource = interactions,
                isError = error,
                label = if (minimal) null else { { Text(label) } },
                contentPadding = if (minimal) PaddingValues(horizontal = 12.dp, vertical = 6.dp)
                    else OutlinedTextFieldDefaults.contentPadding(),
                colors = colors,
                container = {
                    OutlinedTextFieldDefaults.Container(
                        enabled = true, isError = error, interactionSource = interactions,
                        colors = colors, shape = RoundedCornerShape(12.dp),
                    )
                },
            )
        },
    )
}
