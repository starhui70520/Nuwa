package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource
import java.io.File
import java.util.UUID
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipOutputStream
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

/** All input archives are synthetic. Neither real attachments nor the application DB are touched. */
@RunWith(AndroidJUnit4::class)
class ArchiveInteropDeviceTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext
    private val sandbox = File(context.cacheDir, "archive-test-${UUID.randomUUID()}").apply { check(mkdir()) }
    private val names = mutableListOf<String>()
    private val sid = "343dfefa-1f23-491b-9c60-0e090bd8f901"

    @After fun clean() {
        names.forEach { context.deleteDatabase(it) }
        sandbox.deleteRecursively()
    }

    private fun asset(name: String) = File(sandbox, name).also { target ->
        instrumentation.context.assets.open("backup_v3/$name").use { src ->
            target.outputStream().use { src.copyTo(it) }
        }
    }

    private class Destination(val store: ChatDatabase, val files: AttachmentStore, val root: File) {
        fun load(input: File): ImportedHistory = runBlocking {
            var result: ImportedHistory? = null
            HistoryImportSource.withFile(input, root, files, { _, _ -> }) { source ->
                result = HistoryImportWriter(store).write(source, null, emptySet(), {}) { it }
            }
            checkNotNull(result)
        }
    }

    private fun target(test: Destination.() -> Unit) {
        val name = "interop-${UUID.randomUUID()}.db"
        names += name
        val files = AttachmentStore(context).inImportDirectory(File(sandbox, name))
        val db = ChatDatabase(context, name)
        try {
            Destination(db, files, sandbox).test()
            assertTrue(db.readableDatabase.isDatabaseIntegrityOk)
        } finally {
            db.close()
        }
    }

    @Test fun importsAllWritersAndSeparatesPrivateBackupFromShare() {
        for (writer in listOf("v3", "android-full", "harmony-full", "ios-full", "web-full")) target {
            val backup = asset("$writer.zip")
            assertEquals(writer, 1, load(backup).outcome.addedCount)
            val session = checkNotNull(store.loadSession(sid))
            val visible = session.visibleMessages()
            assertEquals(writer, 8, visible.size)
            val span = checkNotNull(session.compactions).single()
            assertEquals(visible[0].id, span.startMessageId)
            assertEquals(visible[3].id, span.endMessageId)
            assertTrue(span.summary.contains("PINE-91"))
            assertEquals(true, session.autoCompact)
            assertEquals(1767323045987L, session.createdAt)
            val docs = visible.first().files
            assertEquals(2, docs.size)
            val doc = docs.single { !it.isImage }
            assertTrue(doc.excludeFromMemory)
            assertTrue(checkNotNull(files.localFile(doc)).readText().contains("PINE-91"))
            assertEquals(68L, checkNotNull(files.localFile(docs.single { it.isImage })).length())
            assertTrue(docs.all { it.serverId == null && it.serverIdScope == null })
            val original = store.searchJournal.page(0)
            assertEquals(1, load(backup).outcome.skippedCount)
            assertEquals(original, store.searchJournal.page(0))
            if (writer == "v3") for (full in listOf(false, true)) {
                val out = File(sandbox, "android-$full.zip")
                val result = out.outputStream().use { stream ->
                    DeepSeekArchiveCodec.exportSessionsToZipStream(stream, listOf(session), files, sandbox, full)
                }
                assertEquals(if (full) 2 else 1, result.exportedAttachments)
                ZipFile(out).use { zip ->
                    val json = zip.getInputStream(zip.getEntry("chat_sessions/$sid.json")).bufferedReader().readText()
                    assertEquals(full, json.contains("nuwa_compactions"))
                    assertEquals(full, zip.entries().asSequence().any { it.name.endsWith(".txt") })
                    assertFalse(json.contains(doc.localFileName!!))
                }
                if (full) {
                    assertEquals(1, load(out).outcome.skippedCount)
                    if (context.packageName == "com.rankchord.nuwa.scalelab" &&
                        InstrumentationRegistry.getArguments().getString("saveFixture") == "yes"
                    ) out.copyTo(File(context.cacheDir, "android-full.zip"), overwrite = true)
                }
            }
        }
    }

    @Test fun missingDeclaredBytesAbortButLegacyMetadataAndInvalidSummariesAreHandled() {
        target {
            assertTrue(runCatching { load(asset("missing.zip")) }.isFailure)
            assertEquals(0, store.catalog.count())
            assertTrue(files.storedFileNames().isEmpty())
            assertFalse(store.searchJournal.hasPending())
            assertEquals(1, load(asset("legacy.zip")).outcome.addedCount)
            val local = checkNotNull(store.loadSession(sid))
            assertNull(local.messages.first().files.first().localFileName)
            assertEquals(1, load(asset("v3.zip")).outcome.updatedCount)
            val richer = checkNotNull(store.loadSession(sid))
            assertNotNull(files.localFile(richer.messages.first().files.first()))
            assertEquals(local.messages.first().id, richer.compactions!!.single().startMessageId)
        }
        target {
            assertEquals(1, load(asset("bad-span.zip")).outcome.addedCount)
            assertTrue(checkNotNull(store.loadSession(sid)).compactions.isNullOrEmpty())
        }
    }

    @Test fun windowsPathsAndTruncatedStoredTailPreserveEarlierDataButNeverIgnoreBadCrc() {
        val source = asset("v3.zip")
        val copy = File(sandbox, "repacked.zip")
        ZipFile(source).use { zip ->
            ZipOutputStream(copy.outputStream()).use { out ->
                for (entry in zip.entries()) {
                    val bytes = zip.getInputStream(entry).use { it.readBytes() }
                    out.putNextEntry(ZipEntry(entry.name.replace('/', '\\')).apply {
                        method = ZipEntry.STORED
                        size = bytes.size.toLong()
                        compressedSize = size
                        crc = CRC32().apply { update(bytes) }.value
                    })
                    out.write(bytes)
                    out.closeEntry()
                }
            }
        }
        target {
            assertEquals(1, load(copy).outcome.addedCount)
            assertEquals(2, files.storedFileNames().size)
        }
        val bytes = copy.readBytes()
        val text = bytes.toString(Charsets.ISO_8859_1)
        val cut = text.lastIndexOf("PNG\r\n")
        check(cut > 0)
        val damaged = File(sandbox, "partial.zip")
        damaged.writeBytes(bytes.copyOf(cut + 12))
        target {
            assertEquals(1, load(damaged).outcome.addedCount)
            val docs = checkNotNull(store.loadSession(sid)).visibleMessages().first().files
            assertEquals(1, files.storedFileNames().size)
            assertNotNull(files.localFile(docs.first { !it.isImage }))
            assertNull(docs.first { it.isImage }.localFileName)
        }
        val invalid = bytes.copyOf(cut + 67).apply { this[cut + 5] = 0 }
        damaged.writeBytes(invalid)
        target {
            assertTrue(runCatching { load(damaged) }.isFailure)
            assertEquals(0, store.catalog.count())
            assertTrue(files.storedFileNames().isEmpty())
        }
    }

    @Test fun incompleteChineseAtPhysicalEofRecoversCompleteRecordsOnly() {
        val prefix = """[{"id":"$sid","title":"完成","messages":[]},{"title":"""".toByteArray()
        for (n in 1..2) target {
            val input = File(sandbox, "cut-$n.json")
            input.outputStream().use { out ->
                out.write(prefix)
                val block = ByteArray(4096) { 65 }
                repeat(260) { out.write(block) }
                out.write("字".toByteArray(), 0, n)
            }
            assertEquals(1, load(input).outcome.addedCount)
            assertEquals("完成", store.loadSession(sid)?.title)
        }
    }
}
