package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SearchTokenizer
import com.rankchord.nuwa.nativeapp.model.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.util.zip.ZipFile

class ReplyEditsTest {
    @get:Rule val temp = TemporaryFolder()
    private val wrong = "ORIGINAL_0917"
    private val right = "南门九点开门。\n\n我们八点五十出发。"
    private val hiddenThought = "PRIVATE_4519"
    private val receipt = MessageTokenUsage(805, 55, 22, 795, 0)
    private fun question(n: Int) = ChatMessage(id = "q$n", role = "user", content = "第 $n 个问题")
    private fun reply(n: Int) = ChatMessage(
        id = "a$n", role = "assistant", content = wrong, reasoning = hiddenThought,
        usage = receipt, billingSource = "rankai", stopReason = "stop",
        blocks = listOf(ReplyBlock.Thinking(text = hiddenThought), ReplyBlock.Text(text = wrong)),
    )
    private fun chat(n: Int = 1, character: Boolean = false) = ChatSession(title = "Preview").appendBranch(
        null, buildList {
            if (character) add(ChatMessage(id = "start", role = "assistant", content = "你好"))
            for (i in 1..n) { add(question(i)); add(reply(i)) }
        },
    )
    private fun ChatSession.a(n: Int = 1) = messages.single { it.id == "a$n" }
    private fun ChatSession.edit(text: String?, n: Int = 1) = ReplyEdits.apply(this, ReplyEdits.begin(this, a(n)), text)
    private fun span(end: Int, disabled: Boolean = false) = CompactionSpan(
        id = "s$end", startMessageId = "q1", endMessageId = "a$end", title = "Gate", summary = wrong,
        coveredRounds = end, originalTokensEstimate = 200, summaryTokensEstimate = 50, disabled = disabled, updatedAt = 100,
    )
    private fun assertBlocked(problem: ReplyEdits.Problem, task: () -> Unit) {
        val failure = runCatching { task() }.exceptionOrNull()
        assertEquals(problem, (failure as? ReplyEdits.Blocked)?.problem)
    }

    @Test fun firstOriginalSurvivesRepeatedCorrectionsDiskAndRestoration() {
        for (role in listOf(false, true)) {
            val start = chat(2, role)
            val saved = start.edit("九点。").edit(right)
            assertEquals(start.messages.map { it.id }, saved.messages.map { it.id })
            assertEquals(start.a().parentId, saved.a().parentId)
            assertEquals(start.a().selectedChildId, saved.a().selectedChildId)
            assertEquals(start.a().createdAt, saved.a().createdAt)
            assertEquals(start.a().usage, saved.a().usage)
            assertEquals("rankai", saved.a().billingSource)
            assertEquals(hiddenThought, saved.a().fullThinkingContent)
            assertEquals(right, saved.a().content)
            assertEquals(right, ReplyPresentation.build(saved.a()).copyAnswer)
            assertEquals(wrong, saved.a().replyEdit!!.original)
            assertEquals(start.a(2).content, saved.a(2).content)
            val disk = ChatDatabase.decodeSession(ChatDatabase.encodeSession(saved), strict = true)
            assertEquals(saved.a().replyEdit, disk.a().replyEdit)
            assertEquals(right, disk.a().fullTextContent)
            val restored = disk.edit(null)
            assertNull(restored.a().replyEdit)
            assertEquals(wrong, restored.a().fullTextContent)
            assertEquals(hiddenThought, restored.a().fullThinkingContent)
        }
    }

    @Test fun retryRollbackAndOpenersRetainTheCorrectRoleReply() {
        val s = chat(character = true).edit(right)
        assertFalse(ReplyEdits.eligible(s.visibleMessages().first()))
        val retry = s.beginCharacterRetry(s.a(), ChatMessage(role = "assistant", status = ReplyStatus.PENDING))
        assertEquals(s.a(), retry.durableSnapshot().a())
        assertBlocked(ReplyEdits.Problem.UNAVAILABLE) { ReplyEdits.begin(retry, s.a()) }
        fun finish(status: ReplyStatus) = retry.copy(messages = retry.messages.map {
            if (it.id != "a1") it else it.copy(content = "new", status = status, stopReason = "stop")
        }).resolveCharacterRetry()
        assertEquals(s.a(), finish(ReplyStatus.ERROR).a())
        assertNull(finish(ReplyStatus.DONE).a().replyEdit)
    }

