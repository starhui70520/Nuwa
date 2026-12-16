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

/** Publish only a complete, readable backup. Temporary and final files share one filesystem. */
internal object ArchiveOutput {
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

    /** One linear pass and a fixed-size buffer. Opening every entry in a ZipFile would retain a full directory. */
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
                    DeepSeekArchiveCodec.isSessionPath(item.name) -> bodies++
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
