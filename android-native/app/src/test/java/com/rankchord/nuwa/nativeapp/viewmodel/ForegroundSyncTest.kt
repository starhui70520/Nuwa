package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 应用前后台切换启动后同步协调器（`ForegroundSync`）单元测试。
 *
 * - 模块职责：验证 `ForegroundSync.afterStartup` 在等待初始会话目录就绪（`catalog` Job）、Activity 快速切后台取消等待、
 *   进行中的升级迁移或同步任务独立完成并衔接下一次重入刷新，以及宿主 ViewModel 作用域销毁后的彻底停机约束。
 * - 调用链与依赖：由 `MainActivity` 生命周期（`onStart`）驱动 `ChatViewModel` 触发，串联本地历史目录加载、旧版迁移与远端账号/余额/更新同步。
 * - 核心约束：
 *   1. 若在本地 `catalog` 尚未加载完成前用户即离开前台（取消等待协程），则目录加载完毕后绝不偷跑后台网络请求；下次回到前台时再正常触发。
 *   2. 一旦首轮任务已在目录就绪后启动，短暂切后台不会腰斩正在执行的迁移，而在此期间再次回到前台会排队并在首轮结束后读取最新账号状态执行新一轮同步。
 *   3. 宿主作用域（`owner`）取消销毁后，在途同步立即取消且后续任何 `afterStartup` 调用均成为空操作。
 */
class ForegroundSyncTest {
    /**
     * 验证在初始目录 `catalog` 完成前取消前台等待协程不会触发网络同步，随后再次进入前台可正常执行 1 次同步。
     */
    @Test fun leavingBeforeCatalogReadyDoesNotStartNetworkWork() = runBlocking {
        val catalog = Job()
        var requests = 0
        val sync = ForegroundSync(this) { requests++ }
        val waiter = launch(start = CoroutineStart.UNDISPATCHED) { sync.afterStartup(catalog) }
        assertFalse(waiter.isCompleted)
        waiter.cancelAndJoin()
        catalog.complete()
        yield()
        assertEquals(0, requests)
        sync.afterStartup(catalog)
        yield()
        assertEquals(1, requests)
    }

    /**
     * 验证首轮长耗时迁移/同步独立运行期间，中途取消的瞬时重入不产生多余调用，而持续驻留的新前台重入会在首轮释放后观测到更新后的新账号并完成第二轮同步。
     */
    @Test fun migrationFinishesIndependentlyAndReentryReadsTheNewAccount() = runBlocking {
        val catalog = Job()
        val first = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val observed = mutableListOf<Int>()
        var account = 7
        val sync = ForegroundSync(this) {
            observed += account
            if (observed.size == 1) {
                first.complete(Unit)
                release.await()
            }
        }
        val activity = launch(start = CoroutineStart.UNDISPATCHED) { sync.afterStartup(catalog) }
        assertTrue(observed.isEmpty())
        catalog.complete()
        try {
            withTimeout(5_000) {
                first.await()
                activity.join()
                catalog.join()
            }
            val paused = launch(start = CoroutineStart.UNDISPATCHED) { sync.afterStartup(catalog) }
            paused.cancelAndJoin()
            val next = launch(start = CoroutineStart.UNDISPATCHED) { sync.afterStartup(catalog) }
            assertFalse(next.isCompleted)
            assertEquals(listOf(7), observed)
            account = 8
            release.complete(Unit)
            withTimeout(5_000) { next.join() }
            yield()
            assertEquals(listOf(7, 8), observed)
        } finally {
            release.complete(Unit)
        }
    }

    /**
     * 验证宿主 `CoroutineScope` 销毁后立即取消在途任务，且不再响应任何迟到的 `afterStartup` 启动请求。
     */
    @Test fun clearingTheOwnerCancelsWorkAndPreventsLateStarts() = runBlocking {
        val owner = Job()
        var calls = 0
        val started = CompletableDeferred<Unit>()
        val sync = ForegroundSync(CoroutineScope(coroutineContext + owner)) {
            calls++
            started.complete(Unit)
            CompletableDeferred<Unit>().await()
        }
        try {
            sync.afterStartup(null)
            withTimeout(5_000) { started.await() }
        } finally {
            owner.cancelAndJoin()
        }
        sync.afterStartup(null)
        yield()
        assertEquals(1, calls)
    }
}
