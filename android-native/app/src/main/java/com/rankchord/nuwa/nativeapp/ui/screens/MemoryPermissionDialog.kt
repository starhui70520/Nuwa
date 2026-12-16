package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import com.rankchord.nuwa.nativeapp.viewmodel.MemoryApproval

@Composable
internal fun MemoryPermissionDialog(viewModel: ChatViewModel) {
    val pending by viewModel.memoryApproval.pending.collectAsState()
    val request = pending ?: return
    val state by viewModel.uiState.collectAsState()
    val english = state.settings.locale == AppLocale.EN_US
    val summary = request.operation == MemoryApproval.Operation.SUMMARY
    fun answer(yes: Boolean) {
        val current = viewModel.uiState.value
        viewModel.memoryApproval.respond(request, yes, current.activeSessionId, current.settings)
    }
    LaunchedEffect(request, state.activeSessionId) {
        if (request.sessionId != state.activeSessionId) answer(false)
    }
    AlertDialog(
        onDismissRequest = { answer(false) },
        title = {
            Text(when {
                english && summary -> "Summarize with RankAI?"
                english -> "Extract character memories?"
                summary -> "使用 RankAI 压缩本次对话？"
                else -> "使用当前模型提炼角色记忆？"
            })
        },
        text = {
            Text(when {
                english && summary -> "Selected messages, prior summaries and document excerpts will go to RankAI, even if you use a local model. Nuwa covers this request. Automatic sharing stays off."
                english -> "The current model will receive dialogue, the character profile and existing memories. This may consume your own balance or quota."
                summary -> "本次会把待压缩的对话、前序摘要和文档摘录发送给 RankAI，即使当前使用本地模型。费用由平台承担。本次授权不会开启自动发送。"
                else -> "本次会将对话片段、角色信息和已有记忆发送到当前模型，可能消耗你的个人余额或额度。"
            })
        },
        confirmButton = { TextButton(onClick = { answer(true) }) { Text(if (english) "Allow once" else "仅允许本次") } },
        dismissButton = { TextButton(onClick = { answer(false) }) { Text(if (english) "Cancel" else "取消") } },
    )
}
