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

/**
 * 模块职责：角色工坊表单保存提交期间的防重入模态加载对话框与生命周期绑定辅助函数。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`CharacterCreationSheets` 中的角色卡、角色记忆、创作项目及世界书编辑表单通过 [rememberStudioSubmission] 获取单飞提交器。
 * - 下游依赖：包裹 `service.StudioSubmission` 状态机，在组件移出组合树（`onDispose`）时自动调用 `submission.close()` 解除锁定。
 *
 * UI线程与交互约束：
 * - `saving == true` 期间弹出不可通过点击遮罩或返回键取消的 `AlertDialog`（`onDismissRequest = {}`），阻断用户快速连点“保存”触发重复数据库事务。
 */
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
