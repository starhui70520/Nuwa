package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/**
 * 模块职责：孤儿附件原件与退役角色头像的主线程无轮询延迟垃圾回收信箱（Main-Thread Media Cleanup Mailbox）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：[ChatViewModel] 在启动完成、流式生成结束、附件读取完成、草稿移除、角色换头像及历史删除后调用 [request] 或 [resume]。
 * - 下游依赖：通过 `ready`（`ChatViewModel.canCleanMedia`）判定空闲安全窗口，调用 `storage.media.recover` 批量扫描并清理未被引用的磁盘文件。
 *
 * UI线程与并发核心约束：
 * - 状态字段仅在主线程（Main Dispatcher）读写；当存在活跃读取、导入、迁移、流式生成或批量编辑时（`ready() == false`），
 *   仅合并待删文件名并置 `requested = true`，不启动任何后台轮询定时任务。
 * - 采用单调递增的 `signal` 计数器消除丢失唤醒（Lost Wakeup）：若 `runBatch` 执行期间又有新请求入队导致本次返回 `false`，
 *   仅在 `seen == signal`（期间无新唤醒事件）时才退出循环等待下一次外部 `resume()`，否则立即继续下一轮合并清理。
 */
internal class MediaCleanupQueue(
    private val scope: CoroutineScope,
    private val ready: () -> Boolean,
    private val runBatch: suspend (Batch) -> Boolean,
    private val onFailure: (Exception) -> Unit,
) {
    /** 单批次待清理任务快照：`cold` 表示进程启动后的首次全量孤儿文件冷扫描。 */
    data class Batch(val cold: Boolean, val files: Set<String>, val portraits: Set<String>)

    private var cold = true
    private var requested = true
    private var running = false
    private var signal = 0L
    private val files = mutableSetOf<String>()
    private val portraits = mutableSetOf<String>()

    /** 登记新废弃的草稿附件文件名集合 `discarded` 与已替换/删除的角色头像文件名集合 `retired`，并尝试触发回收。 */
    fun request(discarded: Collection<String> = emptyList(), retired: Set<String> = emptySet()) {
        files.addAll(discarded)
        portraits.addAll(retired)
        requested = true
        resume()
    }

    /** 当文件读取、导入、流式对话或持久化重试结束进入空闲态时调用；若仍被阻塞则立即返回不空转重试。 */
    fun resume() {
        signal++
        if (running || !requested || !ready()) return
        scope.launch {
            if (running) return@launch
            running = true
            try {
                while (requested && ready()) {
                    val seen = signal
                    val batch = Batch(cold, files.toSet(), portraits.toSet())
                    files.clear()
                    portraits.clear()
                    requested = false
                    val succeeded = try {
                        runBatch(batch)
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (failure: Exception) {
                        onFailure(failure)
                        false
                    }
                    if (succeeded) cold = false
                    else {
                        requested = true
                        files.addAll(batch.files)
                        portraits.addAll(batch.portraits)
                        if (seen == signal) break
                    }
                }
            } finally {
                running = false
            }
        }
    }
}