    @Test fun correctedSearchDoesNotMatchTheSupersededThinkingOrThePrivateArchive() {
        val saved = chat().edit(right)
        assertEquals("", saved.a().searchableThinking)
        val raw = ChatDatabase.encodeSession(saved)
        assertEquals(right, SearchTokenizer.extractMessageTextFromSessionJson(raw, "a1"))
        val index = ChatDatabase.buildSearchBodyLower(saved)
        assertFalse(index.contains(wrong.lowercase()) || index.contains(hiddenThought.lowercase()))
        assertTrue(index.contains(right))
        val restored = saved.edit(null)
        assertEquals(hiddenThought, restored.a().searchableThinking)
        assertTrue(SearchTokenizer.extractMessageTextFromSessionJson(ChatDatabase.encodeSession(restored), "a1")!!.contains(hiddenThought))
    }

    @Test fun activeSummariesOnAnyDescendantBlockEditsButRestoredOnesAreInvalidated() {
        val other = chat(2).appendBranch("a1", listOf(question(3), reply(3)))
        val protected = other.copy(compactions = listOf(span(2)))
        assertTrue(protected.visibleMessages().any { it.id == "a3" })
        assertBlocked(ReplyEdits.Problem.SUMMARIZED) { protected.edit(right) }
        val s = FixedMemories.save(other.copy(compactions = listOf(span(2, true))), "请改走南门", messageId = "a1")!!
        val stale = s.copy(messages = s.messages.map {
            if (it.id == "a3") it.copy(recalledMemory = RecalledMemory(listOf(1), emptyList(), wrong)) else it
        })
        val draft = ReplyEdits.begin(stale, stale.a())
        assertTrue(draft.shared && draft.hasPinnedCopy)
        assertEquals(setOf("s2"), draft.disabledSummaries)
        val result = ReplyEdits.apply(stale, draft, right)
        assertEquals(s.fixedMemories, result.fixedMemories)
        assertTrue(result.compactions.isNullOrEmpty())
        assertNull(result.a(3).recalledMemory)
        for (n in 2..3) {
            assertEquals(805, result.a(n).usage!!.inputTokens)
            assertNull(result.a(n).usage!!.measuredInput)
        }
        assertBlocked(ReplyEdits.Problem.CHANGED) { ReplyEdits.apply(result, draft, "stale editor") }
    }

    @Test fun threeThousandRoundsAllowRecentCorrectionsWithoutChangingCompressedHistory() {
        for (role in listOf(false, true)) {
            val s = chat(3000, role).copy(compactions = listOf(span(2997)))
            assertBlocked(ReplyEdits.Problem.SUMMARIZED) { s.edit(right, 2877) }
            val result = s.edit(right, 2998)
            assertEquals(s.compactions, result.compactions)
            assertEquals(right, result.a(2998).fullTextContent)
            assertEquals(s.a(2997), result.a(2997))
            assertEquals(s.a(3000).content, result.a(3000).content)
        }
    }

    @Test fun boundsAndUnsupportedKindsFailClosed() {
        val m = chat().a()
        listOf(
            m.copy(role = "user"), m.copy(parentId = null), m.copy(stopReason = "refusal"),
            m.copy(status = ReplyStatus.PENDING), m.copy(status = ReplyStatus.STOPPED),
            m.copy(status = ReplyStatus.ERROR), m.copy(stopReason = "max_tokens"),
            m.copy(blocks = listOf(ReplyBlock.Text(text = "No", isTemplate = true))),
            m.copy(blocks = listOf(ReplyBlock.WebSearchResult(toolUseId = "t"))),
            m.copy(blocks = emptyList(), content = "   "),
        ).forEach { assertFalse(ReplyEdits.eligible(it)) }
        assertTrue(ReplyEdit.validText("🍎".repeat(16384)))
        assertFalse(ReplyEdit.validText("🍎".repeat(16384) + "x"))
        assertFalse(ReplyEdit.validText(" \n"))
        assertFalse(ReplyEdit.validText("a\u0000b"))
        assertNull(ReplyEdit.parse(JSONObject().put("edited_at", "1")))
        assertNull(ReplyEdit.parse(JSONObject().put("edited_at", -1)))
    }

