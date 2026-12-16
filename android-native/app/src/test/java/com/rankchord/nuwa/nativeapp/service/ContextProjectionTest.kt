package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.junit.Assert.*
import org.junit.Test
import com.rankchord.nuwa.nativeapp.service.ContextCompaction as CC

class ContextProjectionTest {
    private fun turns(count: Int, text: (Int) -> String = { "继续 $it" }) = (1..count).flatMap { n ->
        listOf(ChatMessage(id = "u$n", role = "user", content = text(n)),
            ChatMessage(id = "a$n", role = "assistant", content = "答复 $n"))
    }
    private val span = CompactionSpan(startMessageId = "u1", endMessageId = "a8", title = "记忆",
        summary = "短摘要", coveredRounds = 8, originalTokensEstimate = 1200, summaryTokensEstimate = 4)
    private fun file(name: String, bytes: Long) = FileAttachment(name = name, localFileName = name,
        size = bytes, isImage = name.endsWith(".png"), mimeType = "application/octet-stream")

    @Test fun anUnknownSizeDocxUsesLocalLengthAndCompressedBytesNeverProveItCanFit() {
        val doc = file("rules.docx", 0)
        val messages = turns(10).map { if (it.id == "u1") it.copy(files = listOf(doc)) else it }
        val session = ChatSession(messages = messages, compactions = listOf(span))
        val current = ChatMessage(role = "user", content = "继续")
        val result = ContextRouting.select(messages, session, current, true, false) { 4600L }
        assertTrue(result.keepLongContext && result.omitExtended)
        assertEquals(1, result.stats.carriedDocs)
        val missing = ContextRouting.select(messages, session, current, true, false) { null }
        assertEquals(0, missing.stats.carriedDocs)
        assertEquals(1, missing.stats.omittedDocuments)
        assertFalse(CC.shouldRelease1MMode(1000, 1, listOf(ProjectedContextItem.Compaction(span, listOf(doc.copy(size = 4600))))))
        assertTrue(CC.shouldRelease1MMode(1000, 1, listOf(ProjectedContextItem.Compaction(span, listOf(file("rules.txt", 4600))))))
        assertFalse(ContextRouting.select(messages, session, current, true, true) { 4600L }.omitExtended)
    }

    @Test fun fortyPlusTwoIsRebalancedWithoutMovingTheProtectedTail() {
        val all = turns(50)
        val groups = CC.selectBatchCompactionTargets(all, null, false)
        assertEquals(listOf(21, 21), groups.map { it.rounds.size })
        assertEquals(CC.contextRounds(all).take(42), groups.flatMap { it.rounds })
        val anchor = groups.first().copy(previousSummaries = listOf(span))
        assertEquals(listOf(span), CC.splitCompactionTarget(anchor)!!.second.previousSummaries)
    }

    @Test fun openingRuleSurvivesEqualPrioritiesAndTheLimitsAreVisible() {
        val all = turns(10).map { msg ->
            if (msg.role == "user") msg.copy(content = "规则", files = listOf(file("${msg.id}.png", 400)) +
                if (msg.id == "u1") listOf(file("要求.txt", 81 * 1024L)) else emptyList())
            else msg
        }
        val stats = CC.inspectContextStats(all, listOf(span), null)
        assertEquals(6, stats.carriedImages)
        assertEquals(2, stats.omittedImages)
        assertEquals(1, stats.oversizedRuleDocuments)
        assertEquals(1, stats.omittedDocuments)
        val result = CC.projectContextItems(all, listOf(span)).first() as ProjectedContextItem.Compaction
        assertTrue(result.carriedFiles.any { it.name == "u1.png" })
        assertFalse(result.carriedFiles.any { !it.isImage })
    }

    @Test fun multiwordAndLongChineseKeywordsWakeRecallOnlyForMatchingPhrases() {
        for (word in listOf("九转还魂丹", "太虚幻境", "Project Alpha")) {
            val all = turns(10) { if (it == 3) "线索是 $word" else "对话 $it" }
            val memory = listOf(span.copy(keywords = listOf(word)))
            assertEquals(listOf(3), CC.recallRelevantHistory("查一下 ${word.uppercase()}", all, memory)?.roundNumbers)
            if (word.startsWith("Project")) {
                assertNull(CC.recallRelevantHistory("project alphabet", all, memory))
            }
            val repeated = all + turns(1) { word }.map { it.copy(id = "tail-${it.id}") }
            assertNull(CC.recallRelevantHistory(word, repeated, memory))
        }
    }

    @Test fun contemporaryFictionCuesDoNotForceTechnicalSupportIntoCreativeMode() {
        val artistic = turns(3) { "旁白与内心独白，续写雨夜" }
        assertEquals(CompactionScene.CREATIVE, CC.detectScene(CC.contextRounds(artistic)))
        assertEquals(CompactionScene.GENERAL, CC.detectScene(CC.contextRounds(turns(9) { "检查项目的数据库迁移" })))
    }

    @Test fun residualPerChunkBudgetAlsoKeepsTailOfLastDocument() {
        val docList = (1..3).map { file("$it.txt", 12_000) }
        val messages = turns(12).map { if (it.id == "u1") it.copy(files = docList) else it }
        val target = CC.selectBatchCompactionTargets(messages, null, false).first()
        val prompt = CC.buildCompactionUserPrompt(target.scene, target) {
            "开始-${it.name}" + "甲".repeat(9000) + "末尾-${it.name}"
        }
        assertTrue(prompt.contains("开始-3.txt") && prompt.contains("末尾-3.txt"))
        assertTrue(prompt.count { it == '甲' } < 16_000)
    }
}
