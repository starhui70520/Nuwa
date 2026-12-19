package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.Closeable
import java.io.File
import java.io.InputStream

/**
 * 模块职责：外部 `ContentResolver` 导入流的受控私有磁盘落盘缓存与进程崩溃残留清理器。
 * 调用链与依赖：由文件选择器或外部 Intent 导入入口调用 [copy] 将不可随机寻址的 URI 流落盘为本地临时文件，再交由 [HistoryFileReader] 或 [StudioPackageCodec] 处理。
 * 核心约束与容错边界：
 * 1. 安全删除边界：仅追踪并允许删除由本对象在 `cacheDir/imports/` 下创建的 `nuwa-input-*.part` 活跃副本，绝不信任或拼接来自 Intent/UI 的外部路径做删除。
 * 2. 磁盘空间保护：最大允许拷贝 8 GiB，且实时预留 128 MiB 剩余可用空间（每累计写入 4 MiB 动态重查 `usableSpace`），防止占满应用沙盒导致 SQLite 损坏。
 * 3. 并发与崩溃安全：`active` 集合由 `@Synchronized` 保护；冷启动或新导入时 [removeInterrupted] 仅清理不在 `active` 中的上次进程强杀残留文件。
 */
internal object HistoryInputCache {
    private const val PREFIX = "nuwa-input-"
    private const val SUFFIX = ".part"
    private val active = mutableSetOf<File>()

    /** 受生命周期追踪的私有导入临时文件句柄；关闭时自动从活跃表移除并删除磁盘文件。 */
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

    /** 清理进程异常终止未执行 `finally` 而遗留在 `imports/` 目录下的非活跃 `.part` 缓存文件。 */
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

    /** 以默认 8 GiB 上限及 128 MiB 磁盘安全余量将外部输入流 [open] 拷贝为本地可随机访问临时文件。 */
    suspend fun copy(cache: File, open: () -> InputStream?): Copy = copyBounded(cache, MAX_INPUT_BYTES, open)

    /** 带显式字节上限 [limit]、协程取消响应及磁盘剩余空间周期性核查的流式落盘实现。 */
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
