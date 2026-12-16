package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.service.ArchiveSessionIdentity
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.HistoryFileReader
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource
import com.rankchord.nuwa.nativeapp.service.HistoryJsonStream
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import java.io.File
import java.util.UUID
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Every test owns its database, staging directory, images and generated archive. */
@RunWith(AndroidJUnit4::class)
class HistoryImportWriterDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "history-import-" + UUID.randomUUID()
    private val store = ChatDatabase(context, "$name.db")
    private val writer = HistoryImportWriter(store)
    private val sandbox = File(context.cacheDir, name).apply { check(mkdir()) }
    private val images = AttachmentStore(context).inImportDirectory(File(sandbox, "images"))
    private val body = byteArrayOf(1, 2, 3, 4)
    private val imageEntry = "chat_sessions/scale-10_files/a.jpg"

    @After
    fun close() {
        store.close()
        context.deleteDatabase("$name.db")
        sandbox.deleteRecursively()
    }

    private fun row(id: String, body: String = "问题 $id") = ChatSession(
        id = id, title = "文库$id", createdAt = 1, updatedAt = 2, rootMessageId = "q",
        messages = listOf(ChatMessage(id = "q", role = "user", content = body, createdAt = 1)),
    )

    private fun write(source: HistoryImportSource, active: ChatSession? = null, check: () -> Unit = {}) =
        writer.write(source, active, setOf("local"), check) { it }

    private fun verifyEmpty() {
        assertEquals(0, store.catalog.count())
        assertFalse(store.searchJournal.hasPending())
        assertTrue(store.readableDatabase.isDatabaseIntegrityOk)
        assertTrue(images.storedFileNames().isEmpty())
        assertTrue(images.filesDirectory.listFiles().orEmpty().isEmpty())
        assertTrue(sandbox.listFiles().orEmpty().none { it.name.startsWith("nuwa-zip-directory-") })
    }

    @Test
    fun partialBatchAndFailurePreparingUiAreInvisibleEvenAfterReopen() {
        val local = row("local")
        store.saveSession(local, false)
        val ticket = store.searchJournal.page(0)
        val items = (1..270).map { row("partial-$it") }
        for (failure in listOf("source", "metadata", "count", "publication", "cancel")) {
            var sawFirstBatch = false
            val source = HistoryImportSource(if (failure == "count") 271 else 270) { accept ->
                items.forEachIndexed { i, chat ->
                    if (i == 200) {
                        sawFirstBatch = store.catalog.count() > 1
                        if (failure == "source") error("read")
                    }
                    accept(if (failure == "metadata" && i == 269) chat.metadataOnly() else chat)
                }
            }
            val result = runCatching {
                writer.write(source, null, setOf("local"), {
                    if (failure == "cancel" && store.catalog.count() > 1) throw CancellationException()
                }) {
                    if (failure == "publication") error("render")
                }
            }
            assertTrue(failure, sawFirstBatch)
            assertTrue(failure, result.isFailure)
            if (failure == "cancel") assertTrue(result.exceptionOrNull() is CancellationException)
            assertEquals(ticket, store.searchJournal.page(0))
            assertEquals(1, store.catalog.count())
            assertNull(store.loadSession("partial-1"))
        }
        store.close()
        ChatDatabase(context, "$name.db").use { reopened ->
            assertEquals(1, reopened.prepareCatalog())
            assertEquals(ticket, reopened.searchJournal.page(0))
            assertEquals(local.title, reopened.loadSession("local")?.title)
            assertNull(reopened.loadSession("partial-2"))
        }
    }

    @Test
    fun identicalDivergencesWithDifferentParentsSurviveBatchingAndRename() {
        val count = 267
        val originals = (1..count).map { row("parent-$it", "原始").copy(title = "同题") }
        val incoming = HistoryImportSource.of(originals.map { row(it.id, "远端").copy(title = it.title) })
        write(HistoryImportSource.of(originals))
        val first = write(incoming)
        assertEquals(count, first.outcome.branchedCount)
        assertEquals(2 * count, store.catalog.count())
        val id = checkNotNull(first.outcome.focusSessionId)
        store.saveSession(checkNotNull(store.loadSession(id)).copy(title = "已重命名"), false)
        val tickets = store.searchJournal.page(0)
        val second = write(incoming)
        assertEquals(count, second.outcome.skippedCount)
        assertEquals(0, second.outcome.totalChanged)
        assertEquals(2 * count, store.catalog.count())
        assertEquals("已重命名", store.loadSession(id)?.title)
        assertEquals(tickets, store.searchJournal.page(0))
    }

    @Test
    fun activeExtensionAndDivergenceRemainIdempotentAcrossBatchBoundaries() {
        val active = row("local").copy(isPinned = true, pinnedAt = 1)
        store.saveSession(active, false)
        val response = ChatMessage(id = "a", role = "assistant", parentId = "q", content = "追加", createdAt = 2)
        val extended = active.copy(messages = active.messages + response, isPinned = false)
        val branch = row("local", "另一段内容")
        val padding = (1..130).map { row("padding-$it") }
        val source = HistoryImportSource.of(listOf(extended) + padding + branch + padding + branch)
        val first = write(source, active)
        assertEquals(130, first.outcome.addedCount)
        assertEquals(1, first.outcome.updatedCount)
        assertEquals(1, first.outcome.branchedCount)
        assertEquals(131, first.outcome.skippedCount)
        assertTrue(checkNotNull(first.active).isPinned)
        assertEquals(2, first.active!!.messages.size)
        assertTrue(first.summaries.getValue("local").title.startsWith("N分支·"))
        assertTrue(first.summaries.getValue(checkNotNull(first.outcome.focusSessionId)).title.startsWith("D分支·"))
        assertEquals(132, store.catalog.count())
        val ticket = store.searchJournal.page(0)
        val again = write(source, first.active)
        assertEquals(0, again.outcome.totalChanged)
        assertEquals(source.count, again.outcome.skippedCount)
        assertEquals(ticket, store.searchJournal.page(0))
        assertEquals(132, store.catalog.count())
    }

    private fun zip(
        rows: Int = 270,
        damage: Boolean = false,
        attach: Boolean = true,
        index: String? = null,
        lastId: String? = null,
    ): File {
        val archive = File(sandbox, "sample.zip")
        // The production reader orders by path, not by the integer or ZIP insertion order.
        val last = (1..rows).maxBy { "scale-$it.json" }
        val finalBody = """{"id":"${lastId ?: "scale-$last"}","title":"last $rows","messages":[]}"""
        ZipOutputStream(archive.outputStream().buffered()).use { output ->
            fun entry(name: String, data: ByteArray) {
                output.putNextEntry(ZipEntry(name).apply {
                    method = ZipEntry.STORED
                    size = data.size.toLong()
                    compressedSize = size
                    crc = CRC32().apply { update(data) }.value
                })
                output.write(data)
                output.closeEntry()
            }
            entry("manifest.json", """{"export_format_version":3}""".toByteArray())
            if (index != null) entry("chat_session_index.json", index.toByteArray())
            val files = """{"type":"FILE","files":[{"file_name":"a.jpg","is_image":true,"export_path":"$imageEntry"}]}"""
            for (n in 1..rows) {
                val messages = if (n == 10) """{"id":1,"role":"USER","fragments":[$files]}""" else ""
                val data = if (n == last) finalBody else """{"id":"scale-$n","title":"s$n","messages":[$messages]}"""
                entry("chat_sessions/scale-$n.json", data.toByteArray())
            }
            if (attach) entry(imageEntry, body)
            entry("chat_sessions/scale-10_files/unreferenced.jpg", byteArrayOf(0, 3, 5))
        }
        if (damage) {
            // Change a late entry without changing its length or any directory CRC.
            val bytes = archive.readBytes()
            val location = bytes.toString(Charsets.ISO_8859_1).indexOf("last $rows")
            check(location > 0)
            bytes[location] = 'L'.code.toByte()
            archive.writeBytes(bytes)
        }
        return archive
    }

    private fun fromZip(archive: File, check: () -> Unit = {}): ImportedHistory = runBlocking {
        var result: ImportedHistory? = null
        HistoryFileReader.withFile(archive, sandbox, images, { _, _ -> }) { result = write(it, check = check) }
        checkNotNull(result)
    }

    @Test
    fun emptyLegacyIndexIsRecoverableOnlyAfterBodyChecksAndPartialIndexesAreRejected() {
        fun index(rows: Int = 270, last: Int = rows, expected: Int = 1) =
            (1..rows).joinToString(",", "[", "]") { n ->
                """{"id":"scale-${if (n == rows) last else n}","message_count":${if (n == 10) expected else 0}}"""
            }
        for (invalid in listOf(index(269), index(last = 1), index(last = 999), index(expected = 0), "[", "null")) {
            assertTrue(runCatching { fromZip(zip(index = invalid)) }.isFailure)
            verifyEmpty()
        }
        assertTrue(runCatching { fromZip(zip(index = "[]", damage = true)) }.isFailure)
        verifyEmpty()
        assertTrue(runCatching { fromZip(zip(index = "[]", lastId = "foreign")) }.isFailure)
        verifyEmpty()
        assertEquals(270, fromZip(zip(index = "[]")).outcome.addedCount)
        assertEquals(270, fromZip(zip(index = index())).outcome.skippedCount)
    }

    private fun conversations(rows: Int = 270, length: Int = 4100): String {
        val text = "x".repeat(length) + "世界"
        return (1..rows).joinToString(",", "[", "]") { i ->
            """{"id":"conv-$i","title":"nuwa_studio_package_v1","mapping":{"msg":{"message":{"id":1,"role":"USER","fragments":[{"type":"REQUEST","content":"$text"}]}}}}"""
        }
    }

    @Test
    fun largeSingleFileArraysWrappersAndCompressedLegacyFormatsShareTheSameIds() {
        val array = conversations()
        val doc = File(sandbox, "wrapped.nuwa")
        val data = "\ufeff{\"sessions\":$array,\"version\":1}".toByteArray()
        doc.writeBytes(data)
        assertFalse(HistoryJsonStream.isStudioPackage(doc))
        assertEquals(270, runBlocking { DeepSeekArchiveCodec.detectArchiveSessionsCount(doc).first })
        assertEquals(270, fromZip(doc).outcome.addedCount)
        val row = checkNotNull(store.loadSession(ArchiveSessionIdentity.fromExternal("conv-270")))
        assertEquals("x".repeat(4100) + "世界", row.messages.single().fullTextContent)
        doc.writeText(array)
        assertEquals(270, fromZip(doc).outcome.skippedCount)
        java.util.zip.GZIPOutputStream(doc.outputStream()).use { it.write(data) }
        assertEquals(270, fromZip(doc).outcome.skippedCount)
        ZipOutputStream(doc.outputStream()).use {
            it.putNextEntry(ZipEntry("sub/conversations.json"))
            it.write(data)
            it.closeEntry()
        }
        assertEquals(270, runBlocking { DeepSeekArchiveCodec.detectArchiveSessionsCount(doc).first })
        assertEquals(270, fromZip(doc).outcome.skippedCount)
        doc.writeBytes(ByteArray(100) { 32 } + doc.readBytes())
        assertEquals(270, fromZip(doc).outcome.skippedCount)
        doc.writeText("""{"version":1,"format":"nuwa_studio_package_v1"}""")
        assertTrue(HistoryJsonStream.isStudioPackage(doc))
        assertTrue(sandbox.listFiles().orEmpty().none { it.name.startsWith("nuwa-history-") })
    }

    @Test
    fun interruptedArrayKeepsOnlyCompleteObjectsAndAChangedSourceAbortsBeforeCommit() {
        val doc = File(sandbox, "conversations.json")
        val rows = conversations()
        doc.writeText(rows.dropLast(200))
        val result = runBlocking {
            var imported: ImportedHistory? = null
            HistoryFileReader.withFile(doc, sandbox, images, { _, _ -> }) { source ->
                assertTrue(source.note?.contains("不完整") == true)
                imported = write(source)
            }
            checkNotNull(imported)
        }
        assertEquals(269, result.outcome.addedCount)
        doc.writeText(rows)
        runBlocking {
            HistoryFileReader.withFile(doc, sandbox, images, { _, _ -> }) { source ->
                doc.writeText(rows.replaceFirst("conv-1", "edit-1"))
                assertTrue(runCatching { write(source) }.isFailure)
            }
        }
        assertEquals(269, store.catalog.count())
        assertNull(store.loadSession(ArchiveSessionIdentity.fromExternal("edit-1")))
        assertNull(store.loadSession(ArchiveSessionIdentity.fromExternal("conv-270")))
        assertEquals(1, fromZip(doc.apply { writeText(rows) }).outcome.addedCount)
    }

    @Test
    fun individualLargeObjectsAndArchiveImagesStayWithinPerRowBudgets() {
        val doc = File(sandbox, "conversations.json")
        val single = conversations(1, 1_100_000).removeSurrounding("[", "]")
        doc.writeText(single)
        assertEquals(1, fromZip(doc).outcome.addedCount)
        val zip = File(sandbox, "single.zip")
        ZipOutputStream(zip.outputStream()).use {
            it.putNextEntry(ZipEntry("chat_sessions/conv-1.json"))
            it.write(single.toByteArray())
            it.closeEntry()
        }
        assertEquals(1, fromZip(zip).outcome.skippedCount)
        val bytes = ByteArray(2_000_000) { (it % 127).toByte() }
        val crc = CRC32().apply { update(bytes) }.value
        val expected = images.saveImageContentAddressed(bytes, "big.png")
        File(images.filesDirectory, expected).delete()
        fun stage(value: Long) = images.stageArchiveImage(bytes.inputStream(), "big.png", bytes.size.toLong(), value) {}
        assertTrue(runCatching { stage(crc xor 1L) }.isFailure)
        assertTrue(images.storedFileNames().isEmpty())
        assertEquals(expected, stage(crc))
        assertTrue(bytes.contentEquals(File(images.filesDirectory, expected).readBytes()))
    }

    @Test
    fun missingDirectoryRecoversVerifiedBodiesAndLegacyArraysWithoutHidingCrcErrors() {
        fun truncateTail(file: File) {
            java.io.RandomAccessFile(file, "rw").use { it.setLength(it.length() - 22) }
        }
        fun restore(file: File): ImportedHistory = runBlocking {
            var result: ImportedHistory? = null
            HistoryFileReader.withFile(file, sandbox, images, { _, _ -> }) { input ->
                assertTrue(input.note?.contains("受损") == true)
                result = write(input)
            }
            checkNotNull(result)
        }
        val invalid = zip(damage = true).also(::truncateTail)
        assertTrue(runCatching { restore(invalid) }.isFailure)
        verifyEmpty()
        val recovered = restore(zip().also(::truncateTail))
        assertEquals(270, recovered.outcome.addedCount)
        assertEquals(1, images.storedFileNames().size)
        val legacy = File(sandbox, "legacy.zip")
        ZipOutputStream(legacy.outputStream()).use {
            it.putNextEntry(ZipEntry("conversations.json"))
            it.write(conversations().toByteArray())
            it.closeEntry()
        }
        truncateTail(legacy)
        assertEquals(270, restore(legacy).outcome.addedCount)
        assertEquals(540, store.catalog.count())
        assertTrue(sandbox.listFiles().orEmpty().none { it.name.startsWith("nuwa-") })
    }

    @Test
    fun largeAndSmallZipsPromoteReferencedImagesOnceAndPreserveLegacyIds() {
        for (n in listOf(270, 20)) {
            val data = zip(n)
            val first = fromZip(data)
            if (n == 270) assertEquals(270, first.outcome.addedCount)
            assertEquals(1, images.storedFileNames().size)
            val record = checkNotNull(store.loadSession(ArchiveSessionIdentity.fromExternal("scale-10")))
            val file = record.messages.single().files.single()
            assertTrue(checkNotNull(images.localFile(file)).readBytes().contentEquals(body))
            assertNotNull(store.loadSession(ArchiveSessionIdentity.fromExternal("scale-108")))
            assertEquals(n, fromZip(data).outcome.skippedCount)
            assertEquals(270, store.catalog.count())
        }
    }

    @Test
    fun corruptLateRecordMissingImageAndConcurrentEditRollbackFilesAndDatabase() {
        var didWrite = false
        val corrupt = runCatching { fromZip(zip(damage = true)) { if (store.catalog.count() > 0) didWrite = true } }
        assertTrue(corrupt.isFailure)
        assertTrue(didWrite)
        verifyEmpty()
        assertTrue(runCatching { fromZip(zip(attach = false)) }.isFailure)
        verifyEmpty()
        var sawPublished = false
        val stale = runCatching {
            fromZip(zip()) {
                if (images.storedFileNames().isNotEmpty()) {
                    sawPublished = true
                    error("revision")
                }
            }
        }
        assertTrue(stale.isFailure)
        assertTrue(sawPublished)
        verifyEmpty()
    }

    @Test
    fun preexistingFilesSurviveBothRollbackAndContentConflicts() {
        val existing = File(images.filesDirectory, images.saveImageContentAddressed(body, "a.jpg"))
        var afterPage = 0
        val stale = runCatching {
            fromZip(zip()) {
                if (store.catalog.count() == 270 && ++afterPage == 2) throw CancellationException()
            }
        }
        assertTrue(stale.exceptionOrNull() is CancellationException)
        assertTrue(existing.readBytes().contentEquals(body))
        existing.writeBytes(byteArrayOf(6, 9))
        assertTrue(runCatching { fromZip(zip()) }.isFailure)
        assertTrue(existing.readBytes().contentEquals(byteArrayOf(6, 9)))
        assertEquals(0, store.catalog.count())
        assertFalse(store.searchJournal.hasPending())
    }
}
