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

class ArchiveOutputTest {
    private val root = Files.createTempDirectory("nuwa-backup-check").toFile()
    private val target = File(root, "backup.zip")

    @After fun clean() { root.deleteRecursively() }

    private fun valid() = ArchiveOutput.publish(target, {}) {
        DeepSeekArchiveCodec.exportSessionsToZipStream(it, listOf(ChatSession(title = "旧记录")), cacheDirectory = root)
    }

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
