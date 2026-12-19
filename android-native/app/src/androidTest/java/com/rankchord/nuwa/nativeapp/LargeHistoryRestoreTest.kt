package com.rankchord.nuwa.nativeapp

import android.os.Debug
import android.os.SystemClock
import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.HistoryImportWriter
import com.rankchord.nuwa.nativeapp.data.SearchJournal
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.service.ArchiveSessionIdentity
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import com.rankchord.nuwa.nativeapp.service.HistoryFileReader
import java.io.File
import java.util.BitSet
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 1 万至 50 万级大规模备份与跨平台/受损归档全量恢复、逐行解码核验及幂等重导压测。
 *
 * - **模块职责**：将 [LargeHistoryExportTest] 产出的真实备份包或跨端/旧版/无目录抢救夹具（`pairs` / `archive` / `swift` / `java` / `legacy` / `array` / `harmony` / `rescue`）导入到全新的独立数据库 `scale-roundtrip-test.db` 中，监控堆与 PSS 内存曲线，校验主表、目录表、`SearchJournal` 完整性并按 `rowid` 分页严格解码核验每一条会话的消息树与文本内容；可选执行二次重复导入验证零变更幂等跳过。
 * - **调用链与依赖**：在 `-e phase restore` 下独立运行，或由 [LargeHistoryDeviceTest] 在 `phase=recover` / `roundTrip=true` 时调用 [checkRestore]；底层驱动 [DeepSeekArchiveCodec]、[HistoryFileReader] 与 [HistoryImportWriter]。
 * - **核心约束**：
 *   1. 导入发布给 UI 的 `result.summaries` 必须有界（`<= 1`），且 `cacheDir` 不得残留 `nuwa-zip-directory-*` 临时目录索引文件。
 *   2. 重复导入（`repeat=true`）必须跳过全部 `size` 条记录且 `SearchJournal` 最大序列号（`max(seq)`）零增长。
 */
