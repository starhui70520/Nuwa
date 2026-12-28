package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.PhotoLibrary
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material.icons.rounded.Photo
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.rankchord.nuwa.nativeapp.i18n.L10n
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ImageMemoryRow
import com.rankchord.nuwa.nativeapp.model.ImageVisibility
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.CancellationException

private const val ImagesPerPage = 6

/** 折叠时不查询图片、不加载缩略图，也不订阅图片记忆的变化。 */
@Composable
internal fun ImageMemorySection(session: ChatSession, viewModel: ChatViewModel, locale: AppLocale) {
    val english = locale == AppLocale.EN_US
    var expanded by remember(session.id) { mutableStateOf(false) }
    SessionDisclosure(
        Icons.Outlined.PhotoLibrary, if (english) "Image memory" else "图片记忆", expanded, english,
        note = if (expanded) {
            if (english) "Try asking “What’s in the third image?”" else "可以直接问「第 3 张图里有什么？」"
        } else if (english) "Names, descriptions and sharing" else "管理图片别名、描述和共享范围",
    ) { expanded = !expanded }
    SessionExpansion(expanded) {
        Column {
            SessionDivider(inset = false)
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 11.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                ImageMemoryContents(session, viewModel, locale)
            }
        }
    }
}

@Composable
private fun ImageMemoryContents(session: ChatSession, viewModel: ChatViewModel, locale: AppLocale) {
    val palette = LocalNuwaPalette.current
    val english = locale == AppLocale.EN_US
    AutomaticImageDescriptions(viewModel, locale)
    val version by viewModel.imageMemoryVersion.collectAsState()
    // “管理记忆附件”切换排除标记时也会更新 compactionsUpdatedAt。
    val result by produceState<Result<List<ImageMemoryRow>>?>(
        null, version, session.compactionsUpdatedAt, session.messages.size,
    ) {
        value = try {
            Result.success(viewModel.imageMemoryRows(session.id))
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Result.failure(e)
        }
    }
    val rows = result?.getOrNull()
    if (rows.isNullOrEmpty()) {
        val note = when {
            result == null -> if (english) "Loading images…" else "正在读取图片…"
            rows == null -> if (english) "Couldn’t load images. Reopen to retry." else "图片读取失败，请重新展开后重试。"
            else -> if (english) "No images in this chat yet." else "当前会话还没有图片。"
        }
        Text(note, fontSize = 12.sp, color = palette.labelSecondary)
    } else {
        ImageMemoryList(rows, viewModel, locale)
    }
}

@Composable
private fun AutomaticImageDescriptions(viewModel: ChatViewModel, locale: AppLocale) {
    val palette = LocalNuwaPalette.current
    val english = locale == AppLocale.EN_US
    val automatic by viewModel.automaticImageDescriptions.collectAsState()
    var confirming by remember { mutableStateOf(false) }
    Row(
        Modifier.fillMaxWidth().heightIn(min = 48.dp).toggleable(automatic, role = Role.Switch) {
            if (it) confirming = true else viewModel.setAutomaticImageDescriptions(false)
        },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(if (english) "Auto-describe new images" else "自动描述新图片",
                fontSize = 14.sp, color = palette.labelPrimary)
            Text(if (english) "All chats using this account, provider and model. Extra charges may apply."
                else "适用于当前账号、渠道和模型下的所有会话，可能额外计费。",
                fontSize = 12.sp, lineHeight = 17.sp, color = palette.labelSecondary)
        }
        SessionSwitch(automatic)
    }
    if (confirming) {
        ImageDescriptionConfirmation(locale, automatic = true, onDismiss = { confirming = false }) {
            confirming = false
            viewModel.setAutomaticImageDescriptions(true)
        }
    }
}

private val ImageMemoryRow.identity get() = Triple(sessionId, messageId, file.id)

