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

/**
 * 历史归档批量导入写入器（[HistoryImportWriter]）事务原子性、分支合并与破损包恢复真机测试。
 *
 * - **模块职责**：验证大批量会话导入过程中的分批写入与异常全量回滚、同源异构分叉自动派生命名（`N分支·` / `D分支·`）、活动会话无损追加、旧版空/残缺 `chat_session_index.json` 校验、多封装格式（`.nuwa`/UTF-8 BOM/GZIP/ZIP）确定性外部 ID 映射、尾截断 ZIP 目录抢救及内容寻址图片暂存。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；每个用例独立管理私有 [ChatDatabase]、沙盒暂存目录与导入隔离的 [AttachmentStore]，联合调用 [HistoryFileReader]、[HistoryImportWriter]、[HistoryJsonStream] 与 [DeepSeekArchiveCodec]。
 * - **核心约束**：
 *   1. 即使前序批次已写入 SQLite 事务内，只要后续发生数据源错误、仅元数据行、条数不符、UI 发布异常、协程取消、后期记录 CRC 损坏或源文件并发篡改，数据库、搜索日志与附件目录必须彻底回滚且重开后零残留。
 *   2. 尾截断丢失 Central Directory 的 ZIP 与截断的 JSON 数组仅在已通过 CRC/语法完整性校验的记录上恢复，绝不掩盖真实字节篡改或覆盖既有冲突文件。
 */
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

    /** 关闭测试数据库并递归清理沙盒缓存与暂存图片目录。 */
    @After
    fun close() {
        store.close()
        context.deleteDatabase("$name.db")
        sandbox.deleteRecursively()
    }

    /** 生成带固定时间戳与单条用户消息的标准导入会话夹具。 */
    private fun row(id: String, body: String = "问题 $id") = ChatSession(
        id = id, title = "文库$id", createdAt = 1, updatedAt = 2, rootMessageId = "q",
        messages = listOf(ChatMessage(id = "q", role = "user", content = body, createdAt = 1)),
    )

    /** 辅助调用 [HistoryImportWriter.write]，将 `"local"` 标记为本地既有会话集合。 */
    private fun write(source: HistoryImportSource, active: ChatSession? = null, check: () -> Unit = {}) =
        writer.write(source, active, setOf("local"), check) { it }

    /** 保存阶段按事务批次报告真实进度，不要求拆分 SQLite 原子事务。 */
    @Test
    fun reportsCommittedBatchProgressWithoutBreakingAtomicWriter() {
        val events = mutableListOf<Pair<Int, Int>>()
        val source = HistoryImportSource.of((1..270).map { row("progress-$it") })
        writer.write(
            source,
            null,
            emptySet(),
            checkCurrent = {},
            onProgress = { done, total -> events += done to total },
        ) { it }

        assertTrue(events.size >= 3)
        assertEquals(270 to 270, events.last())
        assertTrue(events.all { (done, total) -> done in 0..total && total == 270 })
        assertTrue(events.zipWithNext().all { (a, b) -> b.first >= a.first })
    }

    /** 断言导入失败回滚后目录计数为 0、无待处理搜索票据、数据库完整且无任何暂存图片或临时 ZIP 目录残留。 */
    private fun verifyEmpty() {
        assertEquals(0, store.catalog.count())
        assertFalse(store.searchJournal.hasPending())
        assertTrue(store.readableDatabase.isDatabaseIntegrityOk)
        assertTrue(images.storedFileNames().isEmpty())
        assertTrue(images.filesDirectory.listFiles().orEmpty().isEmpty())
        assertTrue(sandbox.listFiles().orEmpty().none { it.name.startsWith("nuwa-zip-directory-") })
    }

    /** 验证跨越首批（200 条）写入后在源读取、无正文元数据、声明计数不符、UI 发布回调及协程取消五类故障下，部分批次对外部与重开后的数据库完全不可见。 */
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

    /** 验证 267 条标题相同但内容与本地分叉的远端会话跨批导入时全部独立派生新分支，且重命名派生分支后再次导入原归档保持 100% 幂等跳过。 */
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

    /** 验证当前活动会话在同一次跨批导入中既收到消息追加（保留本地置顶态并更新）、又收到内容分叉（派生 `N分支·`/`D分支·`）及重复项时状态转换与二次重导幂等性。 */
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

    /**
     * 在沙盒中动态生成 v3 结构 STORED ZIP 归档夹具，支持注入自定义 `chat_session_index.json`、尾记录无长度变化的字节篡改（触发 CRC 错误）、缺失图片或错位末尾 ID。
     */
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

    /** 通过 [HistoryFileReader.withFile] 读取归档并交由当前 [HistoryImportWriter] 执行导入。 */
    private fun fromZip(archive: File, check: () -> Unit = {}): ImportedHistory = runBlocking {
        var result: ImportedHistory? = null
        HistoryFileReader.withFile(archive, sandbox, images, { _, _ -> }) { result = write(it, check = check) }
        checkNotNull(result)
    }

    /** 验证部分缺失/消息数不符/损坏的 `chat_session_index.json` 均被严格拒绝；空数组索引 `"[]"` 仅在全量正文与 ID 校验通过后方可安全恢复。 */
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

    /** 生成包含 DeepSeek 树形 `mapping` 结构与长文本片段的旧版 `conversations.json` 数组文本（标题故意设为工坊包标识以防误判）。 */
    private fun conversations(rows: Int = 270, length: Int = 4100): String {
        val text = "x".repeat(length) + "世界"
        return (1..rows).joinToString(",", "[", "]") { i ->
            """{"id":"conv-$i","title":"nuwa_studio_package_v1","mapping":{"msg":{"message":{"id":1,"role":"USER","fragments":[{"type":"REQUEST","content":"$text"}]}}}}"""
        }
    }

    /** 验证带 BOM 的 `.nuwa` 包装对象、裸 JSON 数组、GZIP 压缩流、子目录 ZIP 以及前置空白填充的旧版导出文件均映射至同一套确定性外部会话 ID，且不会被误判为工坊设定包。 */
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

    /** 验证尾部截断的 `conversations.json` 仅导入已闭合对象并附带“不完整”提示；若导入过程中源文件被并发修改则立即中止且不影响既有目录。 */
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

    /** 验证超过 1.1MB 的单条大型会话对象及 2MB 归档图片在单行内存预算内正常导入，且 `stageArchiveImage` 在 CRC 篡改时拒绝落盘。 */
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

    /** 验证削去末尾 22 字节 EOCD 目录尾的受损 v3 ZIP 与旧版 `conversations.json` ZIP 可抢救全部已校验记录与引用图片，但绝不放过内部 CRC 损坏字节。 */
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

    /** 验证大小规模 ZIP 导入均只提升被消息实际引用的附件（忽略未引用的孤立文件），保留确定性旧版外部 ID，且重复导入完全幂等。 */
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

    /** 验证后期记录 CRC 损坏、引用图片在包内缺失以及附件提升后并发版本冲突三类异常均能同时回滚 SQLite 事务与已落盘的附件文件。 */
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

    /** 验证导入前已存在于磁盘的同名内容寻址附件在导入取消回滚时不被误删，且当磁盘既有文件内容与归档字节不一致时拒绝覆盖并回滚整批导入。 */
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