@RunWith(AndroidJUnit4::class)
class LargeHistoryRestoreTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext
    private val args = InstrumentationRegistry.getArguments()
    private val name = "scale-roundtrip-test.db"
    private val now get() = SystemClock.elapsedRealtime()
    private val size = args.getString("sessions")?.toIntOrNull() ?: 300_000
    private val shape = args.getString("shape") ?: "pairs"
    private val crossPlatform = shape in setOf("swift", "java", "legacy", "array", "harmony", "rescue")

    /** 输出带 `NW_SCALE` 前缀的恢复阶段耗时与内存指标。 */
    private fun report(fields: String) {
        Log.i("NuwaScale", "NW_SCALE $fields")
        println("NW_SCALE $fields")
    }

    /** 独立 Instrumentation 恢复压测入口（需显式指定 `-e phase restore`）。 */
    @Test
    fun restoreAndReadEverySession() {
        assumeTrue(args.getString("phase") == "restore")
        checkRestore()
    }

    /** 执行大规模归档条数探测、流式分批导入、SQLite 完整性与全表逐行正文校验，并在 `finally` 中删除临时测试库。 */
    internal fun checkRestore(archive: File = File(app.filesDir, "scale-roundtrip.zip")) = runBlocking {
        check(app.packageName == "com.rankchord.nuwa.scalelab")
        require(size in 10_000..500_000 && size % 1_000 == 0)
        require(crossPlatform || shape == "archive" || shape == "pairs")
        check(archive.isFile)
        app.deleteDatabase(name)
        val start = now
        var peak = 0L
        var pss = 0
        val runtime = Runtime.getRuntime()
        val monitor = launch(Dispatchers.Default) {
            var next = start
            while (true) {
                peak = maxOf(peak, runtime.totalMemory() - runtime.freeMemory())
                if (now >= next) {
                    pss = maxOf(pss, Debug.MemoryInfo().also { Debug.getMemoryInfo(it) }.totalPss)
                    report("stage=restoreMemory ms=" + (now - start) + " heapHighKiB=" + peak / 1024 + " pssKiB=$pss")
                    next = now + 30_000
                }
                delay(250)
            }
        }
        try {
            val advertised = DeepSeekArchiveCodec.detectArchiveSessionsCount(archive).first
            if (shape == "rescue") assertTrue(advertised == null) else assertEquals(size, advertised)
            val detected = now
            var prepared = 0L
            ChatDatabase(app, name).use { chat ->
                assertEquals(0, chat.prepareCatalog())
                HistoryFileReader.withFile(archive, app.cacheDir, AttachmentStore(app), { _, _ -> }) { source ->
                    assertEquals(size, source.count)
                    if (shape == "legacy") assertTrue(source.note?.contains("索引为空") == true)
                    if (shape == "rescue") assertTrue(source.note?.contains("受损") == true)
                    prepared = now
                    report("stage=restoreReady count=$size shape=$shape ms=" + (prepared - start))
                    var next = prepared + 30_000
                    HistoryImportWriter(chat).write(source, null, emptySet(), checkCurrent = {
                        if (now >= next) {
                            report("stage=restoreWriting count=" + chat.catalog.count() + " ms=" + (now - prepared))
                            next = now + 30_000
                        }
                    }) { result ->
                        assertEquals(size, result.outcome.addedCount)
                        assertEquals(size, result.outcome.totalChanged)
                        assertEquals(size, chat.catalog.count())
                        assertTrue(result.summaries.size <= 1)
                    }
                }
            }
            val committed = now
            report("stage=restoreCommitted shape=$shape ms=" + (committed - start))
            val messages = ChatDatabase(app, name).use { chat ->
                assertEquals(size, chat.prepareCatalog())
                val sql = chat.readableDatabase
                assertEquals(size.toLong(), sql.compileStatement(
                    "SELECT count(*) FROM " + SearchJournal.TABLE,
                ).use { it.simpleQueryForLong() })
                assertEquals(size.toLong(), sql.compileStatement(
                    "SELECT count(*) FROM sessions s JOIN session_catalog c ON s.id=c.id AND s.title=c.title",
                ).use { it.simpleQueryForLong() })
                assertTrue(sql.isDatabaseIntegrityOk)
                verifyBodies(chat)
            }
            val verified = now
            if (args.getString("repeat") == "true") {
                ChatDatabase(app, name).use { chat ->
                    assertEquals(size, chat.prepareCatalog())
                    val sql = chat.readableDatabase
                    fun sequence() = sql.compileStatement("SELECT max(seq) FROM " + SearchJournal.TABLE)
                        .use { it.simpleQueryForLong() }
                    val before = sequence()
                    HistoryFileReader.withFile(archive, app.cacheDir, AttachmentStore(app), { _, _ -> }) { source ->
                        HistoryImportWriter(chat).write(source, null, emptySet(), checkCurrent = {}) { result ->
                            assertEquals(size, result.outcome.skippedCount)
                            assertEquals(0, result.outcome.totalChanged)
                        }
                    }
                    assertEquals(before, sequence())
                    assertEquals(size, chat.catalog.count())
                    assertTrue(sql.isDatabaseIntegrityOk)
                    report("stage=restoreRepeated shape=$shape skipped=$size changes=0 ms=" + (now - verified))
                }
            }
            monitor.cancel()
            monitor.join()
            assertEquals(if (shape == "archive") size else size * 2, messages)
            assertTrue(app.cacheDir.listFiles().orEmpty().none { it.name.startsWith("nuwa-zip-directory-") })
            report("stage=restored shape=$shape sessions=$size messages=$messages detectMs=" + (detected - start) +
                " prepareMs=" + (prepared - detected) + " commitMs=" + (committed - prepared) +
                " checkMs=" + (verified - committed) + " heapHighKiB=" + peak / 1024 + " pssKiB=$pss")
        } finally {
            monitor.cancel()
            app.deleteDatabase(name)
        }
    }

    /** 以 128 行为游标窗口按 `rowid` 遍历全表 `sessions`，严格解码 JSON 并校验无重复、无遗漏地还原全部 `size` 条会话。 */
    private fun verifyBodies(chat: ChatDatabase): Int {
        val seen = BitSet(size + 1)
        var total = 0
        var row = 0L
        while (true) {
            var loaded = 0
            chat.readableDatabase.rawQuery(
                "SELECT rowid,id,payload_json FROM sessions WHERE rowid>? ORDER BY rowid LIMIT 128",
                arrayOf(row.toString()),
            ).use { c ->
                while (c.moveToNext()) {
                    row = c.getLong(0)
                    val session = ChatDatabase.decodeSession(c.getString(2), strict = true)
                    check(session.id == c.getString(1))
                    val number = if (crossPlatform) verifyForeign(session) else verifyAndroid(session)
                    check(number in 1..size && !seen[number])
                    seen.set(number)
                    total += session.messages.size
                    loaded++
                }
            }
            if (loaded < 128) break
        }
        assertEquals(size, seen.cardinality())
        return total
    }

    /** 校验跨平台（Harmony / Swift / Java / 旧版数组 / 抢救流）夹具导入后的外部确定性 ID 映射与问答父子链完整性。 */
    private fun verifyForeign(session: ChatSession): Int {
        if (shape == "harmony") {
            val n = session.title.removePrefix("目录 d-").toInt()
            check(session.id == ArchiveSessionIdentity.fromExternal("d-$n") && !session.isPinned)
            val messages = session.visibleMessages()
            check(messages.size == 2 && messages[1].parentId == messages[0].id)
            check(messages[0].fullTextContent == "问d-$n" && messages[1].fullTextContent == "答d-$n")
            return n + 1
        }
        val n = session.title.substringAfter(' ').toInt()
        check(session.title == (if (shape == "swift") "Swift $n" else "Java $n"))
        check(session.id == UUID(0, n + 1L).toString())
        val messages = session.visibleMessages()
        check(messages.size == 2 && messages[1].parentId == messages[0].id)
        check(messages[0].fullTextContent == "Q$n" && messages[1].fullTextContent == "A$n")
        return n + 1
    }

    /** 校验 Android 原生导出夹具（`pairs` / `archive`）恢复后的置顶标记、轮次数量及首中尾特殊锚点词正文。 */
    private fun verifyAndroid(session: ChatSession): Int {
        val n = session.title.substringAfterLast('第').substringBefore(' ').toInt()
        check(session.id == ArchiveSessionIdentity.fromExternal("scale-$n"))
        val prefix = if (n == 41) "青鸟藏书" else "目录"
        check(session.title == "$prefix 第$n 卷" && session.isPinned == (n % 16_777 == 0))
        val rounds = when {
            shape == "pairs" -> 1
            n == 1 || n % 100 == 0 && n != 100 -> 50
            else -> 0
        }
        val messages = session.visibleMessages()
        check(session.messages.size == rounds * 2 && messages.size == rounds * 2)
        for (i in 1..rounds) {
            val marker = when {
                i != rounds -> ""
                n == 1 -> "冷杉黎明"
                n == size / 2 -> "铜铃白鹭"
                n == size -> "瀚海紫藤"
                else -> ""
            }
            val user = messages[2 * i - 2]
            val assistant = messages[2 * i - 1]
            check(user.role == "user" && user.fullTextContent == "继续第$i 章")
            check(assistant.role == "assistant" && assistant.parentId == user.id)
            check(assistant.fullTextContent == "剧情沿青石街道向前推进。$marker 记录$n")
        }
        return n
    }
}
