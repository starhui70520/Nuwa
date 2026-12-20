package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * 数据持久化容错与损坏恢复测试套件（`DurabilityAndRecoveryTest`）。
 *
 * - 模块职责：验证旧版 WebView 会话与原生 SQLite 会话 JSON 单条损坏消息隔离、附件 `localFileName` 非破坏性回填、
 *   含损坏条目 ZIP 的好会话抢救、缺失中央目录（尾部截断 30%）ZIP 的流式恢复、流式导出单条坏会话故障隔离与 EOCD 校验，以及创作工坊全量备份容错。
 * - 调用链与依赖：覆盖 `LegacyWebViewCodec`、`ChatDatabase`、`DeepSeekArchiveCodec` 与 `StudioPackageCodec`。
 * - 核心约束：
 *   1. 会话 `messages` 或 `compactions` 数组中混入 `null`、原始数字或非法字符串时，默认容错解码仅跳过损坏元素而绝不丢弃整段历史会话，且旧版遗留的 `"streaming"` 状态自动收敛为 `ReplyStatus.STOPPED`。
 *   2. `backfillMissingAttachments` 仅为 `localFileName == null` 的附件补齐本地文件名，绝不覆盖原生已有的有效附件引用。
 *   3. ZIP 导入与导出均实行会话级故障隔离：单条会话损坏不影响其余完好会话，且截断丢失末尾 30%（无 EOCD 与中央目录）的归档仍能流式抢救前序完整会话。
 */
class DurabilityAndRecoveryTest {

    /**
     * 验证 `LegacyWebViewCodec.convertLegacySession` 自动过滤消息数组中的非 JSONObject 元素与 `null`，保留完好消息并将残留 `streaming` 状态收敛为 `STOPPED`。
     */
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

    /** Strict migration decoding must defer the whole source instead of silently committing a partial session. */
    @Test
    fun strictLegacyMigrationRejectsMalformedChildRecords() {
        val raw = """
            {
              "id": "sess-strict-corrupt",
              "title": "需要重试的对话",
              "messages": [
                {"id": "m1", "role": "user", "content": "完整"},
                "corrupted-child"
              ]
            }
        """.trimIndent()

        assertNull(LegacyWebViewCodec.convertLegacySession(raw, strict = true))
        assertEquals(1, LegacyWebViewCodec.convertLegacySession(raw)?.messages?.size)
    }

    /**
     * 验证 `ChatDatabase.decodeSession` 默认容错模式能安全忽略损坏的 `compactions` 元素与非对象消息项，完整恢复其余正常对话。
     */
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

    /**
     * 验证 `LegacyWebViewCodec.backfillMissingAttachments` 精准修复缺失的 `localFileName` 且不覆盖已有本地文件名。
     */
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

    /**
     * 验证标准 ZIP 备份中混入语法损坏的 `corrupt-broken.json` 时，`importFromZipFileDetailed` 正常抢救其余 2 条完好会话并准确记录 `skippedSessions = 1`。
     */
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

    /**
     * 验证被截断末尾 30%（彻底丢失中央目录与 EOCD）的备份 ZIP 仍能通过顺序本地头扫描抢救前部会话并置 `recoveredFromTruncatedZip = true`。
     */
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

    /**
     * 验证 `exportSessionsToZipStream` 在某条会话加载回调抛出异常时仅跳过该故障会话，产出的 ZIP 仍具备完整 EOCD 并通过 `verifyZipArchiveIntegrity` 校验。
     */
    @Test
    fun exportSessionsToZipStream_isolatesFailingSessionAndPassesEocdIntegrity() {
        val tmpZip = File.createTempFile("nuwa-export-resilient-", ".zip")
        try {
            val sessions = (1..5).map { i ->
                ChatSession(
                    id = "00000000-0000-0000-0000-00000000001$i",
                    title = "对话 $i",
                    messages = listOf(
                        ChatMessage(id = "u$i", role = "user", content = "问题 $i"),
                        ChatMessage(id = "a$i", parentId = "u$i", role = "assistant", content = "回答 $i"),
                    ),
                    hasLoadedMessages = true,
                )
            }
            val summary = tmpZip.outputStream().use { fos ->
                DeepSeekArchiveCodec.exportSessionsToZipStream(
                    output = fos,
                    sessions = sessions,
                    loadSession = { s ->
                        if (s.title == "对话 3") throw IllegalStateException("simulated corrupt sqlite row")
                        s
                    },
                )
            }
            assertEquals(4, summary.exportedSessions)
            assertEquals(1, summary.skippedSessions)
            assertTrue("Exported ZIP must pass EOCD integrity check", DeepSeekArchiveCodec.verifyZipArchiveIntegrity(tmpZip))

            val reimported = DeepSeekArchiveCodec.importFromZipFileDetailed(tmpZip)
            assertEquals(4, reimported.sessions.size)
            assertTrue(reimported.sessions.any { it.title == "对话 1" })
            assertTrue(reimported.sessions.any { it.title == "对话 5" })

            // Verify integrity check rejects truncated ZIP
            val truncated = File.createTempFile("nuwa-trunc-check-", ".zip")
            try {
                val raw = tmpZip.readBytes()
                truncated.writeBytes(raw.copyOf(raw.size / 2))
                assertEquals(false, DeepSeekArchiveCodec.verifyZipArchiveIntegrity(truncated))
            } finally {
                truncated.delete()
            }
        } finally {
            tmpZip.delete()
        }
    }

