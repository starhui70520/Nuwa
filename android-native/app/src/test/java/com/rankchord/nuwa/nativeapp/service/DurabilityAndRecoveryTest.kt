package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class DurabilityAndRecoveryTest {

    @Test
    fun convertLegacySession_isolatesNonObjectAndMalformedMessagesWithoutDroppingSession() {
        val raw = """
            {
              "id": "sess-corrupt-msg",
              "title": "包含损坏消息的对话",
              "createdAt": 1700000000000,
              "updatedAt": 1700000005000,
              "messages": [
                {"id": "m1", "role": "user", "content": "第一句完好问题", "createdAt": 1700000001000},
                "corrupted-primitive-entry",
                null,
                {"id": "m2", "parentId": "m1", "role": "assistant", "content": "完整回复内容", "status": "streaming", "createdAt": 1700000002000}
              ]
            }
        """.trimIndent()

        val converted = LegacyWebViewCodec.convertLegacySession(raw)
        assertNotNull(converted)
        assertEquals("sess-corrupt-msg", converted!!.id)
        assertEquals(2, converted.messages.size)
        assertEquals("第一句完好问题", converted.messages[0].content)
        assertEquals("完整回复内容", converted.messages[1].content)
        assertEquals(ReplyStatus.STOPPED, converted.messages[1].status)
    }

    @Test
    fun decodeSession_isolatesCorruptedEntriesInDbJson() {
        val raw = """
            {
              "id": "db-sess-1",
              "title": "容错测试",
              "createdAt": 1700000000000,
              "updatedAt": 1700000002000,
              "compactions": [null, "bad-span"],
              "messages": [
                {"id": "u1", "role": "user", "content": "你好", "createdAt": 1700000001000},
                12345,
                {"id": "a1", "parentId": "u1", "role": "assistant", "content": "世界", "status": "done", "createdAt": 1700000002000}
              ]
            }
        """.trimIndent()

        val decoded = ChatDatabase.decodeSession(raw)
        assertEquals("db-sess-1", decoded.id)
        assertEquals(2, decoded.messages.size)
        assertEquals("你好", decoded.messages[0].content)
        assertEquals("世界", decoded.messages[1].content)
    }

    @Test
    fun backfillMissingAttachments_recoversLocalFileNameWithoutClobberingExisting() {
        val existing = ChatSession(
            id = "s-img",
            title = "带图对话",
            updatedAt = 1700000010000L,
            messages = listOf(
                ChatMessage(
                    id = "m1",
                    role = "user",
                    content = "看看这两张图",
                    files = listOf(
                        FileAttachment(id = "f1", name = "a.jpg", size = 100, isImage = true, mimeType = "image/jpeg", localFileName = null),
                        FileAttachment(id = "f2", name = "b.jpg", size = 200, isImage = true, mimeType = "image/jpeg", localFileName = "existing_b.jpg"),
                    ),
                )
            ),
            hasLoadedMessages = true,
        )
        val candidate = existing.copy(
            messages = listOf(
                existing.messages[0].copy(
                    files = listOf(
                        FileAttachment(id = "f1", name = "a.jpg", size = 100, isImage = true, mimeType = "image/jpeg", localFileName = "legacy_f1.jpg"),
                        FileAttachment(id = "f2", name = "b.jpg", size = 200, isImage = true, mimeType = "image/jpeg", localFileName = "legacy_f2.jpg"),
                    )
                )
            )
        )

        val merged = LegacyWebViewCodec.backfillMissingAttachments(existing, candidate)
        assertNotNull(merged)
        assertEquals("legacy_f1.jpg", merged!!.messages[0].files[0].localFileName)
        assertEquals("existing_b.jpg", merged.messages[0].files[1].localFileName)
    }

    @Test
    fun importFromZipFileDetailed_salvagesHealthySessionsWhenOneSessionCorrupt() {
        val tmpZip = File.createTempFile("nuwa-partial-corrupt-", ".zip")
        try {
            val s1 = ChatSession(
                id = "11111111-1111-1111-1111-111111111111",
                title = "完好对话一",
                messages = listOf(
                    ChatMessage(id = "u1", role = "user", content = "问题1"),
                    ChatMessage(id = "a1", parentId = "u1", role = "assistant", content = "回答1"),
                ),
                hasLoadedMessages = true,
            )
            val s2 = ChatSession(
                id = "22222222-2222-2222-2222-222222222222",
                title = "完好对话二",
                messages = listOf(
                    ChatMessage(id = "u2", role = "user", content = "问题2"),
                    ChatMessage(id = "a2", parentId = "u2", role = "assistant", content = "回答2"),
                ),
                hasLoadedMessages = true,
            )
            val baseBytes = ByteArrayOutputStream().also { out ->
                DeepSeekArchiveCodec.exportSessionsToZipStream(out, listOf(s1, s2))
            }.toByteArray()

            // Rebuild ZIP adding 1 corrupted JSON session + 1 empty corrupted image
            ZipOutputStream(tmpZip.outputStream()).use { zos ->
                java.util.zip.ZipInputStream(baseBytes.inputStream()).use { zis ->
                    while (true) {
                        val e = zis.nextEntry ?: break
                        zos.putNextEntry(ZipEntry(e.name))
                        zis.copyTo(zos)
                        zos.closeEntry()
                    }
                }
                zos.putNextEntry(ZipEntry("chat_sessions/corrupt-broken.json"))
                zos.write("{not valid json!!!".toByteArray(Charsets.UTF_8))
                zos.closeEntry()
            }

            val report = DeepSeekArchiveCodec.importFromZipFileDetailed(tmpZip)
            assertEquals(2, report.sessions.size)
            assertEquals(1, report.skippedSessions)
            assertEquals(false, report.recoveredFromTruncatedZip)
        } finally {
            tmpZip.delete()
        }
    }

    @Test
    fun importFromZipFileDetailed_salvagesTruncatedZipMissingCentralDirectory() {
        val tmpZip = File.createTempFile("nuwa-truncated-", ".zip")
        try {
            val sessions = (1..5).map { i ->
                ChatSession(
                    id = "00000000-0000-0000-0000-00000000000$i",
                    title = "长对话 $i",
                    messages = listOf(
                        ChatMessage(id = "u$i", role = "user", content = "测试内容 $i " + "甲".repeat(300)),
                        ChatMessage(id = "a$i", parentId = "u$i", role = "assistant", content = "回复内容 $i " + "乙".repeat(500)),
                    ),
                    hasLoadedMessages = true,
                )
            }
            val fullZip = ByteArrayOutputStream().also { out ->
                DeepSeekArchiveCodec.exportSessionsToZipStream(out, sessions)
            }.toByteArray()

            // Severely truncate last 30% of the ZIP, completely destroying EOCD & Central Directory!
            val truncatedLen = (fullZip.size * 70) / 100
            tmpZip.writeBytes(fullZip.copyOf(truncatedLen))

            val report = DeepSeekArchiveCodec.importFromZipFileDetailed(tmpZip)
            assertTrue("Expected truncated salvage flag", report.recoveredFromTruncatedZip)
            assertTrue("Expected at least 2 salvaged sessions, got ${report.sessions.size}", report.sessions.size >= 2)
            assertTrue(report.sessions.any { it.title == "长对话 1" })
        } finally {
            tmpZip.delete()
        }
    }
}
