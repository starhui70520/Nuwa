package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.io.ByteArrayInputStream
import java.nio.charset.MalformedInputException
import java.time.Instant
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * 归档跨平台格式兼容性与增量补全合并测试套件（`ArchiveCompatibilityTest`）。
 *
 * - 模块职责：验证 `ArchiveTimestamps` 小数秒解析、`DeepSeekArchiveCodec` 含空消息中间节点的树映射与跨分支摘要过滤、
 *   `ArchiveUtf8Reader` 尾部截断码点容错、`ArchivePath` Windows 反斜杠路径兼容及混合分隔符冲突拒绝，以及重复导入缺失附件回填。
 * - 调用链与依赖：覆盖 `DeepSeekArchiveCodec` 导入合并管线及其底层 `ArchiveTimestamps`、`ArchiveUtf8Reader`、`ArchivePath`。
 * - 核心约束：
 *   1. ISO-8601 小数秒按位权（`.1` = 100ms，而非 1ms）精确换算至毫秒，并拒绝非闰年 `02-29` 等非法日历日期。
 *   2. `ArchiveUtf8Reader` 仅允许丢弃流末尾未完成的单个 UTF-8 多字节码点并置 `incomplete=true`，流中间的非法字节必须抛出 `MalformedInputException`。
 *   3. 支持纯 Windows `\` 路径归档，但同一逻辑文件同时以 `\` 与 `/` 出现时必须作为歧义归档拒绝，且附件路径严格防止目录穿越。
 */
class ArchiveCompatibilityTest {
    @get:Rule val temp = TemporaryFolder()

    /**
     * 验证 ISO-8601 时间戳小数部分按十进制小数秒（十分位/百分位/微秒/纳秒截断至毫秒）解析，而非直接当作毫秒计数，并拒绝无效日期。
     */
    @Test fun fractionalTimesAreNotCountsOfMilliseconds() {
        val reader = ArchiveTimestamps()
        val base = Instant.parse("2024-02-29T01:02:03Z").toEpochMilli()
        for ((suffix, ms) in listOf("1" to 100, "02" to 20, "006" to 6, "987654" to 987, "987654321" to 987)) {
            assertEquals(base + ms, reader.parse("2024-02-29T01:02:03.${suffix}Z"))
            assertEquals(base + ms, reader.parse("2024-02-29T09:02:03.$suffix+08:00"))
        }
        assertNull(reader.parse("2025-02-29T01:02:03Z"))
        assertNull(reader.parse("NaN"))
    }

    /**
     * 验证 DeepSeek `mapping` 树中 `message=null` 的占位父节点不会丢失多根分支关系，且跨越非父子分支的无效 `nuwa_compactions` 被自动剔除。
     */
    @Test fun nullMappingNodesPreserveMultipleRootsAndAliases() {
        val session = DeepSeekArchiveCodec.parseDeepSeekSessionJson(JSONObject("""
         {"id":"session","current_node":"qb","mapping":{
           "root":{"message":null,"parent":null},
           "qa":{"message":{"id":1,"role":"USER","content":"A"},"parent":"root"},
           "aa":{"message":{"id":2,"role":"ASSISTANT","content":"A1"},"parent":"qa"},
           "empty":{"message":null,"parent":"root"},
           "qb":{"message":{"id":3,"role":"USER","content":"B"},"parent":"empty"},
           "ab":{"message":{"id":4,"role":"ASSISTANT","content":"B1"},"parent":"qb"}},
          "nuwa_compactions":[{"id":"cross","startMessageId":"1","endMessageId":"4","summary":"bad"},
                               {"id":"other","startMessageId":"1","endMessageId":"2","summary":"inactive"}]}
        """), emptyMap())
        assertEquals(listOf("A", "B"), session.messages.filter { it.parentId == null }.map { it.content })
        assertEquals(listOf("B", "B1"), session.visibleMessages().map { it.content })
        assertEquals("inactive", session.compactions!!.single().summary)
        assertEquals(session.messages.first().id, session.compactions!!.single().startMessageId)
    }

    /**
     * 验证 `ArchiveUtf8Reader` 跨 8192 缓冲区边界读取时仅剥离末尾半截 4 字节 Emoji 并标记 `incomplete`，而流中部的损坏 UTF-8 序列严格抛错。
     */
    @Test fun decoderDropsOnlyAnUnfinishedTrailingCodePoint() {
        val text = "字".repeat(8193) + "📝"
        for (n in 1..3) {
            val data = text.toByteArray() + "📎".toByteArray().copyOf(n)
            ArchiveUtf8Reader(ByteArrayInputStream(data)).use {
                assertEquals(text, it.readText())
                assertTrue(it.incomplete)
            }
        }
        val invalid = byteArrayOf(65, 0xC3.toByte(), 97)
        assertThrows(MalformedInputException::class.java) { ArchiveUtf8Reader(invalid.inputStream()).readText() }
    }

    /**
     * 验证归档导入兼容 Windows 反斜杠目录结构，拒绝同一文件混用正反斜杠的歧义包，并拦截盘符、`..` 穿越与跨会话附件目录引用。
     */
    @Test fun windowsLayoutReadsEveryConversationAndRejectsMixedSeparatorsForSameFile() {
        fun zip(vararg paths: String) = temp.newFile().also { out ->
            ZipOutputStream(out.outputStream()).use { zip ->
                for (path in paths) {
                    val id = path.replace('\\', '/').substringAfterLast('/').removeSuffix(".json")
                    zip.putNextEntry(ZipEntry(path))
                    zip.write("""{"id":"$id","title":"$id","messages":[]}""".toByteArray())
                    zip.closeEntry()
                }
            }
        }
        val first = "dir\\chat_sessions\\a.json"
        val backup = zip(first, "dir\\chat_sessions\\b.json")
        val sessions = DeepSeekArchiveCodec.importFromZipFileDetailed(backup).sessions
        assertEquals(listOf("a", "b"), sessions.map { it.title })
        val ambiguous = zip(first, "dir/chat_sessions/a.json")
        assertTrue(runCatching { DeepSeekArchiveCodec.importFromZipFileDetailed(ambiguous) }.isFailure)
        for (name in listOf("C:\\other", "chat_sessions/../file", "chat_sessions/y_files/file", "/file", "a\\\\b")) {
            assertTrue(runCatching { ArchivePath.attachment(name, "x") }.isFailure)
        }
        assertEquals("chat_sessions/x_files/file", ArchivePath.attachment("chat_sessions\\x_files\\file", "x"))
    }

    /**
     * 验证携带完整本地附件与压缩摘要的备份再次导入时，能为本地缺失文件的同内容会话补齐 `localFileName`、将摘要锚点一次性重映射至本地消息 ID 且保留本地 `autoCompact` 开关；若附件内容哈希不同则安全分叉。
     */
    @Test fun richerReimportRepairsMissingFilesAndRemapsAnchorsOnce() {
        val file = FileAttachment(id = "doc", name = "x", size = 4L, mimeType = "text/plain", isImage = false)
        fun row(prefix: String, attachment: FileAttachment) = ChatSession(
            id = "s", messages = listOf(
                ChatMessage(id = prefix + "1", role = "user", content = "one", files = listOf(attachment)),
                ChatMessage(id = prefix + "2", role = "assistant", content = "two"),
            ),
        ).normalizedTree()
        val local = row("old", file).copy(autoCompact = false)
        val incoming = row("new", file.copy(localFileName = "a".repeat(64) + ".txt")).copy(
            autoCompact = true, compactions = listOf(CompactionSpan(
                startMessageId = "new1", endMessageId = "new2", title = "t", summary = "s",
                coveredRounds = 1, originalTokensEstimate = 0, summaryTokensEstimate = 0,
            )),
        )
        fun merge(into: ChatSession, source: ChatSession = incoming) =
            DeepSeekArchiveCodec.mergeSessions(listOf(source), listOf(into)) { error("unused") }
        val restored = merge(local).mergedSessions.single()
        assertEquals("old1", restored.compactions!!.single().startMessageId)
        assertEquals(false, restored.autoCompact)
        assertNotNull(restored.messages.first().files.first().localFileName)
        assertEquals(1, merge(restored).outcome.skippedCount)
        val changed = row("new", file.copy(localFileName = "b".repeat(64) + ".txt"))
        assertEquals(1, merge(restored, changed).outcome.branchedCount)
    }
}
