package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import org.junit.Assert.*
import org.junit.Test
import com.rankchord.nuwa.nativeapp.service.ContextCompaction as CC

/**
 * 上下文路由选择、批次均衡拆分与长词短语精确召回测试套件（`ContextProjectionTest`）。
 *
 * - 模块职责：验证 `ContextRouting.select` 与 `ContextCompaction` 在未知声明大小 `.docx` 本地文件长度回查、
 *   1M 长上下文保持、50 轮（42 轮可压）双批均衡切分、开篇规则同优先级胜出与省略计数暴露、多词/四字中文专有名词边界召回、现代小说词条与技术排障场景区分，以及分块残余预算保留末份文档结尾上的不变量。
 * - 调用链与依赖：由 `ChatViewModel` 发送消息前构建请求上下文时调用，联动 `ContextRouting` 与 `ContextCompaction`。
 * - 核心约束：
 *   1. 元数据 `size = 0` 的 `.docx` 必须回查本地磁盘真实字节数；由于 `.docx` 为 ZIP 压缩容器，即使压缩后仅 4.6KB 也不能仅凭压缩体积断定解压后无需 1M 模式（除非已确认缺失本地文件并计入 `omittedDocuments`）。
 *   2. 42 轮待压缩历史应均衡拆分为 `21 + 21` 而非 `40 + 2`，且严禁触碰末尾 8 轮受保护原文。
 *   3. 英文多词短语（如 `Project Alpha`）必须按词边界匹配（不误召回 `project alphabet`），且关键词若已出现在未压缩尾部则不再重复召回。
 */
class ContextProjectionTest {
    /** 生成指定轮数的标准问答消息序列，支持按轮次号定制用户提问内容。 */
    private fun turns(count: Int, text: (Int) -> String = { "继续 $it" }) = (1..count).flatMap { n ->
        listOf(ChatMessage(id = "u$n", role = "user", content = text(n)),
            ChatMessage(id = "a$n", role = "assistant", content = "答复 $n"))
    }
    private val span = CompactionSpan(startMessageId = "u1", endMessageId = "a8", title = "记忆",
        summary = "短摘要", coveredRounds = 8, originalTokensEstimate = 1200, summaryTokensEstimate = 4)
    /** 构造指定文件名与字节长度的测试附件（`.png` 自动标记为图片）。 */
    private fun file(name: String, bytes: Long) = FileAttachment(name = name, localFileName = name,
        size = bytes, isImage = name.endsWith(".png"), mimeType = "application/octet-stream")

    /**
     * 验证元数据大小为 0 的 `.docx` 通过本地文件长度回调确认存在并保持 1M 模式（`keepLongContext && omitExtended`），本地文件缺失时转记 `omittedDocuments`，而普通 4.6KB `.txt` 允许正常释放 1M 模式。
     */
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

    /**
     * 验证 50 轮对话（除去尾部 8 轮剩 42 轮）手动压缩时均衡切分为 `21 + 21` 两批，且再次二分拆分时右子块仍保留前情摘要锚点。
     */
    @Test fun fortyPlusTwoIsRebalancedWithoutMovingTheProtectedTail() {
        val all = turns(50)
        val groups = CC.selectBatchCompactionTargets(all, null, false)
        assertEquals(listOf(21, 21), groups.map { it.rounds.size })
        assertEquals(CC.contextRounds(all).take(42), groups.flatMap { it.rounds })
        val anchor = groups.first().copy(previousSummaries = listOf(span))
        assertEquals(listOf(span), CC.splitCompactionTarget(anchor)!!.second.previousSummaries)
    }

    /**
     * 验证多轮同优先级规则图片超出 6 张上限时开篇第 1 轮规则图优先保留，且 `ContextStats` 准确统计 `carriedImages`、`omittedImages` 与 `oversizedRuleDocuments`。
     */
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

    /**
     * 验证四字中文专有名词与大小写不敏感英文多词短语仅在完整词组匹配且未在尾部近期轮次重复出现时才唤醒历史召回。
     */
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

    /**
     * 验证含「旁白」「内心独白」等现代小说特征词可识别为创作场景，而连续的数据库迁移等纯技术支持对话保持 `GENERAL` 场景。
     */
    @Test fun contemporaryFictionCuesDoNotForceTechnicalSupportIntoCreativeMode() {
        val artistic = turns(3) { "旁白与内心独白，续写雨夜" }
        assertEquals(CompactionScene.CREATIVE, CC.detectScene(CC.contextRounds(artistic)))
        assertEquals(CompactionScene.GENERAL, CC.detectScene(CC.contextRounds(turns(9) { "检查项目的数据库迁移" })))
    }

    /**
     * 验证单轮多份文档共享压缩块残余字符预算时，最后一份文档依然保留首尾两端关键内容。
     */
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

    /** 模型遗漏可选 doc_types 时，文件名明确标记为规则的附件仍应形成顶部原文锚定。 */
    @Test fun namedRuleAttachmentFallsBackToDeterministicAnchor() {
        val rule = file("创作规则.md", 1_024).copy(id = "rule-file")
        val messages = listOf(
            ChatMessage(id = "u1", role = "user", content = "请严格执行附件规则", files = listOf(rule)),
            ChatMessage(id = "a1", role = "assistant", content = "已载入"),
            ChatMessage(id = "u2", role = "user", content = "继续写下一段"),
            ChatMessage(id = "a2", role = "assistant", content = "继续"),
        )
        val span = CompactionSpan(
            id = "sp1", startMessageId = "u1", endMessageId = "a1", title = "第 1–1 轮剧情记忆",
            summary = "已加载规则", coveredRounds = 1, originalTokensEstimate = 100, summaryTokensEstimate = 20,
        )
        val projected = CC.projectContextItems(messages, listOf(span), readRuleText = { attachment ->
            if (attachment.id == rule.id) "### 0. 硬性规则\n- 每次回复保留地点时间，且必须从当前动作继续。".repeat(3) else null
        })
        val anchor = projected.first() as ProjectedContextItem.Compaction
        assertEquals("全局规则与设定原文锚定", anchor.span.title)
        assertTrue(anchor.span.summary.contains("每次回复保留地点时间"))
    }

    /**
     * 验证重叠的 `### 0.` 口头规则从最新压缩块向旧块认领：旧块重复副本被移除，新块保留自身原始排版且整段投影只出现一次。
     */
    @Test fun oralRuleProjectionKeepsNewestCopyAndDropsOlderDuplicate() {
        val messages = turns(24)
        val older = CompactionSpan(
            id = "old-rule", startMessageId = "u1", endMessageId = "a8", title = "记忆",
            summary = "### 0. 硬性规则\n1. 每轮至少3000字\n### 2. 剧情\n旧剧情",
            coveredRounds = 8, originalTokensEstimate = 1200, summaryTokensEstimate = 20,
        )
        val newer = older.copy(
            id = "new-rule", startMessageId = "u9", endMessageId = "a16",
            summary = "### 0. 硬性规则\n-   每轮至少3000字\n### 2. 剧情\n新剧情",
        )
        val projected = CC.projectContextItems(messages, listOf(older, newer))
            .filterIsInstance<ProjectedContextItem.Compaction>()
        assertEquals(2, projected.size)
        val combined = projected.joinToString("\n") { it.span.summary }
        assertEquals(1, Regex("每轮至少3000字").findAll(combined).count())
        assertTrue(combined.contains("-   每轮至少3000字"))
        assertFalse(combined.contains("1. 每轮至少3000字"))
        assertTrue(projected.last().span.summary.contains("新剧情"))
    }
}
