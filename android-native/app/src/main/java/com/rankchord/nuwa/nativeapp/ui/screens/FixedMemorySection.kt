package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Rule
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FixedMemory
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import com.rankchord.nuwa.nativeapp.viewmodel.MemoryAccess

private const val MemoriesPerPage = 5
private val PreviewWhitespace = Regex("\\s+")

/** The automatic rule grant is separate from image descriptions, summaries and character memories. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun FixedMemorySection(
    session: ChatSession, visible: List<ChatMessage>, viewModel: ChatViewModel, locale: AppLocale,
) {
    val english = locale == AppLocale.EN_US
    val palette = LocalNuwaPalette.current
    val automatic by viewModel.automaticFixedRules.collectAsState()
    val progress by viewModel.fixedRuleProgress.collectAsState()
    val status = progress[session.id]
    val entries = remember(session.fixedMemories) { session.fixedMemories.filterNot { it.isDeleted } }
    val enabled = entries.count { it.enabled }
    val used = entries.sumOf { if (it.enabled) it.text.length else 0 }
    val atLimit = entries.size >= FixedMemory.MAX_ITEMS || used >= FixedMemory.MAX_TOTAL
    var expanded by remember(session.id) { mutableStateOf(false) }
    var editing by remember(session.id) { mutableStateOf<FixedMemoryDraft?>(null) }
    var approval by remember(session.id) { mutableStateOf<RuleConsent?>(null) }
    fun request(auto: Boolean) {
        approval = RuleConsent(auto, MemoryAccess.scope(viewModel.uiState.value.settings))
    }

    SessionLine(
        Icons.AutoMirrored.Outlined.Rule, if (english) "Auto-extract rules" else "自动提炼规则",
        Modifier.toggleable(automatic, role = Role.Switch) {
            if (it) request(true) else viewModel.setAutomaticFixedRules(false)
        },
        when {
            status == "permission" && !automatic -> if (english) "Files found. Enable for new uploads or select existing files below."
                else "发现规则材料。可开启自动提炼，或在下方选择已有附件。"
            english -> "New images and documents. Extra charges may apply."
            else -> "识别新图片和文档中的规则，可能额外计费"
        },
    ) { SessionSwitch(automatic) }
    SessionDivider()
    val hint = when {
        status == "running" -> if (english) "Extracting rules…" else "正在提炼规则…"
        status == "limit" || atLimit -> if (english) "Memory full. Manage entries below." else "固定记忆已满，请管理已有条目"
        status == "failed" && expanded -> if (english) "Extraction failed. Retry below." else "提炼失败，可在下方重试"
        status == "failed" -> if (english) "Extraction failed. Expand to retry." else "提炼失败，展开后可重试"
        status == "none" -> if (english) "No new rules found." else "没有发现新规则"
        entries.isEmpty() -> if (english) "Long-press a message or summary to pin it." else "长按消息或摘要，设为「必须记住」"
        english -> "$enabled of ${entries.size} enabled · $used / ${FixedMemory.MAX_TOTAL} characters"
        else -> "已启用 $enabled / ${entries.size} 条 · $used / ${FixedMemory.MAX_TOTAL} 字"
    }
    SessionDisclosure(Icons.Outlined.PushPin, if (english) "Pinned memories" else "固定记忆", expanded, english, hint) {
        expanded = !expanded
    }
    SessionExpansion(expanded) {
        Column {
            SessionDivider(inset = false)
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)) {
                SessionNote(if (english) "The model receives enabled memories from this branch, even after summarization."
                    else "本分支启用的记忆会发给模型，整理后仍保留。")
                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    TextButton(onClick = { editing = FixedMemoryDraft() }, enabled = !atLimit) {
                        Text(if (english) "Add manually" else "手动添加")
                    }
                    TextButton(onClick = { request(false) }, enabled = status != "running" && !atLimit) {
                        if (status == "running") {
                            CircularProgressIndicator(Modifier.padding(end = 6.dp).size(14.dp),
                                color = palette.brand, strokeWidth = 1.5.dp)
                        }
                        Text(when {
                            status == "failed" -> if (english) "Retry extraction" else "重试提炼"
                            english -> "Extract from files"
                            else -> "提炼已有规则"
                        })
                    }
                }
                if (entries.isNotEmpty()) {
                    FixedMemoryList(entries, visible, used, english, onEdit = { editing = FixedMemoryDraft(it) },
                        onToggle = { item -> viewModel.setFixedMemoryEnabled(session.id, item.id, !item.enabled) })
                }
            }
        }
    }
    editing?.let { draft ->
        FixedMemoryEditor(draft, session.id, session.fixedMemories, viewModel, locale) { editing = null }
    }
    approval?.let { consent ->
        FixedRuleConfirmation(session.id, viewModel, english, consent, onDismiss = { approval = null })
    }
}

@Composable
private fun FixedMemoryList(
    entries: List<FixedMemory>, visible: List<ChatMessage>, used: Int, english: Boolean,
    onEdit: (FixedMemory) -> Unit, onToggle: (FixedMemory) -> Boolean,
) {
    val palette = LocalNuwaPalette.current
    // Keep off-branch notes editable because they still count towards the session limit.
    val sources = remember(entries, visible) {
        val ids = entries.flatMapTo(hashSetOf()) { it.sourceMessageIds }
        if (ids.isEmpty()) emptyMap() else visible.asSequence().filter { it.id in ids }.associateBy { it.id }
    }
    var page by remember { mutableIntStateOf(0) }
    val last = entries.lastIndex / MemoriesPerPage
    val current = page.coerceAtMost(last)
    val start = current * MemoriesPerPage
    for (index in start until minOf(start + MemoriesPerPage, entries.size)) {
        val item = entries[index]
        key(item.id) {
            var toggleFailed by remember(item, used) { mutableStateOf(false) }
            val preview = remember(item.text) { item.text.replace(PreviewWhitespace, " ") }
            val kind = when (item.kind) {
                FixedMemory.RULE -> if (english) "Extracted rule" else "附件规则"
                FixedMemory.MESSAGE -> when (item.sourceMessageIds.singleOrNull()?.let { sources[it]?.role }) {
                    "user" -> if (english) "My message" else "我的消息"
                    "assistant" -> if (english) "Reply" else "对方回复"
                    else -> if (english) "Message" else "消息"
                }
                FixedMemory.SUMMARY -> if (english) "Summary" else "摘要"
                else -> if (english) "Manual" else "手动添加"
            }
            val detail = when {
                item.sourceMessageIds.any { it !in sources } -> if (english) "Other branch" else "其他分支"
                item.kind == FixedMemory.RULE && item.sourceMessageIds.any { id ->
                    sources[id]?.files?.any { it.id in item.sourceFileIds && it.excludeFromMemory } == true
                } -> if (english) "Attachment off" else "附件已停用"
                item.kind == FixedMemory.RULE && item.edited -> if (english) "Edited" else "已编辑"
                else -> null
            }
            val source = if (detail == null) kind else "$kind · $detail"
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(Modifier.weight(1f).clickable(role = Role.Button, onClickLabel = fixedMemoryLabel(english, true)) {
                    onEdit(item)
                }.heightIn(min = 48.dp).padding(vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(source, fontSize = 12.sp, color = if (item.enabled) palette.brandText else palette.labelSecondary)
                        Text(preview, fontSize = 14.sp, lineHeight = 20.sp, maxLines = 2,
                            overflow = TextOverflow.Ellipsis, color = if (item.enabled) palette.labelPrimary else palette.labelSecondary)
                    }
                    Icon(Icons.Rounded.ChevronRight, null, Modifier.size(18.dp), tint = palette.labelTertiary)
                }
                Box(Modifier.heightIn(min = 48.dp).toggleable(item.enabled, role = Role.Switch) {
                    toggleFailed = !onToggle(item)
                }.semantics { contentDescription = "$kind · ${preview.take(48).dropLastWhile(Char::isHighSurrogate)}" },
                    contentAlignment = Alignment.Center) { SessionSwitch(item.enabled) }
            }
            if (toggleFailed) {
                val limit = !item.enabled && used + item.text.length > FixedMemory.MAX_TOTAL
                Text(when {
                    limit -> if (english) "Disable another memory or shorten this one." else "剩余字数不足，请先停用其他记忆或精简本条。"
                    english -> "Couldn’t update this memory. Try again."
                    else -> "暂时无法更新，请重试。"
                }, color = palette.error, fontSize = 12.sp, lineHeight = 17.sp)
            }
        }
    }
    if (last > 0) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween) {
            TextButton(onClick = { page = current - 1 }, enabled = current > 0) {
                Text(if (english) "Previous" else "上一页")
            }
            SessionNote("${current + 1} / ${last + 1}")
            TextButton(onClick = { page = current + 1 }, enabled = current < last) {
                Text(if (english) "Next" else "下一页")
            }
        }
    }
}
