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

class ArchiveCompatibilityTest {
    @get:Rule val temp = TemporaryFolder()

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
