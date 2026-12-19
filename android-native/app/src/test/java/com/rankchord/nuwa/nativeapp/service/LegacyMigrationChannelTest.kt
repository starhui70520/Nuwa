package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream

/**
 * 旧版 WebView 迁移通信通道（`LegacyMigrationChannel`）、分片缓冲与内建提取页（`LegacyMigrationDocument`）单元测试。
 *
 * - 模块职责：验证 `LegacyMigrationChannel` 的协程取消联动清理、页面销毁异常下的流兜底关闭、空闲超时与未确认并发消息拦截、
 *   严格在落盘完成后才回发确认（ACK）的背压协议、`LegacySessionBuffer` 定长拼装边界，以及内建只读提取 HTML 的安全策略。
 * - 调用链与依赖：支撑 `LegacyWebViewMigrator` 在本地同源隐藏 WebView 与 IO 线程 `LegacyJsBridge` 之间安全搬运 IndexedDB 附件和会话。
 * - 核心约束：
 *   1. 取消消费协程必须依序释放 WebView 页面与打开的文件流且不依赖独立后台看门狗协程；即使页面销毁抛错，文件流清理仍必须执行。
 *   2. 严格执行一问一答背压：未收到前一条消息确认前若涌入第二条消息立即判定协议违例失败；空闲超时自动中止。
 *   3. `LegacyMigrationDocument` 仅允许 `http://localhost` 与 `https://localhost` 两个 Capacitor 旧版 Origin，强制 CSP `frame-src 'none'`、顶层窗口校验、IndexedDB `'readonly'` 事务且不暴露旧版全局 `AndroidLegacyBridge`。
 */
class LegacyMigrationChannelTest {
    /**
     * 验证取消迁移任务时传播 `CancellationException`、取消完成信号、按序释放页面与流资源，且迟到消息不会派生孤儿协程。
     */
    @Test fun cancellationReleasesWebViewAndStreamsWithoutAnIndependentWatchdog() = runBlocking {
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val input = LegacyMigrationChannel(done)
        val released = mutableListOf<String>()
        val job = launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                input.consume({ error("No message expected") }, {})
                error("Cancellation must propagate")
            } catch (error: CancellationException) {
                assertFalse(currentCoroutineContext().isActive)
                throw error
            } finally {
                input.release(
                    { released.add("page") }, { released.add("streams") },
                    Dispatchers.Unconfined, Dispatchers.Unconfined,
                )
            }
        }
        withTimeout(2_000) { job.cancelAndJoin() }
        assertTrue(done.isCancelled)
        assertTrue(job.isCancelled)
        assertEquals(listOf("page", "streams"), released)
        input.accept("late reply")
        assertTrue(job.children.none())
    }

    /**
     * 验证 `release` 在页面销毁回调抛出异常时依然保证执行底层文件流关闭回调。
     */
    @Test fun cleanupStillClosesStreamsWhenPageTeardownFails() = runBlocking {
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val input = LegacyMigrationChannel(done)
        var closed = false
        val result = runCatching {
            input.release(
                { error("simulated page shutdown") }, { closed = true },
                Dispatchers.Unconfined, Dispatchers.Unconfined,
            )
        }
        assertTrue(result.isFailure)
        assertTrue(closed)
    }

    /**
     * 验证通道超过空闲时限自动返回 `timeout` 失败，且未等待确认便连续塞入两条消息的乱序行为会被立即判定失败。
     */
    @Test fun idleAndUnexpectedMessagesCannotCompleteAnOrigin() = runBlocking {
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val input = LegacyMigrationChannel(done, 20)
        val result = withTimeout(2_000) { input.consume({ true }, {}) }
        assertFalse(result.first)
        assertTrue(result.second.orEmpty().contains("timeout"))
        val overflow = CompletableDeferred<Pair<Boolean, String?>>()
        val extra = LegacyMigrationChannel(overflow)
        extra.accept("first")
        extra.accept("second")
        assertFalse(overflow.await().first)
    }

    /**
     * 验证每块分片必须在消费端完整写入缓冲流之后才触发 `acknowledge` 请求下一块，且源列表保持原样不被破坏。
     */
    @Test fun acknowledgementOnlyFollowsACompletedWriteAndTheSourceRemainsIntact() = runBlocking {
        val source = listOf("a", "b", "done")
        val copied = ByteArrayOutputStream()
        val done = CompletableDeferred<Pair<Boolean, String?>>()
        val messages = LegacyMigrationChannel(done)
        var index = 0
        messages.accept(source.first())
        val result = messages.consume({ part ->
            if (part == "done") done.complete(true to null) else copied.write(part.toByteArray())
            true
        }) { acknowledged ->
            assertTrue(acknowledged)
            index++
            assertEquals(index, copied.size())
            messages.accept(source[index])
        }
        assertTrue(result.first)
        assertEquals("ab", copied.toString("UTF-8"))
        assertEquals(listOf("a", "b", "done"), source)
    }

    /**
     * 验证 `LegacySessionBuffer` 拒绝非正长度或超 `MAX_SESSION_CHARS` 容量，并在未填满或超出声明总长时抛出异常以阻止残缺 JSON 进入解码器。
     */
    @Test fun incompleteOrOversizedSessionBuffersNeverReachTheDecoder() {
        assertThrows(IllegalArgumentException::class.java) { LegacySessionBuffer(0) }
        assertThrows(IllegalArgumentException::class.java) {
            LegacySessionBuffer(LegacyMigrationChannel.MAX_SESSION_CHARS + 1)
        }
        val buffer = LegacySessionBuffer(5)
        buffer.append("ab")
        assertThrows(IllegalStateException::class.java) { buffer.finish() }
        assertThrows(IllegalArgumentException::class.java) { buffer.append("cdef") }
        buffer.append("cde")
        assertEquals("abcde", buffer.finish())
    }

    /**
     * 验证 `LegacyMigrationDocument` 仅允许 `http://localhost` 与 `https://localhost`，生成的 HTML 内置防嵌套、同源校验、CSP 与只读 IndexedDB 约束，并拒绝任意外部域名。
     */
    @Test fun builtInDocumentTargetsOnlyTheTwoLegacyOriginsAndReadonlyStores() {
        val nonce = "0123456789abcdef".repeat(2)
        for (origin in listOf("http://localhost", "https://localhost")) {
            assertEquals(origin + "/__nuwa_legacy_migrate__.html", LegacyMigrationDocument.target(origin))
            val html = LegacyMigrationDocument.html(origin, nonce)
            assertTrue(html.contains("window.top!==window"))
            assertTrue(html.contains("location.origin!=='" + origin + "'"))
            assertTrue(html.contains("frame-src 'none'"))
            assertTrue(html.contains("'readonly'"))
            assertFalse(html.contains("'readwrite'"))
            assertFalse(html.contains("AndroidLegacyBridge"))
        }
        assertThrows(IllegalArgumentException::class.java) {
            LegacyMigrationDocument.html("https://example.test", nonce)
        }
    }
}
