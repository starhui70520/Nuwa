package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.Closeable
import java.io.File
import java.io.InputStream

/** Only copies created here can be released. Never derive a deletion path from an Intent or UI state. */
internal object HistoryInputCache {
    private const val PREFIX = "nuwa-input-"
    private const val SUFFIX = ".part"
    private val active = mutableSetOf<File>()

    class Copy internal constructor(val file: File) : Closeable {
        override fun close() = release(file)
    }

    private fun directory(cache: File) = File(cache, "imports")

    @Synchronized
    private fun create(cache: File): Copy {
        val dir = directory(cache)
        check(dir.isDirectory || dir.mkdirs()) { "无法创建导入缓存，请检查剩余空间" }
        val file = File.createTempFile(PREFIX, SUFFIX, dir)
        active.add(file)
        return Copy(file)
    }

    @Synchronized
    private fun release(file: File) {
        if (active.remove(file)) file.delete()
    }

    /** A killed process cannot run finally. Leave legacy/user files and concurrent readers alone. */
    fun removeInterrupted(cache: File) {
        val files = directory(cache).listFiles() ?: return
        for (file in files) {
            if (!file.name.startsWith(PREFIX) || !file.name.endsWith(SUFFIX)) continue
            synchronized(this) {
                if (file !in active && file.isFile) file.delete()
            }
        }
    }

    private const val MIB = 1024L * 1024
    internal const val MAX_INPUT_BYTES = 8L * 1024 * MIB
    private const val RESERVED_BYTES = 128L * MIB

    suspend fun copy(cache: File, open: () -> InputStream?): Copy = copyBounded(cache, MAX_INPUT_BYTES, open)

    internal suspend fun copyBounded(cache: File, limit: Long, open: () -> InputStream?): Copy {
        require(limit in 1L..MAX_INPUT_BYTES)
        var owned: Copy? = null
        try {
            return withContext(Dispatchers.IO) {
                val context = currentCoroutineContext()
                val result = create(cache)
                owned = result
                checkNotNull(open()) { "无法读取所选文件" }.use { input ->
                    result.file.outputStream().use { output ->
                        val buffer = ByteArray(64 * 1024)
                        val budget = minOf(limit, (cache.usableSpace - RESERVED_BYTES).coerceAtLeast(0))
                        var total = 0L
                        var nextCheck = 0L
                        while (true) {
                            context.ensureActive()
                            val n = input.read(buffer, 0, minOf(budget - total + 1L, buffer.size.toLong()).toInt())
                            if (n == -1) break
                            check(n > 0) { "无法继续读取导入文件" }
                            check(total + n <= budget) { "导入文件过大或可用空间不足，已停止读取" }
                            if (total >= nextCheck) {
                                check(cache.usableSpace >= RESERVED_BYTES + n) { "导入空间不足，已停止读取" }
                                nextCheck = total + 4 * MIB
                            }
                            output.write(buffer, 0, n)
                            total += n
                        }
                    }
                }
                context.ensureActive()
                result
            }
        } catch (failure: Throwable) {
            // Cancellation can also be delivered while returning from the IO dispatcher.
            owned?.close()
            throw failure
        }
    }
}
