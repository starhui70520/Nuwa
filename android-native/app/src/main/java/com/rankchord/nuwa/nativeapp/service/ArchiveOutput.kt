package com.rankchord.nuwa.nativeapp.service

import java.io.File
import java.io.FileOutputStream
import java.io.FilterOutputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.DigestInputStream
import java.security.DigestOutputStream
import java.security.MessageDigest
import java.util.zip.ZipInputStream

/**
 * 模块职责：本地备份 ZIP 的原子落盘发布与全量回读完整性校验器。
 * 调用链与依赖：由本地自动备份/手动备份写出流程及 [DeepSeekArchiveCodec.verifyZipArchiveIntegrity] 调用；依赖 [ArchiveFormat.isSessionPath]。
 * 核心约束与容错边界：
 * 1. 同目录临时文件写入 + `fd.sync()` 刷盘 + 全量回读 SHA-256 与 EOCD/ZIP64 尾部魔数核验通过后，才以 `ATOMIC_MOVE` 替换目标文件，保证旧备份绝不被半截导出破坏。
 * 2. 校验阶段采用单趟 `ZipInputStream` 配合固定 64 KiB 缓冲排空每个条目（触发 JDK 校验 CRC32 与解压长度）并继续读完中央目录以比对全文件 SHA-256，避免 `ZipFile` 驻留巨型目录表。
 */
internal object ArchiveOutput {
    /**
     * 在 [target] 所在文件系统的同级临时文件中执行 [encode] 编码，刷盘并完成 [verify] 全量核验后原子替换至 [target]。
     *
     * @param checkCurrent 周期性取消/世代检查回调，若当前备份任务已被新任务取代则抛异常中止发布。
     */
    fun publish(
        target: File,
        checkCurrent: () -> Unit,
        encode: (OutputStream) -> ArchiveExportSummary,
    ): ArchiveExportSummary {
        val parent = checkNotNull(target.parentFile)
        check(parent.isDirectory || parent.mkdirs())
        val temp = File.createTempFile("nuwa-archive-", ".tmp", parent)
        try {
            checkCurrent()
            val digest = MessageDigest.getInstance("SHA-256")
            val summary = FileOutputStream(temp).use { file ->
                // The ZIP encoder closes its wrapper. Keep the descriptor open for sync().
                val sink = object : FilterOutputStream(file) {
                    override fun write(bytes: ByteArray, offset: Int, length: Int) = out.write(bytes, offset, length)
                    override fun close() = flush()
                }
                val result = DigestOutputStream(sink, digest).use(encode)
                check(result.exportedSessions > 0) { "没有可完整导出的对话，原备份已保留" }
                file.fd.sync()
                result
            }
            verify(temp, summary, digest.digest(), checkCurrent)
            checkCurrent()
            Files.move(temp.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            return summary
        } finally {
            if (temp.exists()) temp.delete()
        }
    }

    /**
     * 以恒定 O(1) 内存单趟顺序读取并核验备份 ZIP：校验每个条目的流式 CRC、汇总条目计数、全文件 SHA-256（若提供 [writtenHash]）
     * 以及文件物理尾部的标准 EOCD（`0x504b0506`）与超 65535 条目时的 ZIP64 EOCD/Locator 结构。
     */
    fun verify(
        file: File,
        expected: ArchiveExportSummary? = null,
        writtenHash: ByteArray? = null,
        checkCurrent: () -> Unit = {},
    ) {
        var entries = 0L
        var bodies = 0
        var images = 0
        var manifests = 0
        var indices = 0
        val hash = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(64 * 1024)
        val input = DigestInputStream(file.inputStream(), hash).buffered(buffer.size)
        ZipInputStream(input).use { zip ->
            while (true) {
                if (entries % 256L == 0L) checkCurrent()
                val item = zip.nextEntry ?: break
                when {
                    item.name == "manifest.json" -> manifests++
                    item.name == "chat_session_index.json" -> indices++
                    ArchiveFormat.isSessionPath(item.name) -> bodies++
                    else -> images++
                }
                // Explicitly read up to the entry boundary so the platform checks the
                // data descriptor, uncompressed length and CRC, even for unsampled rows.
                while (zip.read(buffer) >= 0) { /* drain */ }
                zip.closeEntry()
                entries++
            }
            // ZipInputStream stops before the central directory. Include it and both
            // ZIP64 trailers in the read-back digest without allocating the directory.
            while (input.read(buffer) >= 0) checkCurrent()
        }
        if (writtenHash != null) check(MessageDigest.isEqual(writtenHash, hash.digest())) { "导出内容校验失败" }
        check(manifests == 1 && indices == 1 && bodies > 0) { "备份目录不完整" }
        if (expected != null) {
            check(expected.exportedSessions == bodies && expected.exportedAttachments == images) { "备份条目数量不符" }
        }
        // Our encoder writes no archive comment. Check the actual trailer, not a matching
        // byte sequence in a compressed stream. Ordinary and count-only ZIP64 share this tail.
        RandomAccessFile(file, "r").use { reader ->
            val end = reader.length() - 22
            check(end >= 0)
            reader.seek(end)
            check(reader.readInt() == 0x504b0506 && reader.readInt() == 0)
            val count = minOf(entries, 65535L).toInt()
            repeat(2) { check(java.lang.Short.reverseBytes(reader.readShort()).toInt() and 0xffff == count) }
            if (entries >= 65535L) {
                reader.seek(end - 20)
                check(reader.readInt() == 0x504b0607 && reader.readInt() == 0)
                val offset = java.lang.Long.reverseBytes(reader.readLong())
                check(offset in 0..(end - 76))
                reader.seek(offset)
                check(reader.readInt() == 0x504b0606)
                reader.seek(offset + 24)
                repeat(2) { check(java.lang.Long.reverseBytes(reader.readLong()) == entries) }
            }
        }
    }
}
