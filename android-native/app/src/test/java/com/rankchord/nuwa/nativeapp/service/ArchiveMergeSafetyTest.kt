package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class ArchiveMergeSafetyTest {
    @get:Rule val temp = TemporaryFolder(File("build"))

    private fun round(index: Int) = listOf(
        ChatMessage(role = "user", content = "第${index}轮，请记录颜色。"),
        ChatMessage(role = "assistant", content = "第${index}轮，色样为浅蓝。"),
    )

    private fun localSession(): ChatSession {
        val messages = (1..20).flatMap(::round)
        val span = CompactionSpan(
            startMessageId = messages.first().id,
            endMessageId = messages[19].id,
            title = "前十轮",
            summary = "手工修订，色样以蓝色为准。",
            editedByUser = true,
            coveredRounds = 10,
            originalTokensEstimate = 400,
            summaryTokensEstimate = 20,
        )
        return ChatSession(title = "样本", messages = messages, compactions = listOf(span)).normalizedTree()
    }

    private fun roundTripZip(session: ChatSession): ChatSession {
        val zip = temp.newFile()
        val result = zip.outputStream().use { DeepSeekArchiveCodec.exportSessionsToZipStream(it, listOf(session)) }
        assertEquals(1, result.exportedSessions)
        assertEquals(0, result.skippedSessions)
        assertTrue(DeepSeekArchiveCodec.verifyZipArchiveIntegrity(zip))
        return DeepSeekArchiveCodec.importFromZipFileDetailed(zip).sessions.single()
    }

    private fun projection(session: ChatSession) =
        ContextCompaction.projectContextItems(session.visibleMessages(), session.compactions)

    @Test
    fun zipSkipsOnlySessionWithDuplicateRawMessageIds() {
        val first = UUID.randomUUID().toString()
        val damaged = UUID.randomUUID().toString()
        val last = UUID.randomUUID().toString()
        for (withManifest in listOf(true, false)) {
            val zip = temp.newFile()
            ZipOutputStream(zip.outputStream()).use { out ->
                fun entry(path: String, json: String) {
                    out.putNextEntry(ZipEntry(path))
                    out.write(json.toByteArray(Charsets.UTF_8))
                    out.closeEntry()
                }
                if (withManifest) entry("manifest.json", """{"export_format_version":3}""")
                for (id in listOf(first, damaged, last)) {
                    // Numeric id and legacy string message_id share the same parent lookup.
                    val replyId = if (id == damaged) "1" else "2"
                    entry("chat_sessions/$id.json", """
                        {"id":"$id","messages":[
                            {"id":1,"role":"USER","content":"问题"},
                            {"message_id":"$replyId","parent_id":1,"role":"ASSISTANT","content":"回答"}
                        ]}
                    """.trimIndent())
                }
            }
            val report = DeepSeekArchiveCodec.importFromZipFileDetailed(zip)
            assertFalse(report.recoveredFromTruncatedZip)
            assertEquals(1, report.skippedSessions)
            assertEquals(setOf(first, last), report.sessions.map { it.id }.toSet())
            val result = DeepSeekArchiveCodec.mergeSessions(report.sessions, emptyList()) { error("unexpected read") }
            assertEquals(2, result.outcome.addedCount)
            for (session in result.mergedSessions) {
                val cold = ChatDatabase.decodeSession(ChatDatabase.encodeSession(session), strict = true)
                assertEquals(listOf("问题", "回答"), cold.visibleMessages().map { it.content })
            }
        }
    }

    @Test
    fun legacyMessagesWithoutIdsGetIndependentIds() {
        val raw = """[{"messages":[{"role":"USER","content":"重复"},
            {"id":null,"role":"USER","content":"重复"},{"id":"","role":"USER","content":"重复"}]}]"""
        val zip = temp.newFile()
        ZipOutputStream(zip.outputStream()).use { out ->
            out.putNextEntry(ZipEntry("chat_sessions/conversations.json"))
            out.write(raw.toByteArray(Charsets.UTF_8))
            out.closeEntry()
        }
        val report = DeepSeekArchiveCodec.importFromZipFileDetailed(zip)
        assertEquals(0, report.skippedSessions)
        val session = report.sessions.single()
        val cold = ChatDatabase.decodeSession(ChatDatabase.encodeSession(session), strict = true)
        assertEquals(3, cold.messages.size)
        assertEquals(3, cold.messages.map { it.id }.toSet().size)
    }

    @Test
    fun mergeRejectsDuplicateMessageIdsOnInsertAndUpdate() {
        val local = localSession()
        val duplicate = local.messages.first().copy(content = "同一标识的另一条消息")
        val damaged = local.copy(messages = local.messages + duplicate)
        for (existing in listOf(emptyList<ChatSession>(), listOf(local))) {
            val result = runCatching {
                DeepSeekArchiveCodec.mergeSessions(listOf(damaged), existing) { error("unexpected read") }
            }
            assertTrue(result.exceptionOrNull() is IllegalArgumentException)
        }
        for (blank in listOf(local.copy(id = " "), local.copy(messages = listOf(duplicate.copy(id = " "))))) {
            val invalid = runCatching {
                DeepSeekArchiveCodec.mergeSessions(listOf(blank), emptyList()) { error("unexpected read") }
            }
            assertTrue(invalid.exceptionOrNull() is IllegalArgumentException)
        }
    }

    @Test
    fun exportSkipsAmbiguousSessionWithoutDroppingIndividualMessages() {
        val local = localSession()
        val damaged = local.copy(id = UUID.randomUUID().toString(),
            messages = local.messages + local.messages.first().copy(content = "另一条消息"))
        val archive = temp.newFile()
        val result = archive.outputStream().use {
            DeepSeekArchiveCodec.exportSessionsToZipStream(it, listOf(damaged, local))
        }
        assertEquals(1, result.skippedSessions)
        assertEquals(1, result.exportedSessions)
        assertEquals(local.id, DeepSeekArchiveCodec.importFromZipFileDetailed(archive).sessions.single().id)
    }

    @Test
    fun zipIncrementKeepsEditedSummaryAndItsMessageIds() {
        val local = localSession()
        val ahead = local.appendBranch(local.messages.last().id, round(21))
        fun merge(incoming: ChatSession) =
            DeepSeekArchiveCodec.mergeSessions(listOf(incoming), listOf(local)) { error("unexpected read") }

        // Controls: an identical archive is skipped, and in-memory append retains local IDs.
        val same = merge(roundTripZip(local))
        assertEquals(1, same.outcome.skippedCount)
        assertEquals(1, projection(same.mergedSessions.single()).count { it is ProjectedContextItem.Compaction })
        val direct = merge(ahead)
        assertEquals(1, direct.outcome.updatedCount)
        val control = projection(direct.mergedSessions.single())
        assertEquals(1, control.count { it is ProjectedContextItem.Compaction })
        assertEquals(11, control.count { it is ProjectedContextItem.Round })

        val incoming = roundTripZip(ahead)
        assertEquals(local.id, incoming.id)
        assertEquals(ahead.visibleMessages().map { it.content }, incoming.visibleMessages().map { it.content })
        val merged = merge(incoming)
        assertEquals(1, merged.outcome.updatedCount)
        val saved = ChatDatabase.decodeSession(ChatDatabase.encodeSession(merged.mergedSessions.single()))
        val old = local.compactions!!.single()
        assertEquals(old, saved.compactions!!.single())

        assertTrue(saved.messages.any { it.id == old.startMessageId })
        assertTrue(saved.messages.any { it.id == old.endMessageId })
        val actual = projection(saved)
        assertEquals(1, actual.count { it is ProjectedContextItem.Compaction })
        assertEquals(11, actual.count { it is ProjectedContextItem.Round })
    }

    @Test
    fun unresolvedMetadataCannotBeExportedOrOverwritten() {
        val local = localSession()
        val old = roundTripZip(local.copy(messages = local.messages.take(2), compactions = null))
        val shell = local.toSummary().toMetadataSession()
        assertFalse(shell.hasLoadedMessages)
        val archive = temp.newFile()
        val valid = local.copy(id = java.util.UUID.randomUUID().toString())
        val report = archive.outputStream().use {
            DeepSeekArchiveCodec.exportSessionsToZipStream(it, listOf(shell, valid))
        }
        assertEquals(1, report.exportedSessions)
        assertEquals(1, report.skippedSessions)
        assertEquals(valid.id, DeepSeekArchiveCodec.importFromZipFileDetailed(archive).sessions.single().id)
        val control = DeepSeekArchiveCodec.mergeSessions(listOf(old), listOf(shell)) { local }
        assertEquals(1, control.outcome.skippedCount)
        for (unreadable in listOf(shell, valid)) {
            val result = runCatching { DeepSeekArchiveCodec.mergeSessions(listOf(old), listOf(shell)) { unreadable } }
            assertTrue(result.exceptionOrNull() is IllegalStateException)
        }
    }

    @Test
    fun strictDecodeRefusesPartialBodiesButExplicitSalvageStillWorks() {
        for (raw in listOf("""{"id":"s"}""", """{"id":"s","messages":[null]}""",
            """{"id":"s","messages":[],"compactions":["bad"]}""")) {
            assertTrue(runCatching { ChatDatabase.decodeSession(raw, strict = true) }.isFailure)
            assertEquals("s", ChatDatabase.decodeSession(raw).id)
        }
        val original = localSession()
        val restored = ChatDatabase.decodeSession(ChatDatabase.encodeSession(original), strict = true)
        assertEquals(original.messages.size, restored.messages.size)
    }

    @Test
    fun duplicateSiblingPathCannotEraseLocalBranches() {
        val local = localSession()
        val withSibling = local.appendBranch(local.messages.first().id,
            listOf(local.messages[1].copy(id = "sibling", selectedChildId = null)))
        val other = roundTripZip(withSibling.appendBranch(withSibling.messages.last().id, round(22)))
        val merged = DeepSeekArchiveCodec.mergeSessions(listOf(other), listOf(withSibling)) { it }
        assertEquals(1, merged.outcome.branchedCount)
        assertEquals(withSibling.messages, merged.mergedSessions.first().messages)
    }

    @Test fun excludeOnlySummaryReferencesSurvivesColdReadAndPortableArchive() {
        val sample = localSession()
        val keep = FileAttachment(id = "k", name = "设定.txt", size = 33, isImage = false,
            mimeType = "text/plain", localFileName = "sample-k")
        val other = keep.copy(id = "o", localFileName = "sample-o")
        val session = sample.copy(messages = sample.messages.mapIndexed { i, message ->
            when (i) {
                0, 8, 38 -> message.copy(files = listOf(keep))
                2 -> message.copy(files = listOf(other))
                else -> message
            }
        })
        val key = ContextCompaction.attachmentDedupKey(keep)
        val choice = MemoryAttachments.list(session).single { it.key == key }
        assertEquals(5, choice.round)
        assertTrue(choice.selected)
        val excluded = MemoryAttachments.setExcluded(session, key, true, 1)
        assertTrue(RequestUsage.contextVersion(excluded) > RequestUsage.contextVersion(session))
        assertEquals(sample.compactions, excluded.compactions)
        val cold = ChatDatabase.decodeSession(ChatDatabase.encodeSession(excluded), strict = true)
        assertTrue(MemoryAttachments.list(cold).single { it.key == key }.excluded)
        assertEquals(listOf(other), projection(cold).filterIsInstance<ProjectedContextItem.Compaction>().single().carriedFiles)
        assertEquals(keep, cold.visibleMessages()[38].files.single())
        assertEquals(2, cold.messages.count { message -> message.files.any { it.excludeFromMemory } })
        val archive = roundTripZip(cold)
        assertEquals(2, archive.messages.count { message -> message.files.any { it.excludeFromMemory } })
        assertFalse(archive.visibleMessages()[38].files.single().excludeFromMemory)
        val restored = MemoryAttachments.setExcluded(cold, key, false, 2)
        assertEquals(session.messages, restored.messages)
        assertEquals(2, MemoryAttachments.list(restored).count { it.selected })
    }
}
