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

    suspend fun copy(cache: File, open: () -> InputStream?): Copy {
        var owned: Copy? = null
        try {
            return withContext(Dispatchers.IO) {
                val context = currentCoroutineContext()
                val result = create(cache)
                owned = result
                checkNotNull(open()) { "无法读取所选文件" }.use { input ->
                    result.file.outputStream().use { output ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            context.ensureActive()
                            val n = input.read(buffer)
                            if (n == -1) break
                            check(n > 0) { "无法继续读取导入文件" }
                            output.write(buffer, 0, n)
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
