package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * 历史记录导入输入流临时缓存（`HistoryInputCache`）单元测试。
 *
 * - 模块职责：验证 `HistoryInputCache.copy`、`copyBounded` 与 `removeInterrupted` 在将外部 SAF `Uri` 流落地为本地可随机访问临时文件时的并发隔离、
 *   源文件保护、异常/取消零残留回滚以及有界流超限首字节熔断。
 * - 调用链与依赖：被 `ChatViewModel` 历史备份导入及工坊包导入调用，为下游 `HistoryFileReader` / `ZipFile` 提供稳定的私有文件句柄。
 * - 核心约束：
 *   1. 并发重叠执行的多次 `copy` 生成各自独立的缓存文件，关闭其一不影响其他活跃副本且绝不删除外部原始文件；`removeInterrupted` 仅清扫遗留的 `nuwa-input-*.part` 半成品。
 *   2. ContentProvider 返回 `null`、打开抛异常、中途读取失败或协程取消时，必须确保关闭源输入流并立即删除半成品临时文件。
 *   3. `copyBounded` 在未知长度流超出预算的第 1 个字节（`limit + 1`）处立即停止读取并回滚删除临时文件。
 */
class HistoryInputCacheTest {
    @get:Rule val cache = TemporaryFolder()
    private val inputs get() = File(cache.root, "imports")

    /**
     * 验证两个重叠打开的导入缓存副本各自独立且不受 `removeInterrupted` 清扫影响，`close()` 仅回收自身临时文件而不触碰原始备份与其他非 `.part` 文件。
     */
    @Test
    fun overlappingCopiesSurviveSweepAndCannotDeleteOriginal() = runBlocking {
        val bytes = ByteArray(1024 * 1024 + 11) { (it % 127).toByte() }
        val original = cache.newFile("backup.zip").apply { writeBytes(bytes) }
        HistoryInputCache.copy(cache.root) { original.inputStream() }.use { first ->
            HistoryInputCache.copy(cache.root) { original.inputStream() }.use { second ->
                val stale = File(inputs, "nuwa-input-1234.part").apply { writeText("interrupted") }
                val older = File(inputs, "1234_other.zip").apply { writeText("other") }
                HistoryInputCache.removeInterrupted(cache.root)
                assertFalse(stale.exists())
                assertTrue(older.exists())
                assertTrue(first.file != second.file)
                assertArrayEquals(bytes, first.file.readBytes())
                assertArrayEquals(bytes, second.file.readBytes())
                first.close()
                assertFalse(first.file.exists())
                assertTrue(second.file.isFile)
            }
        }
        assertArrayEquals(bytes, original.readBytes())
        assertEquals(listOf("1234_other.zip"), inputs.list()?.toList())
    }

    /**
     * 验证输入源为空、打开失败或写出首块后二次读取抛出 `IOException` 时，导入目录零残留文件。
     */
    @Test
    fun providerFailureAfterPartialWriteDoesNotLeaveAFile() = runBlocking {
        for (source in listOf<() -> InputStream?>(
            { null },
            { throw IOException("open failed") },
            { object : InputStream() {
                private var first = true
                override fun read() = error("unexpected byte read")
                override fun read(b: ByteArray, off: Int, len: Int): Int {
                    if (!first) throw IOException("read failed")
                    first = false
                    return len
                }
            } },
        )) {
            val failure = runCatching { HistoryInputCache.copy(cache.root, source) }.exceptionOrNull()
            assertTrue(failure is IOException || failure is IllegalStateException)
            assertEquals(0, inputs.list()?.size)
        }
    }

    /**
     * 验证流拷贝阻塞读取期间协程被取消时，源 `InputStream.close()` 必被调用且不向调用方发布或残留任何部分文件。
     */
    @Test
    fun cancellationClosesSourceAndRemovesPartialCopy() = runBlocking {
        val entered = CompletableDeferred<Unit>()
        val resume = CountDownLatch(1)
        var closed = false
        val job = launch {
            HistoryInputCache.copy(cache.root) {
                object : InputStream() {
                    override fun read() = error("unexpected byte read")
                    override fun read(b: ByteArray, off: Int, len: Int): Int {
                        entered.complete(Unit)
                        check(resume.await(10, TimeUnit.SECONDS))
                        return len
                    }
                    override fun close() { closed = true }
                }
            }.use { error("a cancelled copy must not be published") }
        }
        entered.await()
        job.cancel(CancellationException("cancel test"))
        resume.countDown()
        job.join()
        assertTrue(job.isCancelled)
        assertTrue(closed)
        assertEquals(0, inputs.list()?.size)
    }

    /**
     * 验证 `copyBounded` 在 `available() == 0` 的输入流超过 `1024` 字节上限时精确读取到第 `1025` 字节即抛错并清空临时文件，而恰好 `1024` 字节则正常通过。
     */
    @Test fun streamingBudgetStopsAtTheFirstExcessByteAndRollsBack() = kotlinx.coroutines.runBlocking {
        val input = object : java.io.ByteArrayInputStream(ByteArray(8000)) {
            override fun available() = 0
            fun consumed() = pos
        }
        val error = runCatching { HistoryInputCache.copyBounded(cache.root, 1024) { input } }.exceptionOrNull()
        org.junit.Assert.assertTrue(error is IllegalStateException)
        org.junit.Assert.assertEquals(1025, input.consumed())
        org.junit.Assert.assertTrue(File(cache.root, "imports").listFiles().orEmpty().isEmpty())
        HistoryInputCache.copyBounded(cache.root, 1024) { ByteArray(1024).inputStream() }.use {
            org.junit.Assert.assertEquals(1024L, it.file.length())
        }
    }
}