@Composable
private fun ImageMemoryList(rows: List<ImageMemoryRow>, viewModel: ChatViewModel, locale: AppLocale) {
    val palette = LocalNuwaPalette.current
    val english = locale == AppLocale.EN_US
    var selected by remember { mutableStateOf<Triple<String, String, String>?>(null) }
    var page by remember { mutableIntStateOf(0) }
    val last = rows.lastIndex / ImagesPerPage
    val current = page.coerceAtMost(last)
    val start = current * ImagesPerPage
    SessionNote(if (english) "Tap to edit. New images stay in this chat by default."
        else "点按图片可编辑，默认仅当前会话可用。")
    for (index in start until minOf(start + ImagesPerPage, rows.size)) {
        val row = rows[index]
        key(row.identity) {
            Row(
                Modifier.fillMaxWidth().clickable(enabled = !row.excluded, role = Role.Button) {
                    selected = row.identity
                }.padding(vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                MemoryThumbnail(row, viewModel)
                Column(Modifier.weight(1f)) {
                    Text(row.displayName(english), maxLines = 1, overflow = TextOverflow.Ellipsis,
                        fontSize = 14.sp, color = if (row.excluded) palette.labelTertiary else palette.labelPrimary)
                    Text(row.status(english), fontSize = 12.sp, lineHeight = 17.sp, color = palette.labelSecondary)
                }
                if (!row.excluded) Icon(Icons.Rounded.ChevronRight, null, Modifier.size(18.dp), tint = palette.labelTertiary)
            }
        }
    }
    if (last > 0) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween) {
            TextButton(onClick = { page = current - 1 }, enabled = current > 0) {
                Text(if (english) "Previous" else "上一页")
            }
            Text("${current + 1} / ${last + 1}", fontSize = 12.sp, color = palette.labelSecondary)
            TextButton(onClick = { page = current + 1 }, enabled = current < last) {
                Text(if (english) "Next" else "下一页")
            }
        }
    }

    // 始终从最新结果中取编辑对象，避免旧行覆盖刚生成的描述或绕过附件停用状态。
    selected?.let { id ->
        val row = rows.firstOrNull { it.identity == id && !it.excluded }
        if (row != null) key(id) {
            ImageMemoryEditor(row, viewModel, locale, onDismiss = { selected = null })
        }
    }
}

@Composable
private fun MemoryThumbnail(row: ImageMemoryRow, viewModel: ChatViewModel) {
    val palette = LocalNuwaPalette.current
    Box(Modifier.size(44.dp).clip(RoundedCornerShape(10.dp)).background(palette.controlFill),
        contentAlignment = Alignment.Center) {
        val bitmap = if (row.available) key(row.file.localFileName) {
            produceState<android.graphics.Bitmap?>(null) {
                value = viewModel.attachmentStore.loadThumbnail(row.file, 160)
            }.value
        } else null
        if (bitmap != null) {
            Image(bitmap.asImageBitmap(), contentDescription = null, contentScale = ContentScale.Fit,
                modifier = Modifier.matchParentSize())
        } else {
            Icon(Icons.Rounded.Photo, contentDescription = null, tint = palette.labelTertiary)
        }
    }
}

private fun ImageMemoryRow.displayName(english: Boolean): String = alias.ifBlank {
    if (external) {
        if (english) "Shared image" else "共享图片"
    } else file.name.ifBlank { if (english) "Image" else "图片" }
}

private fun ImageMemoryRow.status(english: Boolean): String {
    val source = when {
        external -> if (english) "From another chat" else "来自其他会话"
        english -> "Round $round"
        round <= 0 -> if (english) "Unfinished turn" else "未完成的对话"
        else -> "第 $round 轮"
    }
    if (excluded) return if (english) "$source · Excluded. Allow it in Manage memory attachments."
        else "$source · 已停用，请在“管理记忆附件”中恢复候选。"
    val status = when {
        !available -> if (english) "Original unavailable" else "原图不可用"
        visibility == ImageVisibility.OFF || external -> null
        description.isNotBlank() -> if (english) "Described" else "已有描述"
        else -> if (english) "No description" else "暂无描述"
    }
    return listOfNotNull(source, visibility.label(english, external), status).joinToString(" · ")
}

