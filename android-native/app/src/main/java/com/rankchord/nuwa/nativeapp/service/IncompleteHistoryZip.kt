package com.rankchord.nuwa.nativeapp.service

import java.io.EOFException
import java.io.File
import java.io.FileOutputStream
import java.io.FilterInputStream
import java.io.InputStream
import java.util.zip.ZipException
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream

/**
 * 模块职责：缺失或截断中央目录（Central Directory）的大型受损备份 ZIP 磁盘流式重建器。
 * 调用链与依赖：当 `ZipFile` 打开失败时由 [HistoryFileReader] 调用；下游委托 [ArchiveZipWriter] 重写出带完整中央目录的新 ZIP，并利用 [ArchiveFormat.ZipLayoutScan] 同步收集布局。
 * 核心约束与容错边界：
 * 1. 全程仅复用单个 64 KiB 内存缓冲与单个可覆盖磁盘溢写临时文件 `spill`，绝不在内存中驻留所有会话 JSON 映射表。
 * 2. 完整闭合的条目由 `ZipInputStream` 自动核验本地 CRC32；仅允许旧版单文件数组 `conversations.json` 在物理 EOF 截断时写出已解压前缀（后续交由 [HistoryJsonStream] 抢救已闭合会话），任何中间 CRC 损坏或写入错误一律致命中止。
 */
internal object IncompleteHistoryZip {
    /** 追踪底层物理文件流是否已读到真实 `-1` EOF，用于区分文件尾部自然截断与流中部数据损坏。 */
    private class TruncationProbe(input: InputStream) : FilterInputStream(input) {
        var ended = false
            private set
        override fun read(): Int = super.read().also { ended = it == -1 }
        override fun read(buffer: ByteArray, offset: Int, length: Int): Int =
            super.read(buffer, offset, length).also { ended = it == -1 }
    }

    /**
     * 顺序扫描受损 [source] ZIP 的本地文件头，将可恢复的会话 JSON 与完整附件重打包写入 [output]，并返回重建后的 [ArchiveFormat.ZipLayout]。
     */
    fun recover(source: File, output: File, cache: File, checkActive: () -> Unit): ArchiveFormat.ZipLayout {
        val layout = ArchiveFormat.ZipLayoutScan()
        val spill = File.createTempFile("nuwa-recovery-", ".part", cache)
        val buffer = ByteArray(64 * 1024)
        try {
            val probe = TruncationProbe(source.inputStream().buffered(buffer.size))
            ZipInputStream(probe).use { input ->
                ArchiveZipWriter.writeTo(output.outputStream(), cache) { archive ->
                    var recovered = 0
                    while (true) {
                        checkActive()
                        val entry = try {
                            input.nextEntry ?: break
                        } catch (_: EOFException) {
                            break // Missing next local header, previous entries were closed.
                        }
                        val path = ArchivePath.normalized(entry.name)
                        val basename = path.substringAfterLast('/')
                        val legacy = basename == "conversations.json"
                        val keep = !entry.isDirectory && !path.contains("__MACOSX") &&
                            (path.endsWith(".json", ignoreCase = true) || path.contains("_files/"))
                        val limit = if (path.contains("_files/")) 64L * 1024 * 1024
                            else ArchiveFormat.MAX_SINGLE_ENTRY_BYTES
                        var truncated = false
                        var bytes = 0L
                        var filled = 0
                        var file: FileOutputStream? = null
                        try {
                            while (true) {
                                checkActive()
                                val n = try {
                                    input.read(buffer, filled, buffer.size - filled)
                                } catch (failure: ZipException) {
                                    // Some runtimes report an incomplete STORED entry as ZipException.
                                    // CRC errors, invalid data, cancellation and output failures stay fatal.
                                    if (!probe.ended || entry.method != ZipEntry.STORED ||
                                        bytes >= entry.size || failure.message?.contains("EOF", true) != true
                                    ) throw failure
                                    truncated = true
                                    break
                                } catch (_: EOFException) {
                                    truncated = true
                                    break
                                }
                                if (n < 0) break
                                check(n > 0) { "无法继续读取受损备份" }
                                bytes += n
                                check(bytes <= limit) { "受损备份中单个文件超过安全上限" }
                                if (!keep) continue
                                filled += n
                                if (filled == buffer.size) {
                                    if (file == null) file = spill.outputStream()
                                    file.write(buffer)
                                    filled = 0
                                }
                            }
                        } finally {
                            file?.close()
                        }
                        if (keep && (!truncated || legacy) && bytes > 0) {
                            val restored = ZipEntry(path)
                            archive.write(restored) { out ->
                                if (file != null) {
                                    spill.inputStream().use { body ->
                                        AttachmentPolicy.copyBounded(body, out, limit, checkActive)
                                    }
                                }
                                out.write(buffer, 0, filled)
                            }
                            if (!path.endsWith(".DS_Store")) layout.add(restored)
                            if (basename != "manifest.json" && basename != "chat_session_index.json" &&
                                path.endsWith(".json", ignoreCase = true)
                            ) recovered++
                        }
                        if (truncated) break
                    }
                    check(recovered > 0) { "压缩包不完整，未找到可恢复的对话，请重新下载完整备份" }
                }
            }
        } finally {
            spill.delete()
        }
        return layout.result()
    }
}
