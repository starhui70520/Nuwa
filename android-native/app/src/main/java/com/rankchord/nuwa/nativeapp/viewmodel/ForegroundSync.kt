package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * 模块职责：Activity 前台恢复同步与 ViewModel 生命周期解耦交接器（Foreground Sync Handoff Coordinator）。
 *
 * 状态流与事件调用链：
 * - 上游调用方：`MainActivity` 在 `RESUMED` 生命周期中调用 [ChatViewModel.syncAfterStartup]。
 * - 下游依赖：等待首屏历史目录加载（`catalog`）完成后，将实际账号资料同步、托管 Key 预热、每日签到与版本检查（`runSync`）移交至 `viewModelScope` 执行。
 *
 * UI线程与并发核心约束：
 * - 等待阶段归属当前处于前台的 Activity 协程（若在首屏历史加载完成前退后台，可随 Activity 协程自动取消等待）；
 *   一旦跨过 `handoff` 互斥锁启动 `owner.launch`，网络请求即归属 `ViewModel` 作用域，确保屏幕旋转重建 Activity 不会打断在途账号刷新。
 * - 本地数据库迁移、导入及历史持久化写入器绝不反向等待该后台网络同步，保证纯离线启动零阻塞。
 */
internal class ForegroundSync(
    private val owner: CoroutineScope,
    private val runSync: suspend () -> Unit,
) {
    private val handoff = Mutex()
    private var running: Job? = null

    /** 等待初始目录任务 `catalog` 结束后串行交接并启动新一轮前台账号与更新同步。 */
    suspend fun afterStartup(catalog: Job?) {
        catalog?.join()
        handoff.withLock {
            running?.join()
            currentCoroutineContext().ensureActive()
            // Read the current account at launch, after any previous refresh.
            running = owner.launch { runSync() }
        }
    }
}
