package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.service.DeepSeekArchiveCodec
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.zip.ZipInputStream
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 历史会话流式分页导出与超大/破损记录边界真机测试。
 *
 * - **模块职责**：验证 [ChatDatabase.exportSessions] 惰性序列分页读取、前台已加载会话与未落盘待提交快照融合、跨 Android `CursorWindow`（>2MB）宽字符 Unicode 消息完整读取，以及 [DeepSeekArchiveCodec.exportSessionsToZipStream] 对缺失/损坏/ID 错位记录的严格过滤。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；每个测试拥有独立 UUID 命名的 [ChatDatabase] 与内存 ZIP 输出流，不依赖任何应用主库或账号环境。
 * - **核心约束**：
 *   1. `exportSessions` 必须严格惰性按批拉取（首条迭代前生产计数为 0，单批不超窗口上限），严格保持调用方选择顺序并保留目录最新标题与置顶元数据。
 *   2. 磁盘 `payload_json` 损坏但内存中存在未落盘快照时必须优先采用内存快照导出；无有效正文的损坏/缺失行必须被安全跳过且统计至 `skippedSessions`。
 */
@RunWith(AndroidJUnit4::class)
class HistoryExportDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "history-export-" + UUID.randomUUID() + ".db"
    private val store = ChatDatabase(context, name)

    /** 关闭并物理删除当前测试专属的临时导出数据库。 */
    @After
    fun close() {
        store.close()
        context.deleteDatabase(name)
    }

    /** 构造指定序号与正文文本的最小单消息会话夹具。 */
    private fun session(n: Int, text: String = "正文 $n") = ChatSession(
        id = "item-$n", title = "标题 $n", rootMessageId = "m$n",
        messages = listOf(ChatMessage(id = "m$n", role = "user", content = text)),
    )

    /** 验证分页导出序列严格惰性求值，严格遵循传入的倒序选择顺序，并正确合并前台活动会话、持久化队列未落盘正文与目录元数据。 */
    @Test
    fun pagedExportIsLazyAndRespectsSelectionOrderAndUnsavedBodies() {
        val source = (1..151).map { session(it) }
        store.saveSessionsBatch(source, updateLegacySearchIndex = false)
        val active = session(151, "前台").copy(title = "活动标题")
        val pending = session(150, "未落盘")
        val records = source.asReversed().map {
            if (it.id == active.id) active else it.metadataOnly().copy(title = "目录 " + it.id, isPinned = true)
        }
        var produced = 0
        val queries = mutableListOf<String>()
        val rows = store.exportSessions(records.asSequence().onEach { produced++ }.constrainOnce()) { id ->
            queries.add(id)
            if (id == pending.id) pending else null
        }.iterator()
        assertEquals(0, produced)
        assertEquals(active, rows.next())
        assertTrue(produced in 1..64)
        assertTrue(queries.isEmpty())
        val second = rows.next()
        assertEquals("未落盘", second.messages.single().content)
        assertEquals("目录 item-150", second.title)
        assertTrue(second.isPinned)
        assertEquals(listOf("item-150"), queries)
        for (n in 149 downTo 1) {
            val row = rows.next()
            assertEquals("item-$n", row.id)
            assertEquals("正文 $n", row.messages.single().content)
            assertEquals("目录 item-$n", row.title)
        }
        assertFalse(rows.hasNext())
        val all = store.exportSessions(store.catalog.allById().map { it.toMetadataSession() }) { null }
        assertEquals(source.map { it.id }.sorted(), all.map { it.id }.toList())
    }

    /** 验证包含 24 万次重复含补充平面 Emoji（`风景🚲`）的超宽 Unicode 会话与其相邻小会话在跨越 SQLite `CursorWindow` 边界时无截断、无串行。 */
    @Test
    fun largeUnicodeRowsAndSmallNeighborsRemainIntactAcrossCursorWindows() {
        val wide = "风景🚲".repeat(240_000)
        val source = listOf(session(1), session(2, "风".repeat(3_000)), session(3, wide), session(4))
        store.saveSessionsBatch(source, updateLegacySearchIndex = false)
        val rows = store.exportSessions(source.asSequence().map { it.metadataOnly() }) { null }.iterator()
        for (expected in source) {
            val row = rows.next()
            assertEquals(expected.id, row.id)
            assertEquals(expected.messages.single().content, row.messages.single().content)
        }
        assertFalse(rows.hasNext())
    }

    /** 验证严格导出读取自动跳过非法消息结构、内外部 ID 不一致、损坏无内存兜底及物理缺失的记录，仅将有效记录与内存待提交记录写入 ZIP 归档。 */
    @Test
    fun strictReadSkipsMissingCorruptAndMismatchedRowsWithoutCreatingEmptyBackups() {
        val source = (1..5).map { session(it) }
        store.saveSessionsBatch(source.take(4), updateLegacySearchIndex = false)
        val db = store.writableDatabase
        db.execSQL("UPDATE sessions SET payload_json=? WHERE id='item-1'",
            arrayOf("""{"id":"item-1","messages":[42]}"""))
        db.execSQL("UPDATE sessions SET payload_json=? WHERE id='item-2'",
            arrayOf(ChatDatabase.encodeSession(session(999))))
        db.execSQL("UPDATE sessions SET payload_json='broken' WHERE id='item-3'")
        val records = source.asSequence().map { it.metadataOnly() }
        val rows = store.exportSessions(records) { if (it == "item-3") session(3, "待提交") else null }
        val output = ByteArrayOutputStream()
        val report = DeepSeekArchiveCodec.exportSessionsToZipStream(output, rows.asIterable(), cacheDirectory = context.cacheDir)
        assertEquals(2, report.exportedSessions)
        assertEquals(3, report.skippedSessions)
        val entries = mutableListOf<String>()
        ZipInputStream(output.toByteArray().inputStream()).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                entries.add(entry.name)
                if (entry.name == "chat_sessions/item-3.json") {
                    assertTrue(zip.readBytes().decodeToString().contains("待提交"))
                }
            }
        }
        assertEquals(listOf("manifest.json", "chat_sessions/item-3.json", "chat_sessions/item-4.json",
            "chat_session_index.json"), entries)
    }
}
