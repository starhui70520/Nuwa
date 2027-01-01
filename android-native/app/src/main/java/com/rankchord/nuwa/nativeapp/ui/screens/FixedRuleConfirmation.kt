package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.rankchord.nuwa.nativeapp.model.FixedRuleOption
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaProvideFontScale
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import com.rankchord.nuwa.nativeapp.viewmodel.MemoryAccess
import kotlinx.coroutines.CancellationException

internal data class RuleConsent(val automatic: Boolean, val scope: String)

/** Load local labels only when the user asks. A manual request never grants automatic access. */
@Composable
internal fun FixedRuleConfirmation(
    sessionId: String, viewModel: ChatViewModel, english: Boolean, consent: RuleConsent, onDismiss: () -> Unit,
) {
    val palette = LocalNuwaPalette.current
    val automatic = consent.automatic
    if (!automatic) DisposableEffect(sessionId, viewModel) {
        onDispose { viewModel.clearFixedRuleSources(sessionId) }
    }
    val sources by produceState<Result<List<FixedRuleOption>>?>(null, sessionId, consent) {
        if (automatic) return@produceState
        value = try {
            Result.success(viewModel.fixedRuleSources(sessionId))
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Result.failure(e)
        }
    }
    val options = sources?.getOrNull().orEmpty()
    var selected by remember(options) { mutableStateOf(options.singleOrNull()?.messageId) }
    val title = when {
        automatic -> if (english) "Auto-extract rules?" else "开启自动提炼规则？"
        english -> "Extract rules from files"
        else -> "提炼已有规则"
    }
    val note = when {
        automatic -> if (english) "In all chats on this account, provider and model, eligible images and documents may be sent again after a reply. Extra charges may apply. Rules are saved only in their original chat."
            else "适用于当前账号、渠道和模型下的所有会话。回复完成后，会将符合条件的新图片和文档再次发送给模型，可能额外计费。提炼的规则只保存在原会话中。"
        sources == null -> if (english) "Checking files in this chat…" else "正在查找本会话中的附件…"
        sources?.isFailure == true -> if (english) "Couldn’t list files. Reopen to retry." else "附件读取失败，请重新打开后重试。"
        options.isEmpty() -> if (english) "No new eligible images or documents in this chat." else "当前会话没有可提炼的新图片或文档。"
        english -> "Only the selected files go to the current model. This may cost extra. Automatic access stays unchanged."
        else -> "仅将所选附件发送给当前模型，可能额外计费。本次操作不改变自动提炼设置。"
    }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        NuwaProvideFontScale {
            Column(
                Modifier.padding(16.dp).widthIn(max = 480.dp).fillMaxWidth()
                    .clip(RoundedCornerShape(20.dp)).background(palette.cardBg)
                    .padding(start = 18.dp, top = 16.dp, end = 18.dp, bottom = 6.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(title, fontSize = 17.sp, fontWeight = FontWeight.SemiBold, color = palette.labelPrimary)
                LazyColumn(
                    Modifier.weight(1f, fill = false).fillMaxWidth().selectableGroup(),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    item { Text(note, color = palette.labelSecondary, fontSize = 14.sp, lineHeight = 21.sp) }
                    items(options, key = { it.messageId }) { option ->
                        val checked = selected == option.messageId
                        val turn = if (english) "Turn ${option.round}" else "第 ${option.round} 轮"
                        val label = if (!option.recommended) turn
                            else turn + if (english) " · Suggested" else " · 推荐"
                        Row(
                            Modifier.fillMaxWidth().heightIn(min = 48.dp).clip(RoundedCornerShape(12.dp))
                                .background(if (checked) palette.brand.copy(alpha = .1f) else palette.controlFill)
                                .selectable(checked, role = Role.RadioButton) { selected = option.messageId }
                                .padding(horizontal = 12.dp, vertical = 9.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            RadioButton(selected = checked, onClick = null)
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(label, fontSize = 12.sp, color = if (checked) palette.brandText else palette.labelSecondary)
                                Text(option.names.joinToString(if (english) ", " else "、"), fontSize = 14.sp,
                                    lineHeight = 20.sp, color = palette.labelPrimary,
                                    maxLines = if (checked) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis)
                            }
                        }
                    }
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                    TextButton(onClick = onDismiss) {
                        Text(when {
                            !automatic && options.isEmpty() -> if (english) "Close" else "关闭"
                            english -> "Cancel"
                            else -> "取消"
                        })
                    }
                    if (automatic || options.isNotEmpty()) {
                        TextButton(enabled = automatic || selected != null, onClick = {
                            val current = viewModel.uiState.value
                            if (current.activeSessionId != sessionId || MemoryAccess.scope(current.settings) != consent.scope) {
                                viewModel.showToast(if (english) "Chat or model changed. Please review again."
                                    else "会话或模型已变更，请重新确认。")
                            } else if (automatic) {
                                viewModel.setAutomaticFixedRules(true)
                            } else {
                                selected?.let { viewModel.extractFixedRules(sessionId, it) }
                            }
                            onDismiss()
                        }) {
                            Text(when {
                                automatic -> if (english) "Turn on" else "开启"
                                english -> "Send once"
                                else -> "仅本次提炼"
                            })
                        }
                    }
                }
            }
        }
    }
}
