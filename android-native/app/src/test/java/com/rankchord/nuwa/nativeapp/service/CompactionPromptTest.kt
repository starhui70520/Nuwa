package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import java.io.IOException
import java.util.concurrent.CancellationException
import org.junit.Assert.*
import org.junit.Test

/**
 * 上下文压缩提示词构造与场景识别（`CompactionPrompt` / `CompactionScenes`）单元测试。
 *
 * - 模块职责：验证 `ContextCompaction.buildCompactionUserPrompt`、`compactionSystemPrompt` 与 `detectScene`
 *   在超大规则附件首尾预算分配、重复重发附件去重、图片与排除项跳过、不可读文档降级与取消传播，以及创作/陪伴场景精确识别上的约束。
 * - 调用链与依赖：被 `SponsoredSummarizer` 与 `ContextCompaction` 在生成历史分段摘要前调用，读取 `AttachmentStore` 文档摘录并驱动摘要模型。
 * - 核心约束：
 *   1. 后轮上传的超大规则文本（> 80 KiB `.txt`）优先获得摘录预算，同时严禁改变原始对话轮次顺序；多个超大规则共享总预算并同时保留各自开头与结尾条款。
 *   2. 重复上传的同源附件只占用 1 个摘录槽位（取最新一次），跳过 `excludeFromMemory = true` 与图片（明确提示模型不猜测图片/不可读文档内容），且 `CancellationException` 必须原样抛出。
 *   3. 单次明确的创作或情感陪伴请求即可进入 `CREATIVE` 场景，但技术引号标签（如统计按钮点击）或助手示例文案不得误判为用户创作意图。
 */
class CompactionPromptTest {
    /** 构造指定名称与字节大小的纯文本测试附件模型。 */
    private fun file(name: String, size: Long = 10_000) = FileAttachment(
        id = name, localFileName = name, name = name, size = size, isImage = false, mimeType = "text/plain",
    )

    /** 构造图片附件，验证仅文件名中的规则词不会触发规则账本门禁。 */
    private fun imageFile(name: String) = file(name).copy(isImage = true, mimeType = "image/png")

    /** 构造包含单轮用户提问（可带附件）与助手简短回复的 `ContextRound`。 */
    private fun turn(text: String, files: List<FileAttachment> = emptyList(), answer: String = "已了解") =
        ContextRound(ChatMessage(role = "user", content = text, files = files),
            ChatMessage(role = "assistant", content = answer))

    /** 自动识别轮次场景并构建对应的上下文压缩用户提示词。 */
    private fun prompt(rounds: List<ContextRound>, read: ((FileAttachment) -> String?)? = null): String {
        val scene = ContextCompaction.detectScene(rounds)
        val target = CompactionTarget(0, rounds.lastIndex, rounds, scene, "记忆", 24_000, emptyList())
        return ContextCompaction.buildCompactionUserPrompt(scene, target, read)
    }

    /**
     * 验证后续轮次中的超大规则文件（> 80 KiB）优先读取并保留首尾文本，同时对话正文仍保持原始时间顺序且总摘录字符数不超过单块上限。
     */
    @Test fun oversizedLaterRuleWinsExcerptSpaceWithoutMovingTheConversation() {
        val ordinary = (1..3).map { file("资料$it.txt") }
        val rule = file("规则.txt", 81 * 1024L)
        val reads = mutableListOf<String>()
        val text = prompt(listOf(turn("开场资料", ordinary), turn("补充", listOf(rule)))) {
            reads.add(it.name)
            "开头${it.id}" + "◇".repeat(9000) + "结尾${it.id}"
        }
        assertEquals(rule.name, reads.first())
        assertTrue(text.contains("开头规则.txt") && text.contains("结尾规则.txt"))
        assertTrue(text.indexOf("开场资料") < text.indexOf("开头规则.txt"))
        assertTrue(text.count { it == '◇' } in 1..ContextCompaction.MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK)
        val ruleNote = text.substringAfter("开头规则.txt").substringBefore("结尾规则.txt")
        assertTrue(ruleNote.length < ContextCompaction.MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE)
    }