    /**
     * 验证 `StudioPackageCodec.exportAllStudioDataJson` 多企划+共享角色+记忆槽位+分组世界书全量备份往返一致，且面对空串、损坏 JSON 或无关 JSON 安全返回 `null`。
     */
    @Test
    fun studioFullBackupCodec_roundTripsMultiProjectCharactersAndRejectsGarbage() {
        val g1 = com.rankchord.nuwa.nativeapp.model.CreationGroup(
            id = "grp-1",
            name = "长安夜雨",
            description = "悬疑古风",
            characterIds = listOf("c-1", "c-2"),
        )
        val g2 = com.rankchord.nuwa.nativeapp.model.CreationGroup(
            id = "grp-2",
            name = "旧城钟表铺",
            description = "现代日常",
            characterIds = listOf("c-2"),
        )
        val c1 = com.rankchord.nuwa.nativeapp.model.CharacterCard(
            id = "c-1",
            name = "沈清河",
            aliases = listOf("沈帅"),
            persona = "冷峻克制",
            openingGreeting = "阁下深夜造访有何要事？",
            memories = listOf(
                com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry(
                    id = "m-1",
                    characterId = "c-1",
                    content = "当前伤势已愈",
                    category = "状态",
                    slotKey = "health_status",
                    isPinned = true,
                ),
            ),
        )
        val c2 = com.rankchord.nuwa.nativeapp.model.CharacterCard(
            id = "c-2",
            name = "白棠",
            persona = "三点半钟表铺修表匠",
        )
        val loreByGroup = mapOf(
            "grp-1" to listOf(
                com.rankchord.nuwa.nativeapp.model.WorldbookEntry(
                    id = "w-1",
                    groupId = "grp-1",
                    title = "不良人司戒律",
                    content = "执刀统领仅听命于天子密诏。",
                    keywords = listOf("不良人"),
                    priority = 90,
                )
            ),
            "grp-2" to listOf(
                com.rankchord.nuwa.nativeapp.model.WorldbookEntry(
                    id = "w-2",
                    groupId = "grp-2",
                    title = "第二格柜子",
                    content = "存放十年前未取走的怀表。",
                    keywords = listOf("怀表"),
                    priority = 80,
                )
            ),
        )

        val json = StudioPackageCodec.exportAllStudioDataJson(listOf(g1, g2), listOf(c1, c2), loreByGroup)
        val parsed = StudioPackageCodec.importProjectOrWorldbookJson(json)
        assertNotNull(parsed)
        assertEquals("nuwa_full_backup", parsed!!.sourceFormat)
        assertEquals(2, parsed.groups.size)
        assertEquals(2, parsed.characters.size)
        assertEquals(2, parsed.worldbook.size)
        assertEquals("health_status", parsed.characters.first { it.id == "c-1" }.memories.first().slotKey)
        assertEquals("grp-2", parsed.worldbook.first { it.id == "w-2" }.groupId)

        // Malformed/empty JSON returns null gracefully
        assertEquals(null, StudioPackageCodec.importProjectOrWorldbookJson(""))
        assertEquals(null, StudioPackageCodec.importProjectOrWorldbookJson("{corrupt json"))
        assertEquals(null, StudioPackageCodec.importProjectOrWorldbookJson("""{"unrelated": 123}"""))
    }
}
