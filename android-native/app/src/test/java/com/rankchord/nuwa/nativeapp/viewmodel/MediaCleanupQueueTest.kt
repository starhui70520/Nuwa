package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 媒体附件与废弃立绘后台延迟清理队列（`MediaCleanupQueue`）单元测试。
 *
 * - 模块职责：验证 `MediaCleanupQueue` 在活跃草稿读取忙碌期挂起合并、首次冷启动全量扫描标志（`cold = true`）在写入受阻时的保留重试、
 *   清理执行期并发新增待删项的单收集器串行合并，以及可恢复 `IOException` 防死循环与待删头像保留重试。
 * - 调用链与依赖：由 `ChatViewModel` 在移除草稿附件、删除会话或关闭角色编辑器时投递待清理文件名，待 `DraftReads` 等活跃 I/O 空闲后在后台安全回收物理文件。
 * - 核心约束：
 *   1. 当 `canRun()` 为 `false`（如正在读取另一份草稿文件）时绝不抢跑删除，避免误删尚未落库绑定的新文件；首次批处理携带 `cold = true` 且若返回 `false`（数据库忙碌未执行）则下次 `resume()` 必须保留原批次与 `cold = true` 重试。
 *   2. 同一时刻最多运行一个清理协程；清理阻塞期间新到达的 `request` 自动并入下一轮重跑批次，零丢失且零并发冲突。
 *   3. 遇到 `IOException` 时记录单次失败并暂停自旋（防止磁盘异常引发后台死循环刷日志），同時完整保留待删 `portraits` 集合直至下次 `resume()` 成功清理。
 */
class MediaCleanupQueueTest {
    /**
     * 验证忙碌期间多次请求自动合并，空闲恢复后首轮携带 `cold = true`，若首轮因写锁返回 `false` 则保留 `cold` 标志直到成功，后续增量请求则转为 `cold = false`。
     */
    @Test fun removalWhileReadingAnotherDraftWaitsForIdleAndRetainsColdScanOnBlockedWrite() = runBlocking {
        var busy = true
        val attempts = mutableListOf<MediaCleanupQueue.Batch>()
        val queue = MediaCleanupQueue(this, { !busy }, { batch ->
            attempts += batch
            attempts.size != 1
        }, { throw it })
        queue.request(listOf("draft-a"))
        queue.request(listOf("draft-b"), setOf("old-portrait"))
        yield()
        assertTrue(attempts.isEmpty())
        busy = false
        queue.resume()
        yield()
        assertEquals(1, attempts.size)
        assertEquals(setOf("draft-a", "draft-b"), attempts.first().files)
        assertTrue(attempts.first().cold)
        queue.resume()
        yield()
        assertEquals(attempts.first(), attempts.last())
        queue.resume()
        yield()
        assertEquals(2, attempts.size)
        queue.request(listOf("draft-c"))
        yield()
        assertFalse(attempts.last().cold)
        assertEquals(setOf("draft-c"), attempts.last().files)
    }

    /**
     * 验证首轮清理挂起返回 `false` 期间并发进入的新文件删除请求不会启动第二个收集器，且会在首轮结束后自动合并为包含 `{"a", "b"}` 的重试批次。
     */
    @Test fun concurrentRemovalDuringRecoveryCannotBeLostOrRunTwoCollectors() = runBlocking {
        val hold = CompletableDeferred<Unit>()
        val attempts = mutableListOf<MediaCleanupQueue.Batch>()
        val queue = MediaCleanupQueue(this, { true }, { batch ->
            attempts += batch
            if (attempts.size == 1) { hold.await(); false } else true
        }, { throw it })
        queue.request(listOf("a"))
        yield()
        queue.request(listOf("b"))
        yield()
        assertEquals(1, attempts.size)
        hold.complete(Unit)
        yield()
        assertEquals(2, attempts.size)
        assertEquals(setOf("a", "b"), attempts.last().files)
    }

    /**
     * 验证清理回调抛出 `IOException` 时回调错误处理器并立即停止自动循环，同时不丢失待清理的 `avatar` 立绘路径，待下次 `resume()` 时成功重试删除。
     */
    @Test fun recoverableIoFailureCannotCauseALoopOrDropPortrait() = runBlocking {
        var failed = 0
        var calls = 0
        val queue = MediaCleanupQueue(this, { true }, { batch ->
            assertEquals(setOf("avatar"), batch.portraits)
            if (++calls == 1) throw java.io.IOException()
            true
        }, { failed++ })
        queue.request(retired = setOf("avatar"))
        yield()
        yield()
        assertEquals(1, calls)
        queue.resume()
        yield()
        assertEquals(2, calls)
        assertEquals(1, failed)
    }
}
