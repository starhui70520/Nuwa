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

class HistoryInputCacheTest {
    @get:Rule val cache = TemporaryFolder()
    private val inputs get() = File(cache.root, "imports")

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