    /**
     * 验证同一轮包含 4 个 100KB 超大规则文件时均分单块摘录预算、完整保留每份规则的首尾锚点，并校验 `isOversizedRuleText` 仅针对 > 80 KiB 纯文本生效（排除 `.docx`）。
     */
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

    /**
     * 验证未知大小的同源规则文件被用户重发时仅在重发处读取一次摘录，自动忽略 `excludeFromMemory` 附件并在遇到图片时写入「不猜测图片内容」安全指令。
     */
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

    /** 同源规则文件以新附件 ID 重传时，分类清单必须指向最新出现的附件。 */
    @Test fun repeatedRuleWithSameDedupKeyUsesLatestClassificationId() {
        val old = file("规则手册.md").copy(id = "old-id", localFileName = "same-content.md")
        val latest = file("规则手册.md").copy(id = "latest-id", localFileName = "same-content.md")
        val text = prompt(listOf(
            turn("按规则手册执行，继续写这个故事", listOf(old)),
            turn("继续按规则手册执行，推进剧情", listOf(latest)),
        )) { "规则正文${it.id}".repeat(12) }
        assertTrue(text.contains("\"latest-id\": 《规则手册.md》"))
        assertFalse(text.contains("\"old-id\": 《规则手册.md》"))
    }

    /**
     * 验证单个规则文件抛出 `IOException` 时标记「不猜测文档内容」并把摘录配额让给同轮其他可读文档，而 `CancellationException` 绝不被吞掉。
     */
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

    /**
     * 验证单轮清晰的文学创作、故事续写、情绪倾诉或人称/视角设定无需重复多次即可直接识别为 `CompactionScene.CREATIVE`。
     */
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

    /**
     * 验证技术讨论中被引号包裹的陪伴词条或仅出现在助手回答示例中的句子不会误触发 `CREATIVE` 模式，但同一会话早期确有创作请求时仍能继承创作场景。
     */
    @Test fun quotedTechnicalLabelsAndAnAssistantExampleDoNotCreateAUserRequest() {
        val technical = List(5) { turn("统计“陪我聊聊”的点击次数，设定缓存时长。") }
        assertEquals(CompactionScene.GENERAL, ContextCompaction.detectScene(technical))
        assertEquals(CompactionScene.GENERAL, ContextCompaction.detectScene(listOf(
            turn("给我一个按钮文案示例。", answer = "能陪我聊聊吗？")
        )))
        assertEquals(CompactionScene.CREATIVE, ContextCompaction.detectScene(technical,
            sessionRounds = listOf(turn("请写一篇散文。")) + technical))
    }

    /**
     * 验证创作/陪伴系统提示词严守未知性别/关系不脑补、仅提取用户明确约束及适用范围的原则，且在无附件约束时不硬塞 `### 0.` 空章节。
     */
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

    /** 有明确规则附件时，压缩指令必须要求逐条生成硬性规则账本。 */
    @Test fun explicitRuleAttachmentRequiresRuleLedger() {
        val text = prompt(listOf(turn("请严格执行附件中的规则，继续写这个故事", listOf(file("创作规则.md"))))) {
            "每次回复先写地点和时间，末尾保留动作。".repeat(4)
        }
        assertTrue(text.contains("### 0. 硬性规则账本"))
        assertTrue(text.contains("逐条记录用户明确要求的原文规则"))
        assertTrue(ContextCompaction.compactionSystemPrompt(CompactionScene.CREATIVE)
            .contains("不能只写“遵循此前规则”"))
    }

    /** 提示词层与提交守卫层对图片规则名和排除附件保持相同判定。 */
    @Test fun excludedOrImageRuleNamesDoNotForceLedger() {
        val excluded = prompt(listOf(turn("普通对话", listOf(file("规则.txt").copy(excludeFromMemory = true)))))
        val image = prompt(listOf(turn("普通对话", listOf(imageFile("规则.png")))))
        assertFalse(excluded.lineSequence().any { it.contains("硬性规则账本") })
        assertFalse(image.lineSequence().any { it.contains("硬性规则账本") })
    }
}
