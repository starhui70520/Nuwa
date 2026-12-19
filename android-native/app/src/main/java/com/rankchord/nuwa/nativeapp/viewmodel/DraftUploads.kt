package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

/**
 * 模块职责：草稿附件预上传任务的生命周期与并发去重管理器（Draft Attachment Pre-Upload Coordinator）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel.uploadDraftAttachment]、[ChatViewModel.removeDraftAttachment] 及会话删除清理逻辑。
 * - 下游依赖：绑定 [AccountOperations.ChatRequest] 路由生命周期，执行 [ChatViewModel.uploadDraftFile] 网络上传。
 *
 * UI线程与并发核心约束：
 * - 由主线程（UI Dispatcher）独占管理 `active` 映射表；采用 `(draft, file)` 复合键，确保单个附件重试仅取消其自身前驱任务，即便另一草稿中存在相同文件 ID 亦互不干扰。
 * - 使用 `CoroutineStart.LAZY` 先在 `active[key]` 完成注册再 `job.start()`，并在回调与 `finally` 中严格比对 `active[key] === self`，
 *   杜绝已被移除或被重试顶替的旧任务在完成时意外复活已删除草稿或误清后续新任务句柄。
 */
internal class DraftUploads(private val scope: CoroutineScope) {
    private data class Key(val draft: String, val file: String)

    private val active = mutableMapOf<Key, Job>()

    /**
     * 启动（或替换重试）指定草稿下单个附件的后台上传协程。
     *
     * @param draft 草稿归属键（由 [DraftReads.key] 生成）。
     * @param file 草稿附件唯一 ID。
     * @param request 路由隔离凭证；若上传途中渠道切换或账号登出，触发 [onRevoked] 而非报错失败。
     * @param onRevoked 渠道切换导致上传被撤销时的清理回调（保留本地原件以待后续发送时按新渠道处理）。
     * @param upload 实际执行鉴权与网络文件上传的挂起闭包。
     * @param onComplete 上传成功或异常结束时的主线程状态写回回调。
     */
    fun <T> start(
        draft: String,
        file: String,
        request: AccountOperations.ChatRequest,
        onRevoked: () -> Unit,
        upload: suspend () -> T,
        onComplete: (Result<T>) -> Unit,
    ) {
        val key = Key(draft, file)
        active.remove(key)?.cancel()
        val job = scope.launch(start = CoroutineStart.LAZY) {
            val self = coroutineContext[Job]
            try {
                request.bind()
                val result = try {
                    Result.success(upload())
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    Result.failure(error)
                }
                coroutineContext.ensureActive()
                if (!request.isCurrent()) throw CancellationException("聊天渠道已更换")
                if (active[key] === self) onComplete(result)
            } catch (cancelled: CancellationException) {
                if (active[key] === self) onRevoked()
                throw cancelled
            } finally {
                if (active[key] === self) active.remove(key)
            }
        }
        active[key] = job
        job.start()
    }

    /** 取消并移除单个草稿附件的在途上传任务（用户手动移除附件时调用）。 */
    fun remove(draft: String, file: String) {
        active.remove(Key(draft, file))?.cancel()
    }

    /** 批量取消指定草稿（或 `draft == null` 时全部草稿）下的所有在途附件上传任务。 */
    fun clear(draft: String? = null) {
        for (key in active.keys.filter { draft == null || it.draft == draft }) active.remove(key)?.cancel()
    }
}