private fun ImageVisibility.label(english: Boolean, external: Boolean): String = when (this) {
    ImageVisibility.SESSION -> if (external) {
        if (english) "Original chat only" else "仅原会话"
    } else if (english) "This chat only" else "仅当前会话"
    ImageVisibility.CHARACTER -> if (english) "Same character" else "同一角色"
    ImageVisibility.USER -> if (english) "All my chats" else "我的所有会话"
    ImageVisibility.OFF -> if (english) "Off" else "已停用"
}

private fun ImageMemoryRow.allows(scope: ImageVisibility): Boolean = !excluded && when (scope) {
    ImageVisibility.SESSION, ImageVisibility.OFF -> true
    ImageVisibility.CHARACTER -> !external && canShareCharacter
    ImageVisibility.USER -> !external
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ImageMemoryEditor(
    row: ImageMemoryRow, viewModel: ChatViewModel, locale: AppLocale, onDismiss: () -> Unit,
) {
    val english = locale == AppLocale.EN_US
    val palette = LocalNuwaPalette.current
    var alias by remember(row.alias) { mutableStateOf(row.alias) }
    var visibility by remember(row.visibility) { mutableStateOf(row.visibility) }
    var confirming by remember { mutableStateOf(false) }
    val off = visibility == ImageVisibility.OFF
    val shared = visibility == ImageVisibility.CHARACTER || visibility == ImageVisibility.USER
    val changed = visibility != row.visibility || alias.trim() != row.alias
    val canSave = changed && row.allows(visibility) && (!shared || alias.isNotBlank())

    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val shortWindow = LocalConfiguration.current.screenHeightDp < 500
        val keyboardOpen = WindowInsets.ime.getBottom(LocalDensity.current) > 0
        Column(
            Modifier.imePadding().padding(horizontal = 16.dp, vertical = if (keyboardOpen) 0.dp else 12.dp)
                .widthIn(max = 480.dp).fillMaxWidth()
                .clip(RoundedCornerShape(20.dp)).background(palette.cardBg)
                .padding(horizontal = 18.dp, vertical = if (keyboardOpen) 0.dp else 8.dp),
        ) {
            // Keep the action row reachable even when the keyboard takes most of the landscape window.
            Column(
                Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState())
                    .padding(vertical = if (shortWindow) 4.dp else 8.dp),
                verticalArrangement = Arrangement.spacedBy(if (shortWindow) 5.dp else 10.dp),
            ) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    MemoryThumbnail(row, viewModel)
                    Column(Modifier.weight(1f)) {
                        Text(row.displayName(english), maxLines = 1, overflow = TextOverflow.Ellipsis,
                            color = palette.labelPrimary, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                        Text(row.status(english), fontSize = 12.sp, lineHeight = 17.sp, color = palette.labelSecondary)
                    }
                }
                if (!row.external && !off) {
                    OutlinedTextField(
                        value = alias, singleLine = true, modifier = Modifier.fillMaxWidth(),
                        shape = RoundedCornerShape(12.dp),
                        onValueChange = { alias = it.replace('\n', ' ').replace('\r', ' ').take(64) },
                        label = { Text(if (english) "Image name" else "图片别名") },
                        isError = shared && alias.isBlank(),
                    )
                }
                Text(if (english) "Recall in" else "记忆范围", color = palette.labelPrimary,
                    fontSize = 14.sp, fontWeight = FontWeight.Medium)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    for (scope in ImageVisibility.entries) {
                        if (!row.allows(scope)) continue
                        NuwaSelectChip(
                            label = if (scope == ImageVisibility.OFF && !english) "停用" else scope.label(english, row.external),
                            selected = scope == visibility,
                            onClick = { visibility = scope },
                        )
                    }
                }
                val hint = when {
                    off -> if (english) "This clears the name and description and turns off recall in every chat. The original stays in the source chat."
                        else "停用后将清除别名和描述，所有会话都无法再通过图片记忆找回这张图。原图保留在原会话中。"
                    row.external -> if (english) "Choose the original chat only to stop sharing. Edit the name in the original chat."
                        else "选“仅原会话”可停止共享。修改别名请回到原会话。"
                    shared -> if (english) "Sharing requires a name. When you ask about this image in an eligible chat, its name and original may be sent to the current model. The source messages stay private."
                        else "跨会话使用需要别名。在范围内的会话中问起图片时，可能会将别名和原图发送给当前模型，不会附带原会话内容。"
                    else -> null
                }
                if (hint != null) Text(hint, fontSize = 12.sp, lineHeight = 18.sp,
                    color = if (off && changed) palette.error else palette.labelSecondary)
                if (!row.external && !off && row.visibility != ImageVisibility.OFF) {
                    if (row.caption.isNotBlank()) {
                        Text(row.caption, fontSize = 13.sp, lineHeight = 18.sp, maxLines = 3,
                            overflow = TextOverflow.Ellipsis, color = palette.labelSecondary)
                    }
                    if (row.description.isNotBlank()) {
                        Text(if (english) "Local description" else "本地描述",
                            fontSize = 14.sp, fontWeight = FontWeight.Medium, color = palette.labelPrimary)
                        Text(row.description, fontSize = 13.sp, lineHeight = 18.sp, color = palette.labelSecondary)
                    } else if (row.available) {
                        TextButton(onClick = { confirming = true }) {
                            Text(if (english) "Describe this image · May cost extra" else "生成这张图片的描述 · 可能计费")
                        }
                    }
                }
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                TextButton(onClick = onDismiss) { Text(L10n.t("cancel", locale)) }
                TextButton(enabled = canSave, onClick = {
                    viewModel.saveImageMemory(row, if (off) "" else alias.trim(), visibility)
                    onDismiss()
                }) {
                    if (off && canSave) {
                        Text(if (english) "Forget and turn off" else "忘记并停用", color = palette.error)
                    } else Text(L10n.t("compactMemorySave", locale))
                }
            }
        }
    }
    if (confirming && row.available && !row.external && row.visibility != ImageVisibility.OFF && row.description.isBlank()) {
        ImageDescriptionConfirmation(locale, automatic = false, onDismiss = { confirming = false }) {
            confirming = false
            viewModel.describeImageMemory(row)
        }
    }
}

