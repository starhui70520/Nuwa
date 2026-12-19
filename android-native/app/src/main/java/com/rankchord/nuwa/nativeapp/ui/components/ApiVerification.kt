package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * 模块职责：自定义 API Key 配置表单的界面级在途连通性校验状态持有器（Form-Scoped API Verification State）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`OnboardingScreen` 与 `SettingsSheet` 中的自定义 API 表单在点击“验证并保存”或编辑输入框/返回时调用 [start] 与 [reset]。
 * - 下游依赖：在表单协程作用域内以 `CoroutineStart.LAZY` 启动 `ChatViewModel.saveAndVerifyApiKey` 等挂起验证逻辑。
 *
 * UI线程与并发核心约束：
 * - 校验生命周期严格归属当前表单草稿；用户一旦修改输入内容或关闭表单，[reset] 立即取消在途协程并清空旧错误提示。
 * - 先将新 `Job` 赋值给 Compose 状态 `task` 再调用 `pending.start()`，并在 `catch`/`finally` 中严格校验 `task === coroutineContext[Job]`，
 *   防止已被取消或被新一轮点击顶替的旧请求覆盖当前的 `busy` 与 `error` 状态。
 */
internal class ApiVerification {
    private var task by mutableStateOf<Job?>(null)
    /** 当前是否正在执行在线连通性校验。 */
    val busy get() = task != null
    /** 最近一次校验失败的可读错误消息；编辑或重新发起校验时自动置空。 */
    var error by mutableStateOf<String?>(null)
        private set

    /** 取消任何在途验证任务并清除错误状态（在表单字段变更或页面退出时调用）。 */
    fun reset() {
        task?.cancel()
        task = null
        error = null
    }

    /** 重置旧任务并在给定协程作用域内安全启动新的在线验证闭包 `verify`。 */
    fun start(scope: CoroutineScope, verify: suspend () -> Unit) {
        reset()
        val pending = scope.launch(start = CoroutineStart.LAZY) {
            try {
                verify()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                if (task === coroutineContext[Job]) error = failure.message ?: "API Key 验证失败"
            } finally {
                if (task === coroutineContext[Job]) task = null
            }
        }
        task = pending
        pending.start()
    }
}
