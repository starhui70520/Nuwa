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

class ArchiveZipWriterTest {
    @get:Rule val temp = TemporaryFolder(File("build"))

    private fun ArchiveZipWriter.emptyEntry(id: Int) {
        write(ZipEntry("chat_sessions/$id.json").apply {
            method = ZipEntry.STORED
            size = 0
            compressedSize = 0
            crc = 0
        }) {}
    }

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
            val layout = runBlocking { DeepSeekArchiveCodec.inspectImportZip(zip) }
            assertEquals(65_536, layout.sessions)
            assertEquals(DeepSeekArchiveCodec.inspectZip(zip), layout)
            var checks = 0
            assertThrows(CancellationException::class.java) {
                DeepSeekArchiveCodec.inspectZip(zip) {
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
                val read = DeepSeekArchiveCodec.inspectZip(zip)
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
