package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import com.rankchord.nuwa.nativeapp.service.HistoryFileReader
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

/**
 * 跨平台归档包互操作性与破损流恢复真机测试套件。
 *
 * - **模块职责**：验证 Android 端导入导出引擎（[HistoryFileReader]、[HistoryImportWriter]、[DeepSeekArchiveCodec]）对五端归档格式（`v3`、`android-full`、`harmony-full`、`ios-full`、`web-full`）的字节级兼容、私密完整备份与公开分享裁剪隔离，以及对截断/Windows 反斜杠路径/CRC 损坏/半截 UTF-8 汉字的容错边界。
 * - **调用链与依赖**：从 `androidTest/assets/backup_v3/` 拷贝合成 ZIP 夹具至私有缓存沙盒，配合隔离 [ChatDatabase] 与导入目录隔离的 [AttachmentStore] 执行完整导入导出闭环。
 * - **核心约束**：
 *   1. 所有输入均为合成夹具，严禁触碰应用真实数据库与附件目录；每次操作后校验 `isDatabaseIntegrityOk`。
 *   2. 声明存在但物理缺失的附件或 CRC 校验失败必须中止并彻底回滚数据库与已暂存附件；仅尾部物理截断或 UTF-8 末尾半个多字节字符允许安全恢复前面已完整的记录。
 */
@RunWith(AndroidJUnit4::class)
class ArchiveInteropDeviceTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext
    private val sandbox = File(context.cacheDir, "archive-test-${UUID.randomUUID()}").apply { check(mkdir()) }
    private val names = mutableListOf<String>()
    private val sid = "343dfefa-1f23-491b-9c60-0e090bd8f901"

    /** 删除测试期间创建的所有临时 SQLite 数据库与沙盒缓存目录。 */
    @After fun clean() {
        names.forEach { context.deleteDatabase(it) }
        sandbox.deleteRecursively()
    }

    /** 将 `androidTest` assets 中的 `backup_v3/<name>` 归档夹具复制到测试私有沙盒目录。 */
    private fun asset(name: String) = File(sandbox, name).also { target ->
        instrumentation.context.assets.open("backup_v3/$name").use { src ->
            target.outputStream().use { src.copyTo(it) }
        }
    }

    /** 封装单次归档导入目标环境（隔离数据库 + 隔离附件库 + 临时工作根目录）。 */
    private class Destination(val store: ChatDatabase, val files: AttachmentStore, val root: File) {
        /** 通过生产级 [HistoryFileReader.withFile] 与 [HistoryImportWriter.write] 执行完整文件导入。 */
        fun load(input: File): ImportedHistory = runBlocking {
            var result: ImportedHistory? = null
            HistoryFileReader.withFile(input, root, files, { _, _ -> }) { source ->
                result = HistoryImportWriter(store).write(source, null, emptySet(), {}) { it }
            }
            checkNotNull(result)
        }
    }

    /** 为断言块分配全新的隔离数据库与附件目录，并在结束时强制校验 SQLite 物理完整性。 */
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

    /**
     * 验证五端（v3 / Android / Harmony / iOS / Web）完整备份归档的跨端无损导入、重复导入幂等跳过，
     * 以及导出时 `full=true`（保留压缩摘要与免记忆文档）与 `full=false`（分享模式剥离私密摘要与排除记忆附件、不泄露本地文件名与服务端 ID）的严格区分。
     */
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

    /**
     * 验证归档中声明但缺失字节（`missing.zip`）时整批中止且零残留；旧版无实体附件元数据（`legacy.zip`）可先导入并被后续完整归档（`v3.zip`）升级补齐；非法压缩跨度（`bad-span.zip`）在导入时被安全丢弃。
     */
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

    /**
     * 验证 ZIP 条目使用 Windows 反斜杠分隔符及 STORED 模式尾部物理截断时能挽救前序已完整落盘的数据与附件，但一旦数据字节篡改导致 CRC 不匹配则必须整体失败回滚。
     */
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

    /**
     * 验证超过 1MB 流式缓冲边界后在物理文件末尾截断于多字节 UTF-8 中文字符（1 字节或 2 字节残片）时，JSON 流解析器仅恢复前序完整会话记录而不抛解码崩溃。
     */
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
