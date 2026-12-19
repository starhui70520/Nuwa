package com.rankchord.nuwa.nativeapp.service

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.io.RandomAccessFile
import java.util.concurrent.CancellationException
import java.util.zip.ZipEntry
import java.util.zip.ZipException
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * 低内存外存溢写 ZIP64 归档写入器与残损归档恢复测试套件（`ArchiveZipWriterTest`）。
 *
 * - 模块职责：验证 `ArchiveZipWriter` 在超过 65,535 条目的 ZIP64 写出、外存目录暂存分片去重、取消/写入异常缓存清理、
 *   暂存目录防篡改校验，以及 `IncompleteHistoryZip.recover` 与 `ArchiveFormat.inspectZip` 在缺失中央目录时的根目录布局推导一致性。
 * - 调用链与依赖：支撑 `ArchiveOutput` / `DeepSeekArchiveCodec` 的流式备份写出，以及 `HistoryFileReader` 的截断 ZIP 恢复链路。
 * - 核心约束：
 *   1. 当条目数达到 65,536（超出 16-bit 65,535 上限）且包含 UTF-8 多字节文件名时，随机访问（`ZipFile`）与顺序流（`ZipInputStream`）读取顺序及偏移必须完全一致。
 *   2. 即使条目过多导致目录元数据溢写至多个磁盘分片（Spilled Runs），重复条目路径也必须被检测并抛出 `ZipException`。
 *   3. 磁盘暂存目录文件一旦在合并写出前遭外部字节篡改，必须抛出 `IOException` 阻止生成损坏备份，且所有成功/失败出口均清空缓存目录。
 */
class ArchiveZipWriterTest {
    @get:Rule val temp = TemporaryFolder(File("build"))

    /** 向 `ArchiveZipWriter` 写入一条 0 字节 `STORED` 模式测试会话条目以快速构造海量目录项。 */
    private fun ArchiveZipWriter.emptyEntry(id: Int) {
        write(ZipEntry("chat_sessions/$id.json").apply {
            method = ZipEntry.STORED
            size = 0
            compressedSize = 0
            crc = 0
        }) {}
    }

    /**
     * 验证写出 65,536 个条目（含尾部 Unicode 文件名与 Emoji 正文）时正确生成 ZIP64 目录结构，同时兼容 `ZipFile`、`ZipInputStream` 与可取消的目录扫描。
     */
    @Test
    fun zip64CountPreservesOrderAndOffsetsForRandomAndSequentialReaders() {
        val file = temp.newFile()
        val cache = temp.newFolder()
        val lastName = "chat_sessions/尾部_✈.json"
        val lastBody = "文字与符号🎉".toByteArray()
        ArchiveZipWriter.writeTo(file.outputStream(), cache) { zip ->
            repeat(65_535) { zip.emptyEntry(it) }
            zip.write(ZipEntry(lastName)) { it.write(lastBody) }
        }
        assertTrue(cache.listFiles()!!.isEmpty())
        ZipFile(file).use { zip ->
            assertEquals(65_536, zip.size())
            val layout = runBlocking { ArchiveFormat.inspectImportZip(zip) }
            assertEquals(65_536, layout.sessions)
            assertEquals(ArchiveFormat.inspectZip(zip), layout)
            var checks = 0
            assertThrows(CancellationException::class.java) {
                ArchiveFormat.inspectZip(zip) {
                    if (++checks == 2) throw CancellationException("cancel directory scan")
                }
            }
            assertEquals(2, checks)
            assertEquals("chat_sessions/0.json", zip.entries().nextElement().name)
            assertArrayEquals(lastBody, zip.getInputStream(zip.getEntry(lastName)).use { it.readBytes() })
        }
        ZipInputStream(file.inputStream().buffered()).use { stream ->
            repeat(65_535) { assertEquals("chat_sessions/$it.json", stream.nextEntry.name) }
            assertEquals(lastName, stream.nextEntry.name)
            assertArrayEquals(lastBody, stream.readBytes())
            assertNull(stream.nextEntry)
        }
    }

