package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.CancellationException
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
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

    private fun ZipFile.readJson(name: String): String =
        getInputStream(getEntry(name)).bufferedReader(Charsets.UTF_8).use { it.readText() }

    @Test
    fun forkIsScopedToItsSourceAndProtectedAgainstRenamesAndEdits() {
        val firstId = "38d3aa65-d078-4a98-96c7-d40788dc3b87"
        val first = ChatSession(
            id = firstId, title = "same",
            messages = listOf(
                ChatMessage(id = "q", role = "user", content = "分叉👋"),
                ChatMessage(id = "a", parentId = "q", role = "assistant", content = "reply"),
            ),
        ).normalizedTree()
        val second = first.copy(id = "0901c9fd-b962-4773-8d33-a6bfdb0c72df")
        val incoming = listOf(first, second)
        val local = incoming.map { session -> session.copy(messages = session.messages.map { it.copy(content = "原文") }) }
        val old = first.copy(id = "old-id", title = "D分支·same").metadataOnly()
        val result = DeepSeekArchiveCodec.mergeSessions(incoming, local + old) { error("unrelated record read") }
        assertEquals(2, result.outcome.branchedCount)
        val branch = result.mergedSessions[3]
        assertEquals("e5bcce51-57aa-8e4e-b501-1e605b102450", branch.id)
        assertEquals(branch.id, ArchiveSessionIdentity.branch(first.copy(messages = first.messages.reversed()), 0))
        assertEquals(5, result.mergedSessions.map { it.id }.distinct().size)
        val renamed = result.mergedSessions.map { it.copy(title = "renamed") }
        val again = DeepSeekArchiveCodec.mergeSessions(incoming, renamed) { error("unrelated record read") }
        assertEquals(2, again.outcome.skippedCount)
        assertTrue(again.changedIds.isEmpty())
        val occupied = renamed.map { if (it.id == branch.id) local.first().copy(id = it.id) else it }
        val repaired = DeepSeekArchiveCodec.mergeSessions(incoming, occupied) { error("unrelated record read") }
        assertEquals(1, repaired.outcome.branchedCount)
        assertEquals(occupied[3], repaired.mergedSessions[3])
        assertEquals(0, DeepSeekArchiveCodec.mergeSessions(incoming, repaired.mergedSessions) { it }.outcome.totalChanged)
    }

    @Test
    fun archiveSignatureKeepsUnsignedPaddedHexForEveryUtf16CodeUnit() {
        val random = java.util.Random(1969)
        repeat(128) {
            val seed = Integer.toHexString(random.nextInt())
            val text = "✅汉字👋" + random.nextLong()
            var a = 0x811c9dc5.toInt()
            var b = 0x01000193
            for ((i, c) in "$seed>$text".withIndex()) {
                a = (a xor c.code) * 0x01000193
                b = (b xor (c.code + when {
                    i < seed.length -> 17
                    i > seed.length -> 31
                    else -> 0
                })) * 0x85ebca6b.toInt()
            }
            assertEquals(java.lang.String.format(java.util.Locale.US, "%08x%08x", a, b),
                DeepSeekArchiveCodec.hashStep(seed, text))
        }
    }

    @Test
    fun streamedIndexMatchesSuccessfulEntriesFromASinglePass() {
        val cache = temp.newFolder()
        val archive = temp.newFile()
        val rejected = setOf(0, 503, 1023)
        var loaded = 0
        val messages = round(1)
        val source = (0 until 1024).asSequence().map { i ->
            ChatSession(id = UUID(0, i.toLong()).toString(), title = if (i == 1) "" else "第${i}行\n\"记忆\"",
                isPinned = i % 2 == 0, messages = messages, createdAt = 0L, updatedAt = 1L)
        }.constrainOnce().asIterable()
        val report = archive.outputStream().use { output ->
            DeepSeekArchiveCodec.exportSessionsToZipStream(output, source, cacheDirectory = cache) { session ->
                val position = loaded++
                if (position in rejected) error("unreadable row")
                session
            }
        }
        assertEquals(1024, loaded)
        assertEquals(1021, report.exportedSessions)
        assertEquals(3, report.skippedSessions)
        assertTrue(cache.listFiles()!!.isEmpty())
        ZipFile(archive).use { zip ->
            val names = zip.entries().asSequence().map { it.name }.toList()
            assertEquals("manifest.json", names.first())
            assertEquals(3, JSONObject(zip.readJson(names.first())).getInt("export_format_version"))
            assertEquals("chat_session_index.json", names.last())
            val index = JSONArray(zip.readJson(names.last()))
            assertEquals(report.exportedSessions, index.length())
            assertEquals(index.length() + 2, names.size)
            (0 until 1024).filterNot { it in rejected }.forEachIndexed { row, i ->
                val entry = index.getJSONObject(row)
                val id = UUID(0, i.toLong()).toString()
                assertEquals("chat_sessions/$id.json", names[row + 1])
                assertEquals(id, entry.getString("id"))
                if (i == 1) assertTrue(entry.isNull("title")) else assertEquals("第${i}行\n\"记忆\"", entry.getString("title"))
                assertEquals(i % 2 == 0, entry.getBoolean("pinned"))
                assertEquals(2, entry.getInt("message_count"))
                assertEquals("1970-01-01T00:00:00.000Z", entry.getString("inserted_at"))
                assertEquals("1970-01-01T00:00:00.001Z", entry.getString("updated_at"))
            }
        }
    }

    @Test
    fun exportCleansPrivateCacheAndPropagatesCancellationAndOutputFailure() {
        val cache = temp.newFolder()
        val cancelled = runCatching {
            temp.newFile().outputStream().use { output ->
                DeepSeekArchiveCodec.exportSessionsToZipStream(output, listOf(localSession()), cacheDirectory = cache) {
                    assertTrue(cache.listFiles()!!.isNotEmpty())
                    throw CancellationException("cancelled")
                }
            }
        }
        assertTrue(cancelled.exceptionOrNull() is CancellationException)
        assertTrue(cache.listFiles()!!.isEmpty())
        val failingOutput = object : OutputStream() {
            override fun write(b: Int) = throw IOException("out of space")
        }
        val failed = runCatching {
            DeepSeekArchiveCodec.exportSessionsToZipStream(failingOutput,
                (1..120).asSequence().map { ChatSession() }.asIterable(), cacheDirectory = cache)
        }
        assertTrue(failed.exceptionOrNull() is IOException)
        assertTrue(cache.listFiles()!!.isEmpty())
    }

    @Test
    fun concurrentExportsKeepTheirIndexesSeparate() {
        val cache = temp.newFolder()
        val barrier = CyclicBarrier(2)
        val pool = Executors.newFixedThreadPool(2)
        val archives = listOf(temp.newFile(), temp.newFile())
        try {
            val tasks = archives.mapIndexed { i, archive ->
                pool.submit<ArchiveExportSummary> {
                    archive.outputStream().use { output ->
                        DeepSeekArchiveCodec.exportSessionsToZipStream(output,
                            listOf(ChatSession(title = "archive-$i")), cacheDirectory = cache) {
                            barrier.await(30, TimeUnit.SECONDS)
                            it
                        }
                    }
                }
            }
            tasks.forEachIndexed { i, task ->
                assertEquals(1, task.get(45, TimeUnit.SECONDS).exportedSessions)
                ZipFile(archives[i]).use { zip ->
                    val index = JSONArray(zip.readJson("chat_session_index.json"))
                    assertEquals(1, index.length())
                    assertEquals("archive-$i", index.getJSONObject(0).getString("title"))
                }
            }
        } finally {
            pool.shutdownNow()
        }
        assertTrue(cache.listFiles()!!.isEmpty())
    }

    @Test
    fun probeFindsSplitHeadersWithoutReadingPastOneMiB() {
        val file = temp.newFile()
        val header = byteArrayOf(0x50, 0x4b, 0x03, 0x04)
        for (offset in listOf(1, 508, 509, 510, 511, 512, 33275, 1048572)) {
            file.writeBytes(ByteArray(offset) + header)
            val probe = DeepSeekArchiveCodec.probeArchiveFile(file)
            assertEquals(DetectedArchiveFormat.ZIP_WITH_PREAMBLE, probe.format)
            assertEquals(offset.toLong(), probe.zipStartOffset)
        }
        file.writeBytes(ByteArray(1048573) + header)
        assertEquals(DetectedArchiveFormat.UNKNOWN, DeepSeekArchiveCodec.probeArchiveFile(file).format)
        file.writeBytes(header)
        assertEquals(DetectedArchiveFormat.ZIP, DeepSeekArchiveCodec.probeArchiveFile(file).format)
        file.writeText("[{}]")
        assertEquals(DetectedArchiveFormat.JSON, DeepSeekArchiveCodec.probeArchiveFile(file).format)
    }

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