@Composable
private fun ImageDescriptionConfirmation(
    locale: AppLocale, automatic: Boolean, onDismiss: () -> Unit, onConfirm: () -> Unit,
) {
    val english = locale == AppLocale.EN_US
    val title = if (automatic) {
        if (english) "Auto-describe new images?" else "自动描述新图片？"
    } else if (english) "Describe this image?" else "生成这张图片的描述？"
    val explanation = if (automatic) {
        if (english) "In all chats using this account, provider and model, each new image will be sent to the current model once more after a successful reply. The extra request may incur charges. Descriptions are stored locally to help find images."
        else "这项设置适用于当前账号、渠道和模型下的所有会话。模型成功回复后，每张新图片会再发送给当前模型一次以生成描述，可能额外计费。描述保存在本地，用于查找图片。"
    } else {
        if (english) "This image will be sent to the current model once more. The extra request may incur charges. The description is stored locally to help find the image. This leaves your automatic setting unchanged."
        else "本次会将这张图片再发送给当前模型一次以生成描述，可能额外计费。描述保存在本地，用于查找图片。自动描述设置不会改变。"
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = { Text(explanation, Modifier.verticalScroll(rememberScrollState())) },
        confirmButton = {
            TextButton(onClick = onConfirm) {
                Text(if (automatic) {
                    if (english) "Turn on" else "开启"
                } else if (english) "Send once" else "仅发送这一次")
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text(L10n.t("cancel", locale)) } },
    )
}