    /**
     * 验证截掉末尾 22 字节 EOCD 的多种目录嵌套归档（根目录、嵌套 `chat_sessions/`、旧版 `conversations.json`、中文外层目录及 `.DS_Store` 杂项）经 `IncompleteHistoryZip.recover` 重建后，推导出的根前缀与完整目录扫描完全一致。
     */
    @Test
    fun recoveredLayoutMatchesTheDirectoryWhenTheLastEntryDeterminesTheRoot() {
        val cache = temp.newFolder()
        fun checkLayout(prefix: String, count: Int, vararg names: String) {
            val damaged = temp.newFile()
            val rebuilt = temp.newFile()
            ArchiveZipWriter.writeTo(damaged.outputStream(), cache) { zip ->
                for (name in names) zip.write(ZipEntry(name)) { it.write("[]".toByteArray()) }
                zip.write(ZipEntry("chat_sessions/a_files/.DS_Store")) { it.write(1) }
            }
            RandomAccessFile(damaged, "rw").use { it.setLength(it.length() - 22) }
            val saved = IncompleteHistoryZip.recover(damaged, rebuilt, cache) {}
            assertEquals(prefix, saved.prefix)
            assertEquals(count, saved.sessions)
            assertEquals(names.size, saved.files)
            ZipFile(rebuilt).use { zip ->
                val read = ArchiveFormat.inspectZip(zip)
                assertEquals(read.copy(legacy = null, index = null), saved.copy(legacy = null, index = null))
                for ((expected, actual) in listOf(read.legacy to saved.legacy, read.index to saved.index)) {
                    assertEquals(expected?.name, actual?.name)
                    assertEquals(expected?.size, actual?.size)
                    assertEquals(expected?.crc, actual?.crc)
                    if (actual != null) assertArrayEquals("[]".toByteArray(), zip.getInputStream(actual).use { it.readBytes() })
                }
            }
            assertTrue(cache.listFiles()!!.isEmpty())
        }
        checkLayout("", 2, "chat_sessions/a.json", "chat_sessions/b.json")
        checkLayout("chat_sessions/", 1, "chat_sessions/chat_session_index.json", "chat_sessions/chat_sessions/a.json")
        checkLayout("chat_sessions/", 0, "chat_sessions/notes.json", "chat_sessions/conversations.json")
        checkLayout("", 1, "folder/chat_sessions/a.json", "chat_sessions/b.json")
        checkLayout("备份/", 1, "备份/manifest.json", "备份/chat_sessions/a.json", "备份/chat_session_index.json")
    }

    /**
     * 验证在不同规模（3,000 / 20,000 / 35,000 条，跨越外存溢写分片边界）下注入重复路径均抛出 `ZipException` 并彻底清理临时文件。
     */
    @Test
    fun duplicatePathsAreRejectedEvenInDifferentSpilledRuns() {
        val cache = temp.newFolder()
        for (count in listOf(3_000, 20_000, 35_000)) {
            assertThrows(ZipException::class.java) {
                ArchiveZipWriter.writeTo(temp.newFile().outputStream(), cache) { zip ->
                    repeat(count) { zip.emptyEntry(it) }
                    zip.emptyEntry(0)
                }
            }
            assertTrue(cache.listFiles()!!.isEmpty())
        }
    }

    /**
     * 验证在已产生外存目录分片后遭遇协程取消或中央目录写出 `IOException` 时，所有临时分片文件均被自动清理。
     */
    @Test
    fun interruptedExportAndFailedDirectoryWriteCleanUpCache() {
        val cache = temp.newFolder()
        val sink = object : OutputStream() {
            var fail = false
            override fun write(b: Int) {
                if (fail) throw IOException("full")
            }
        }
        assertThrows(CancellationException::class.java) {
            ArchiveZipWriter.writeTo(sink, cache) { zip ->
                repeat(20_000) { zip.emptyEntry(it) }
                assertTrue(cache.listFiles()!!.isNotEmpty())
                throw CancellationException()
            }
        }
        assertTrue(cache.listFiles()!!.isEmpty())
        assertThrows(IOException::class.java) {
            ArchiveZipWriter.writeTo(sink, cache) { zip ->
                repeat(3_000) { zip.emptyEntry(it) }
                sink.fail = true
            }
        }
        assertTrue(cache.listFiles()!!.isEmpty())
    }

    /**
     * 验证外存暂存的中央目录分片文件若被篡改，回读校验会立即抛出 `IOException` 并清理现场，绝不产出损坏备份包。
     */
    @Test
    fun alteredDirectorySpoolCannotProduceASuccessfulBackup() {
        val cache = temp.newFolder()
        val out = ByteArrayOutputStream()
        assertThrows(IOException::class.java) {
            ArchiveZipWriter.writeTo(out, cache) { zip ->
                repeat(3_000) { zip.emptyEntry(it) }
                RandomAccessFile(cache.listFiles()!!.single(), "rw").use { it.write(0) }
            }
        }
        assertTrue(cache.listFiles()!!.isEmpty())
    }
}
