package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatSession
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CancellationException
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 归档原子发布与端到端完整性校验器（`ArchiveOutput`）单元测试。
 *
 * - 模块职责：验证 `ArchiveOutput.publish` 与 `ArchiveOutput.verify` 在写出备份 ZIP 时的临时文件隔离、
 *   SHA-256 摘要复核、CRC32/条目数核验以及超过 65,535 条目的 ZIP64 大规模归档零目录加载验证。
 * - 调用链与依赖：被 `ChatViewModel` 本地备份导出链路调用，底层结合 `ArchiveZipWriter` 与 `DeepSeekArchiveCodec.verifyZipArchiveIntegrity`。
 * - 核心约束：
 *   1. 即使归档具备合法 EOCD 结束尾标，只要任一条目字节发生静默位翻转（CRC 不匹配），`publish` 必须失败且绝不替换磁盘上已有的完好备份。
 *   2. 写入或校验期间发生取消、I/O 错误、SHA-256 摘要不符、导出会话数与索引不符或尾部截断时，必须清理临时文件并保留旧备份不动。
 *   3. 超过 65,535 条目的 ZIP64 归档校验必须以流式/有界内存完成，不将完整中央目录一次性载入堆内存。
 */
class ArchiveOutputTest {
    private val root = Files.createTempDirectory("nuwa-backup-check").toFile()
    private val target = File(root, "backup.zip")

    /** 测试结束后递归清理临时备份目录。 */
    @After fun clean() { root.deleteRecursively() }

    /** 向目标路径发布一份包含单条会话的合法基准备份包。 */
    private fun valid() = ArchiveOutput.publish(target, {}) {
        DeepSeekArchiveCodec.exportSessionsToZipStream(it, listOf(ChatSession(title = "旧记录")), cacheDirectory = root)
    }

    /** 构造带有合法 EOCD 与中央目录但篡改了条目正文字节（导致 CRC32 失配）的损坏 ZIP 数据。 */
    private fun damaged(): ByteArray {
        val buffer = ByteArrayOutputStream()
        ZipOutputStream(buffer).use { output ->
            fun body(name: String, text: String) {
                val bytes = text.toByteArray()
                output.putNextEntry(ZipEntry(name).apply {
                    method = ZipEntry.STORED
                    crc = CRC32().apply { update(bytes) }.value
                    size = bytes.size.toLong()
                    compressedSize = size
                })
                output.write(bytes)
                output.closeEntry()
            }
            body("manifest.json", "{}")
            body("chat_sessions/a.json", "damage-this-body")
            body("chat_session_index.json", "[]")
        }
        val data = buffer.toByteArray()
        data[data.toString(Charsets.ISO_8859_1).indexOf("damage-this-body")] = 33
        return data
    }

    /**
     * 验证包含损坏条目但尾标合法的 ZIP 在 `ArchiveOutput.publish` 复核阶段被拦截，原有备份文件字节零改动且无临时文件残留。
     */
    @Test fun badEntryWithValidEndMarkerNeverReplacesExistingBackup() {
        assertEquals(1, valid().exportedSessions)
        val original = target.readBytes()
        val broken = damaged()
        assertTrue(runCatching {
            ArchiveOutput.publish(target, {}) {
                it.write(broken)
                ArchiveExportSummary(exportedSessions = 1)
            }
        }.isFailure)
        assertTrue(target.readBytes().contentEquals(original))
        assertEquals(listOf("backup.zip"), root.list()!!.toList())
        assertTrue(DeepSeekArchiveCodec.verifyZipArchiveIntegrity(target))
        target.writeBytes(broken)
        assertFalse(DeepSeekArchiveCodec.verifyZipArchiveIntegrity(target))
    }

    /**
     * 验证导出修订取消、存储异常、写出哈希失配、会话计数不符以及文件尾截断均被拒绝并保护既有备份。
     */
    @Test fun ioFailureStaleRevisionDigestMismatchAndTruncationAreRejected() {
        valid()
        val original = target.readBytes()
        var calls = 0
        assertTrue(runCatching {
            ArchiveOutput.publish(target, { if (++calls == 2) throw CancellationException() }) {
                it.write(original)
                ArchiveExportSummary(exportedSessions = 1)
            }
        }.exceptionOrNull() is CancellationException)
        assertTrue(runCatching { ArchiveOutput.publish(target, {}) { error("storage unavailable") } }.isFailure)
        assertTrue(runCatching { ArchiveOutput.verify(target, writtenHash = ByteArray(32)) }.isFailure)
        assertTrue(runCatching { ArchiveOutput.verify(target, ArchiveExportSummary(2)) }.isFailure)
        assertTrue(target.readBytes().contentEquals(original))
        assertEquals(listOf("backup.zip"), root.list()!!.toList())
        target.writeBytes(original.copyOf(original.size - 1))
        assertFalse(DeepSeekArchiveCodec.verifyZipArchiveIntegrity(target))
    }

    /**
     * 验证包含 65,535 条会话（总条目数 65,537，触发 ZIP64 计数扩展）的归档能够顺利通过流式写出与完整性核验。
     */
    @Test fun countOnlyZip64VerifiesWithoutLoadingTheDirectory() {
        ArchiveOutput.publish(target, {}) { out ->
            ArchiveZipWriter.writeTo(out, root) { zip ->
                zip.write(ZipEntry("manifest.json")) { it.write(1) }
                repeat(65_535) { i ->
                    zip.write(ZipEntry("chat_sessions/$i.json")) { it.write(2) }
                }
                zip.write(ZipEntry("chat_session_index.json")) { it.write(3) }
            }
            ArchiveExportSummary(exportedSessions = 65_535)
        }
        assertTrue(target.length() > 65_535)
    }
}