    @Test fun originalRequiresUniqueAncestorsEvenIfTheLeafIdMatches() {
        val incoming = chat().edit(right)
        val shared = incoming.copy(messages = incoming.messages.map {
            it.copy(replyEdit = it.replyEdit?.copy(original = null))
        })
        val paths = mapOf("q1" to "root", "a1" to "leaf")
        fun duplicateRoot(s: ChatSession) = s.copy(messages = s.messages + question(2).copy(content = question(1).content))
        val ambiguous = paths + ("q2" to "root")
        assertEquals(wrong, ArchiveSupplement.restore(shared, incoming, paths, paths).a().replyEdit!!.original)
        assertNull(ArchiveSupplement.restore(duplicateRoot(shared), incoming, ambiguous, paths).a().replyEdit!!.original)
        assertNull(ArchiveSupplement.restore(shared, duplicateRoot(incoming), paths, ambiguous).a().replyEdit!!.original)
        assertNull(ArchiveSupplement.recoverOriginal(shared.a().copy(replyEdit = null), incoming.a()))
        assertNull(ArchiveSupplement.recoverOriginal(shared.a().copy(parentId = null), incoming.a()))
    }

    @Test fun zipPrivacySelectedAndFullMarkdownAndIncrementalPrivateRestore() {
        val s = chat().edit(right)
        fun roundTrip(full: Boolean): ChatSession {
            val file = temp.newFile()
            file.outputStream().use { DeepSeekArchiveCodec.exportSessionsToZipStream(it, listOf(s), localBackup = full) }
            val body = ZipFile(file).use { zip ->
                val item = zip.entries().asSequence().single { it.name.startsWith("chat_sessions/") && it.name.endsWith(".json") }
                zip.getInputStream(item).bufferedReader().readText()
            }
            assertEquals(full, body.contains(wrong))
            assertEquals(full, body.contains(hiddenThought))
            assertTrue(body.contains(ReplyEdit.ARCHIVE_KEY))
            return DeepSeekArchiveCodec.importFromZipFileDetailed(file).sessions.single()
        }
        val ordinary = roundTrip(false)
        val full = roundTrip(true)
        val redacted = ordinary.visibleMessages().last()
        assertEquals(right, redacted.fullTextContent)
        assertNotNull(redacted.replyEdit)
        assertNull(redacted.replyEdit!!.original)
        val next = ReplyEdits.apply(ordinary, ReplyEdits.begin(ordinary, redacted), "第三版")
        assertNull(next.visibleMessages().last().replyEdit!!.original)
        val merged = DeepSeekArchiveCodec.mergeSessions(listOf(full), listOf(ordinary)) { it }.mergedSessions.single()
        assertEquals(wrong, merged.visibleMessages().last().replyEdit!!.original)
        assertEquals(hiddenThought, merged.visibleMessages().last().fullThinkingContent)
        val reverse = DeepSeekArchiveCodec.mergeSessions(listOf(ordinary), listOf(merged)) { it }.mergedSessions.single()
        assertEquals(merged.visibleMessages(), reverse.visibleMessages())
        val different = full.visibleMessages().last().let { it.copy(replyEdit = it.replyEdit!!.copy(editedAt = 10)) }
        assertNull(ArchiveSupplement.recoverOriginal(redacted, different))
        val selected = DeepSeekArchiveCodec.exportSelectedRoundsToMarkdown(s.title, ContextCompaction.contextRounds(s.visibleMessages()))
        val output = ByteArrayOutputStream()
        DeepSeekArchiveCodec.writeSessionsToMarkdown(output, listOf(s))
        for (md in listOf(selected, output.toString("UTF-8"))) {
            assertTrue(md.contains(right) && md.contains("已编辑"))
            assertFalse(md.contains(wrong) || md.contains(hiddenThought))
        }
    }
}
