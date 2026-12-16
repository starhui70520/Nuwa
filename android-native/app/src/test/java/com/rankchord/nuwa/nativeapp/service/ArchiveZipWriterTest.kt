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
