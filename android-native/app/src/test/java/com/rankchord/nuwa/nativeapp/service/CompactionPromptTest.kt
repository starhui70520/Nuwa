package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.io.IOException
import java.util.concurrent.CancellationException
import org.junit.Assert.*
import org.junit.Test

class CompactionPromptTest {
    private fun file(name: String, size: Long = 10_000) = FileAttachment(
        id = name, localFileName = name, name = name, size = size, isImage = false, mimeType = "text/plain",
    )

    private fun turn(text: String, files: List<FileAttachment> = emptyList(), answer: String = "已了解") =
        ContextRound(ChatMessage(role = "user", content = text, files = files),
            ChatMessage(role = "assistant", content = answer))

    private fun prompt(rounds: List<ContextRound>, read: ((FileAttachment) -> String?)? = null): String {
        val scene = ContextCompaction.detectScene(rounds)
        val target = CompactionTarget(0, rounds.lastIndex, rounds, scene, "记忆", 24_000, emptyList())
        return ContextCompaction.buildCompactionUserPrompt(scene, target, read)
    }

    @Test fun oversizedLaterRuleWinsExcerptSpaceWithoutMovingTheConversation() {
        val ordinary = (1..3).map { file("资料$it.txt") }
        val rule = file("要求.txt", 81 * 1024L)
        val reads = mutableListOf<String>()
        val text = prompt(listOf(turn("开场资料", ordinary), turn("补充", listOf(rule)))) {
            reads.add(it.name)
            "开头${it.id}" + "◇".repeat(9000) + "结尾${it.id}"
        }
        assertEquals(rule.name, reads.first())
        assertTrue(text.contains("开头要求.txt") && text.contains("结尾要求.txt"))
        assertTrue(text.indexOf("开场资料") < text.indexOf("开头要求.txt"))
        assertTrue(text.count { it == '◇' } in 1..ContextCompaction.MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK)
        val ruleNote = text.substringAfter("开头要求.txt").substringBefore("结尾要求.txt")
        assertTrue(ruleNote.length < ContextCompaction.MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE)
    }

    @Test fun oversizedRulesShareTheBudgetAndKeepBothEndsEvenInOneTurn() {
        val files = (1..4).map { file("约定$it.txt", 100_000L) }
        val text = prompt(listOf(turn("这些是写作规则", files))) {
            "first-${it.id}" + "◆".repeat(10_000) + "last-${it.id}"
        }
        for (doc in files) {
            assertTrue(text.contains("first-${doc.id}"))
            assertTrue(text.contains("last-${doc.id}"))
        }
        assertTrue(text.count { it == '◆' } <= ContextCompaction.MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK)
        assertFalse(ContextCompaction.isOversizedRuleText(file("规则.txt"), 80 * 1024L))
        assertTrue(ContextCompaction.isOversizedRuleText(file("规则.TXT"), 80 * 1024L + 1))
        assertFalse(ContextCompaction.isOversizedRuleText(file("规则.docx"), 90 * 1024L))
    }

    @Test fun explicitlyRepeatedUnknownSizeRuleUsesOneSlotAndSkipsPhotosAndOptOuts() {
        val doc = file("附件.txt", 0)
        val repeated = doc.copy(id = "resent")
        val photo = file("截图.png").copy(isImage = true)
        val excluded = file("排除.txt").copy(excludeFromMemory = true)
        val reads = mutableListOf<String>()
        val text = prompt(listOf(
            turn("开场", listOf(doc, excluded, photo)),
            turn("后续按这份规则", listOf(repeated)),
        )) {
            reads.add(it.id)
            "唯一摘录"
        }
        assertEquals(listOf("resent"), reads)
        assertEquals(1, Regex("唯一摘录").findAll(text).count())
        assertTrue(text.indexOf("后续按这份规则") < text.indexOf("唯一摘录"))
        assertFalse(text.contains(excluded.name))
        assertTrue(text.contains("不猜测图片内容"))
    }

    @Test fun unreadableRuleLeavesSpaceForTheNextDocumentAndCancellationPropagates() {
        val turns = listOf(turn("处理材料", listOf(file("说明.txt"), file("规则.txt"))))
        val text = prompt(turns) {
            if (it.name == "规则.txt") throw IOException()
            "仍然可读"
        }
        assertTrue(text.contains("仍然可读"))
        assertTrue(text.contains("不猜测文档内容"))
        assertThrows(CancellationException::class.java) { prompt(turns) { throw CancellationException() } }
    }

    @Test fun aSingleClearCreativeOrCompanionshipRequestDoesNotRequireRepetition() {
        for (request in listOf(
            "请写一段关于下班路上的散文。", "帮我续写这个故事。", "今天很难过，能陪我聊聊吗？",
            "先别提建议，可以陪陪我吗？", "我有点累，抱抱我。",
        )) {
            assertEquals(request, CompactionScene.CREATIVE, ContextCompaction.detectScene(listOf(turn(request))))
        }
        assertEquals(CompactionScene.CREATIVE,
            ContextCompaction.detectScene(listOf(turn("现代都市，第一人称，注重心理描写。"))))
    }

    @Test fun quotedTechnicalLabelsAndAnAssistantExampleDoNotCreateAUserRequest() {
        val technical = List(5) { turn("统计“陪我聊聊”的点击次数，设定缓存时长。") }
        assertEquals(CompactionScene.GENERAL, ContextCompaction.detectScene(technical))
        assertEquals(CompactionScene.GENERAL, ContextCompaction.detectScene(listOf(
            turn("给我一个按钮文案示例。", answer = "能陪我聊聊吗？")
        )))
        assertEquals(CompactionScene.CREATIVE, ContextCompaction.detectScene(technical,
            sessionRounds = listOf(turn("请写一篇散文。")) + technical))
    }

    @Test fun creativeInstructionsKeepScopeWithoutTurningExamplesIntoARequiredChecklist() {
        val conversation = listOf(turn("今天想安静一下，能陪我聊聊吗？"))
        val system = ContextCompaction.compactionSystemPrompt(ContextCompaction.detectScene(conversation))
        val text = prompt(conversation)
        assertTrue(system.contains("未明确的性别、代词与关系保持未知"))
        assertTrue(system.contains("只有用户明确要求遵守的约束"))
        assertTrue(system.contains("适用范围"))
        assertTrue(text.contains("不套用剧情模板"))
        assertTrue(text.contains("没有明确要求就省略"))
        assertFalse(text.lineSequence().any { it.trimStart().startsWith("### 0.") })
        assertTrue(text.contains("<!-- KEYWORDS:"))
        val general = prompt(listOf(turn("请解释表格的统计方法。")))
        assertFalse(general.lineSequence().any { it.trimStart().startsWith("### 0.") })
        assertTrue(ContextCompaction.compactionSystemPrompt(CompactionScene.GENERAL)
            .contains("只有用户明确要求遵守的约束"))
    }
}
