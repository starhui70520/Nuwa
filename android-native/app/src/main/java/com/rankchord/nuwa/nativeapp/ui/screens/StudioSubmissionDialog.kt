package com.rankchord.nuwa.nativeapp.ui.screens

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import com.rankchord.nuwa.nativeapp.service.StudioSubmission

@Composable
internal fun rememberStudioSubmission(ownerId: String): StudioSubmission {
    var saving by remember(ownerId) { mutableStateOf(false) }
    val submission = remember(ownerId) { StudioSubmission { saving = it } }
    DisposableEffect(submission) { onDispose { submission.close() } }
    if (saving) {
        AlertDialog(
            onDismissRequest = {},
            title = { Text("正在保存") },
            text = { LinearProgressIndicator() },
            confirmButton = {},
        )
    }
    return submission
}
