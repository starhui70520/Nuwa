package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.async
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.model.VisualEffectMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream

/**
 * 上下文智能整理、零延迟本地记忆召回与多格式归档编解码综合测试套件（`ContextAndArchiveTest`）。
 *
 * - 模块职责：端到端验证 `ContextCompaction`（中文长篇 Token 校准、零延迟关键词历史召回、跨会话接力提示词、渐进式自动压缩、开篇锚点保留、无换行长段召回、规则附件去重携带、增量防抖与 1M 模式迟滞释放）
 *   以及 `DeepSeekArchiveCodec`（v3 ZIP 往返、受保护合并四规则、分享链接 Schema、取消快速中止、魔数嗅探与中段截断 ZIP 抢救）。
 * - 调用链与依赖：横跨 `ContextCompaction`、`AttachmentStore`、`DeepSeekArchiveCodec` 与上拉新建会话阻尼物理参数校验。
 * - 核心约束：
 *   1. 中文 Token 估算确保 2 万字不误触 31K 的 1M 扩容阈值，5 万字以上准确触发；12,000 字粘贴长查询的本地召回采样保持有界耗时。
 *   2. 跨多段摘要始终保留第 1 段开篇人设锚点（`sp1`）及最近两段摘要；单换行或零换行 3,000 字长段召回必须围绕命中关键词居中截取而不丢尾部伏笔。
 *   3. 已压缩历史携带规则文档上限 4 个、图片上限 6 张（过滤 > 80KB 纯文本参考小说并对同 SHA-256 前缀去重留新），且追加未压缩尾部轮次绝不改变既有摘要块的携带附件（保护服务端 Prefix Cache）。
 */
class ContextAndArchiveTest {

    /**
     * 验证创作场景检测、中文 2 万字与 5.1 万字 Token 阈值校准、摘要区间解析、零延迟本地伏笔召回及新会话交接提示词生成。
     */
    @Test
    fun contextCompaction_detectsCreativeSceneEstimatesTokensAndRecallsHistory() {
        val u1 = ChatMessage(id = "u1", role = "user", content = "第一章：主角在长安城的古玩摊上买下了一块刻着「青鸾印」的残玉。")
        val a1 = ChatMessage(id = "a1", role = "assistant", content = "他低声说道：「这块青鸾印似乎与十年前的伏笔有关。」")
        val u2 = ChatMessage(id = "u2", role = "user", content = "接下来去客栈打听消息。")
        val a2 = ChatMessage(id = "a2", role = "assistant", content = "店小二端上茶水，提起城西最近不太平。")
        val u3 = ChatMessage(id = "u3", role = "user", content = "休息一晚准备出发。")
        val a3 = ChatMessage(id = "a3", role = "assistant", content = "次日清晨，众人整装上路。")
        val visible = listOf(u1, a1, u2, a2, u3, a3)
        val rounds = ContextCompaction.contextRounds(visible)

        assertEquals(3, rounds.size)
        assertEquals(CompactionScene.CREATIVE, ContextCompaction.detectScene(rounds))
        assertTrue(ContextCompaction.estimateTextTokens("你好世界 hello world") >= 6)
        // 20,000 Chinese chars (~13k real tokens) must NEVER prematurely exceed PROACTIVE_1M_TOKEN_THRESHOLD (31,000)
        val mediumNovelTokens = ContextCompaction.estimateTextTokens("长安秋雨落满朱雀大街，他心中微凛，不动声色地合上折扇。".repeat(740))
        assertTrue("20k-char Chinese text ($mediumNovelTokens) must stay well below 31k 1M threshold", mediumNovelTokens in 10_000..16_000)
        assertTrue(mediumNovelTokens < ContextCompaction.PROACTIVE_1M_TOKEN_THRESHOLD)
        // 50,000+ Chinese chars (~33k real tokens) SHOULD exceed PROACTIVE_1M_TOKEN_THRESHOLD (31,000)
        val longNovelTokens = ContextCompaction.estimateTextTokens("长安秋雨落满朱雀大街，他心中微凛，不动声色地合上折扇。".repeat(1900))
        assertTrue("51k-char Chinese text ($longNovelTokens) must exceed 31k 1M threshold", longNovelTokens >= ContextCompaction.PROACTIVE_1M_TOKEN_THRESHOLD)

        val span = CompactionSpan(
            id = "sp1",
            startMessageId = "u1",
            endMessageId = "a2",
            title = "长安买玉",
            summary = "主角在长安购得青鸾印残玉，并在客栈打探城西动静。",
            keywords = listOf("青鸾印", "长安"),
            coveredRounds = 2,
            originalTokensEstimate = 200,
            summaryTokensEstimate = 40,
        )
        val resolved = ContextCompaction.resolveActiveCompactions(rounds, listOf(span))
        assertEquals(1, resolved.size)
        assertEquals(0, resolved[0].startRoundIndex)
        assertEquals(1, resolved[0].endRoundIndex)

        // 0ms local recall should match round 1 when user asks about 青鸾印
        val recalled = ContextCompaction.recallRelevantHistory(
            query = "你还记得当初那块刻着青鸾印的残玉来着吗？",
            visibleMessages = visible,
            compactions = listOf(span),
        )
        assertNotNull(recalled)
        assertTrue(recalled!!.roundNumbers.contains(1))
        assertTrue(recalled.blockText.contains("青鸾印"))

        // Handoff builder
        val handoff = ContextCompaction.buildHandoffPrompt("长安行", visible, listOf(span))
        assertTrue(handoff.contains("长安行"))
        assertTrue(handoff.contains("长安买玉"))
        assertTrue(handoff.contains("【近期对话衔接】"))
    }

    /**
     * 验证 `VisualEffectMode` 键值解析容错，以及 12,000 字超长粘贴提问尾部包含关键词时仍能有界采样并精准召回早期轮次。
     */
    @Test
    fun visualEffectModeAndRecallSamplingCap_parseCleanlyAndBoundLongQueries() {
        assertEquals(VisualEffectMode.AUTO, VisualEffectMode.fromKey("auto"))
        assertEquals(VisualEffectMode.SMOOTH, VisualEffectMode.fromKey("smooth"))
        assertEquals(VisualEffectMode.VISUAL, VisualEffectMode.fromKey("visual"))
        assertEquals(VisualEffectMode.AUTO, VisualEffectMode.fromKey("unexpected"))

        val u1 = ChatMessage(id = "u1", role = "user", content = "早期约定了「玄武秘钥」保存在北塔。")
        val a1 = ChatMessage(id = "a1", role = "assistant", content = "已记下玄武秘钥保存在北塔第三层。")
        val u2 = ChatMessage(id = "u2", role = "user", content = "继续日常巡逻。")
        val a2 = ChatMessage(id = "a2", role = "assistant", content = "巡逻一切正常。")
        val visible = listOf(u1, a1, u2, a2)
        val span = CompactionSpan(
            id = "sp-cap",
            startMessageId = "u1",
            endMessageId = "a1",
            title = "第 1 轮记忆",
            summary = "约定玄武秘钥位于北塔。",
            keywords = listOf("玄武秘钥", "北塔"),
            coveredRounds = 1,
            originalTokensEstimate = 60,
            summaryTokensEstimate = 20,
        )
        // Construct a 12,000-char pasted query with keyword at the tail; must finish in <50ms without O(N^2) explosion
        val hugeMiddle = "普通描述文字段落".repeat(1500)
        val longQuery = "请帮我核对一下：\n$hugeMiddle\n还记得之前那个「玄武秘钥」保存在哪里来着？"
        val recalled = ContextCompaction.recallRelevantHistory(
            query = longQuery,
            visibleMessages = visible,
            compactions = listOf(span),
        )
        assertNotNull(recalled)
        assertEquals(listOf(1), recalled!!.roundNumbers)
    }

    /**
     * 验证渐进式自动压缩（40 轮仅折叠前 25 轮）、开篇人设槽位提示词与增量变更提示词切换、单换行深层段落伏笔召回，以及超过 3 段摘要时保留开篇首段锚点（`sp1 + sp4 + sp5`）。
     */
    @Test
    fun compactionFidelity_preservesOpeningPersonaPromptSingleNewlineRecallProgressiveAutoAndOpeningAnchor() {
        // 1. Conversation starts with 4 general Q&A rounds, then shifts to creative roleplay with single-newline paragraphs
        val msgs = mutableListOf<ChatMessage>()
        for (i in 1..4) {
            msgs.add(ChatMessage(id = "u$i", role = "user", content = "帮我分析一下第 $i 项历史资料的年代结构。"))
            msgs.add(ChatMessage(id = "a$i", role = "assistant", content = "该项资料大致归属于唐代中期，主要依据如下。"))
        }
        // Round 5 has a 2,200-char single-newline novel chapter with the secret detail near char 1,800 (>700 chars)
        val fillerLines = (1..36).joinToString("\n") { "第${it}段景物描写：夜雨敲打着青石长街，远处更鼓沉沉响起，灯火在风中摇曳。" }
        val r5Reply = "$fillerLines\n他低声说道：「记住，开启地宫的口令是『赤霄剑诀』，绝不可外传。」\n她轻笑点头，将残卷收入袖中。"
        msgs.add(ChatMessage(id = "u5", role = "user", content = "进入角色扮演小说正文，严格保持冷峻古风文风与人设口癖。"))
        msgs.add(ChatMessage(id = "a5", role = "assistant", content = r5Reply))
        for (i in 6..40) {
            msgs.add(ChatMessage(id = "u$i", role = "user", content = "继续推进第 $i 轮剧情发展。"))
            msgs.add(ChatMessage(id = "a$i", role = "assistant", content = "他皱眉问道：「前方山谷可有伏兵？」众人屏息前行。"))
        }

        // 2. Progressive auto-compaction on 40 rounds: folds first 25-round chunk (Rounds 1..25),
        // leaving 15 verbatim rounds (< 20) untouched instead of crushing Rounds 26..32 unnecessarily!
        val autoTargets = ContextCompaction.selectBatchCompactionTargets(msgs, compactions = null, isAuto = true)
        assertEquals(1, autoTargets.size)
        assertEquals(0, autoTargets[0].startRoundIndex)
        assertEquals(24, autoTargets[0].endRoundIndex)
        assertEquals(CompactionScene.CREATIVE, autoTargets[0].scene)

        // 3. Opening block prompt includes full persona/style/catchphrase instructions & detailed slot schema
        val openingPrompt = ContextCompaction.buildCompactionUserPrompt(autoTargets[0].scene, autoTargets[0])
        assertTrue(openingPrompt.contains("（完整提炼角色性格、称呼、口癖、文风要求与世界观规则）"))
        assertTrue(openingPrompt.contains("角色名：当前位置 / 状态 / 关系变化 / 秘密"))
        assertTrue(openingPrompt.contains("（本片段结束时的精确时间、地点、在场人物与动作）"))

        // Manual catch-up produces 2 chunks (1..32 -> [0..24? no, batch max 40 -> 0..31]); if Round 1..10 is already compacted:
        val sp1 = CompactionSpan(
            id = "sp1", startMessageId = "u1", endMessageId = "a10",
            title = "第 1–10 轮剧情记忆", summary = "开篇核心人设与赤霄剑诀伏笔。",
            keywords = listOf("赤霄剑诀", "地宫"), coveredRounds = 10,
            originalTokensEstimate = 2000, summaryTokensEstimate = 120,
        )
        val incrementalTargets = ContextCompaction.selectBatchCompactionTargets(msgs, listOf(sp1), isAuto = true)
        assertEquals(1, incrementalTargets.size)
        val incPrompt = ContextCompaction.buildCompactionUserPrompt(incrementalTargets[0].scene, incrementalTargets[0])
        assertTrue(incPrompt.contains("（仅记录本段新增或变更的设定）"))

        // 4. Single-newline recall extracts paragraph at char ~1,800 containing '赤霄剑诀' (not truncated at first 700 chars!)
        val recalled = ContextCompaction.recallRelevantHistory(
            query = "你还记得开启地宫的口令赤霄剑诀来着吗？",
            visibleMessages = msgs,
            compactions = listOf(sp1),
        )
        assertNotNull(recalled)
        assertTrue("Recall snippet must include deep paragraph hit '赤霄剑诀'", recalled!!.blockText.contains("赤霄剑诀"))

        // 5. Opening anchor retention across >3 spans: sp1 (opening anchor) + latest 2 spans are kept
        val fiveSpans = listOf(
            sp1,
            CompactionSpan(id = "sp2", startMessageId = "u11", endMessageId = "a15", title = "第 11–15 轮剧情记忆", summary = "s2", coveredRounds = 5, originalTokensEstimate = 500, summaryTokensEstimate = 50),
            CompactionSpan(id = "sp3", startMessageId = "u16", endMessageId = "a20", title = "第 16–20 轮剧情记忆", summary = "s3", coveredRounds = 5, originalTokensEstimate = 500, summaryTokensEstimate = 50),
            CompactionSpan(id = "sp4", startMessageId = "u21", endMessageId = "a25", title = "第 21–25 轮剧情记忆", summary = "s4", coveredRounds = 5, originalTokensEstimate = 500, summaryTokensEstimate = 50),
            CompactionSpan(id = "sp5", startMessageId = "u26", endMessageId = "a30", title = "第 26–30 轮剧情记忆", summary = "s5", coveredRounds = 5, originalTokensEstimate = 500, summaryTokensEstimate = 50),
        )
        val retained = ContextCompaction.recentPreviousSummariesForMessages(msgs, fiveSpans, beforeRoundIndex = 30)
        assertEquals(listOf("sp1", "sp4", "sp5"), retained.map { it.id })
    }

    /**
     * 验证纯对话中段从开篇「剧情记忆」继承 `CREATIVE` 场景、34 轮自动压缩避免留下孤立 1 轮（取 24 轮而非 25 轮）、
     * `splitCompactionTarget` 标题与前情传递、3,000 字零换行文本居中召回与重复召回抑制、Emoji 估算确定性，以及底部上拉新建对话粘滞阻尼曲线。
     */
    @Test
    fun exhaustiveBoundaries_creativeInheritanceOrphanAvoidanceWallOfTextRecallAndPullUpDampingCurve() {
        // A. Creative inheritance Direction B: dialogue-only middle chapters inherit creative scene from active "剧情记忆" span
        val dialogueMsgs = mutableListOf<ChatMessage>()
        for (i in 1..30) {
            dialogueMsgs.add(ChatMessage(id = "du$i", role = "user", content = "今天天气不错，我们去城东集市看看吧。"))
            dialogueMsgs.add(ChatMessage(id = "da$i", role = "assistant", content = "好啊，正好去买点干粮准备明天的行程。"))
        }
        // Without creative span or creative keywords -> GENERAL
        val generalTargets = ContextCompaction.selectBatchCompactionTargets(dialogueMsgs, compactions = null, isAuto = true)
        assertEquals(1, generalTargets.size)
        assertEquals(CompactionScene.GENERAL, generalTargets[0].scene)
        assertEquals("第 1–22 轮对话记忆", generalTargets[0].title)

        // With existing opening "剧情记忆" span -> subsequent plain-dialogue chunk inherits CREATIVE!
        val openingCreativeSpan = CompactionSpan(
            id = "sp-open", startMessageId = "du1", endMessageId = "da8",
            title = "第 1–8 轮剧情记忆", summary = "开篇古风角色扮演设定。",
            coveredRounds = 8, originalTokensEstimate = 1000, summaryTokensEstimate = 100,
        )
        val inheritedTargets = ContextCompaction.selectBatchCompactionTargets(dialogueMsgs, listOf(openingCreativeSpan), isAuto = true)
        assertEquals(1, inheritedTargets.size)
        assertEquals(CompactionScene.CREATIVE, inheritedTargets[0].scene)
        assertEquals("第 9–22 轮剧情记忆", inheritedTargets[0].title)

        // B. Orphan-1-round avoidance: 34 rounds total -> tailKeep=8 -> 26 uncovered rounds (0..25), maxRounds=25 -> first chunk takes 24 (0..23), NOT 25!
        val rounds34 = (1..34).flatMap { idx ->
            listOf(
                ChatMessage(id = "ou$idx", role = "user", content = "第 $idx 轮普通技术问题"),
                ChatMessage(id = "oa$idx", role = "assistant", content = "第 $idx 轮普通技术解答"),
            )
        }
        val orphanSafeAuto = ContextCompaction.selectBatchCompactionTargets(rounds34, compactions = null, isAuto = true)
        assertEquals(1, orphanSafeAuto.size)
        assertEquals(0, orphanSafeAuto[0].startRoundIndex)
        assertEquals(23, orphanSafeAuto[0].endRoundIndex) // 24 rounds, leaving 24..25 + 26..33 = 10 verbatim rounds (<20)

        // C. splitCompactionTarget preserves scene, 1-based titles, and left-only previousSummaries
        val splitPair = ContextCompaction.splitCompactionTarget(
            orphanSafeAuto[0].copy(
                scene = CompactionScene.CREATIVE,
                title = "第 1–24 轮剧情记忆",
                previousSummaries = listOf(openingCreativeSpan),
            )
        )
        assertNotNull(splitPair)
        assertEquals("第 1–12 轮剧情记忆", splitPair!!.first.title)
        assertEquals("第 13–24 轮剧情记忆", splitPair.second.title)
        assertEquals(1, splitPair.first.previousSummaries.size)
        assertEquals(splitPair.first.previousSummaries, splitPair.second.previousSummaries)

        // D. Zero-newline 3,000-char wall-of-text paragraph recall + empty-blockText dedup safety
        val wallPrefix = "漫长无换行的背景铺垫文字，讲述山川地理与市井风貌，没有任何换行符。".repeat(70) // ~2,100 chars
        val wallSecret = "就在石碑背面最不起眼的角落里，刻着失传百年的秘宝坐标『天枢星盘』，唯有满月之夜方能显形。"
        val wallSuffix = "随后众人继续赶路，穿过迷雾森林。".repeat(25)
        val wallMsgs = listOf(
            ChatMessage(id = "wu1", role = "user", content = "详细描写石碑周围的景象。"),
            ChatMessage(id = "wa1", role = "assistant", content = wallPrefix + wallSecret + wallSuffix),
            ChatMessage(id = "wu2", role = "user", content = "继续赶路。"),
            ChatMessage(
                id = "wa2",
                role = "assistant",
                content = "好的。",
                // Empty blockText (e.g. migrated incomplete metadata) must NOT suppress recall!
                recalledMemory = com.rankchord.nuwa.nativeapp.model.RecalledMemory(roundNumbers = listOf(1), spanTitles = listOf("第 1 轮剧情记忆"), blockText = null),
            ),
        )
        val wallSpan = CompactionSpan(
            id = "sp-wall", startMessageId = "wu1", endMessageId = "wa1",
            title = "第 1 轮剧情记忆", summary = "石碑探索。",
            keywords = listOf("天枢星盘"), coveredRounds = 1,
            originalTokensEstimate = 1800, summaryTokensEstimate = 30,
        )
        val wallRecall = ContextCompaction.recallRelevantHistory("你还记得石碑背面刻着的天枢星盘来着吗？", wallMsgs, listOf(wallSpan))
        assertNotNull(wallRecall)
        assertTrue("Zero-newline 3,000-char text must center snippet around '天枢星盘'", wallRecall!!.blockText.contains("天枢星盘"))

        // When tail already has non-blank blockText for round 1, duplicate recall is cleanly suppressed
        val wallMsgsAlreadyRecalled = wallMsgs.dropLast(1) + wallMsgs.last().copy(
            recalledMemory = com.rankchord.nuwa.nativeapp.model.RecalledMemory(
                roundNumbers = listOf(1),
                spanTitles = listOf("第 1 轮剧情记忆"),
                blockText = wallRecall.blockText,
            )
        )
        val duplicateSuppressed = ContextCompaction.recallRelevantHistory("你还记得石碑背面刻着的天枢星盘来着吗？", wallMsgsAlreadyRecalled, listOf(wallSpan))
        assertEquals(null, duplicateSuppressed)

        // E.Emoji surrogate-pair & >64-char token cache determinism
        val mixedEmoji = "你好世界😊🚀✨ DeepSeek long context calibration test! ".repeat(5)
        val firstEst = ContextCompaction.estimateTextTokens(mixedEmoji)
        val secondEst = ContextCompaction.estimateTextTokens(mixedEmoji)
        assertEquals(firstEst, secondEst)
        assertTrue(firstEst in 40..120)

        // F. Pull-up viscous damping curve simulation (1dp increments):
        // Casual drags (<= 200dp) NEVER arm; deliberate sustained pull (>= 260dp) arms cleanly with visual offset <= 56dp
        val deadzone = 28f
        val triggerEff = 168f
        val maxVisual = 56f
        fun simulateFingerPullDp(totalFingerDp: Int): Pair<Float, Float> {
            var cur = 0f
            repeat(totalFingerDp) {
                val rawDelta = 1f
                cur = if (cur < deadzone) {
                    val toDz = (deadzone - cur).coerceAtMost(rawDelta)
                    val rem = (rawDelta - toDz).coerceAtLeast(0f)
                    cur + toDz + rem * 0.85f
                } else {
                    val effRatio = ((cur - deadzone).coerceAtLeast(0f) / triggerEff).coerceIn(0f, 1.4f)
                    cur + rawDelta * (1f / (1f + effRatio * 0.72f))
                }.coerceAtMost(deadzone + triggerEff * 2.2f)
            }
            val eff = (cur - deadzone).coerceAtLeast(0f)
            val visual = if (eff <= 0f) 0f else (eff * 0.30f * maxVisual) / (eff * 0.30f + maxVisual)
            return eff to visual
        }
        val (eff25, vis25) = simulateFingerPullDp(25)
        assertEquals(0f, eff25, 0.01f)
        assertEquals(0f, vis25, 0.01f)
        val (eff120, vis120) = simulateFingerPullDp(120)
        assertTrue("120dp casual drag ($eff120) must be far below 168dp trigger", eff120 < 95f)
        assertTrue(vis120 < 24f)
        val (eff200, _) = simulateFingerPullDp(200)
        assertTrue("200dp medium drag ($eff200) must still not arm", eff200 < triggerEff)
        val (eff260, vis260) = simulateFingerPullDp(260)
        assertTrue("260dp deliberate heavy pull ($eff260) must reach 168dp trigger", eff260 >= triggerEff)
        assertTrue("Visual bounce ($vis260) must stay tightly damped below 56dp", vis260 in 24f..45f)
    }

    /**
     * 验证 `DeepSeekArchiveCodec` v3 ZIP 导出导入往返，以及受保护合并规则（完全相同跳过、严格超前增量更新、双向分歧自动分叉 `N分支·` 与 `D分支·`）。
     */
    @Test
    fun deepSeekArchiveCodec_exportImportRoundTripAndProtectedMergeRules() {
        val u1 = ChatMessage(id = "u1", role = "user", content = "第一轮问题")
        val a1 = ChatMessage(
            id = "a1",
            parentId = "u1",
            role = "assistant",
            content = "第一轮回复",
            blocks = listOf(
                ReplyBlock.Thinking(text = "先想想", elapsedSeconds = 1.2),
                ReplyBlock.Text(text = "第一轮回复"),
            ),
            status = ReplyStatus.DONE,
        )
        val session = ChatSession(
            id = "11111111-1111-4111-8111-111111111111",
            title = "归档测试",
            rootMessageId = "u1",
            messages = listOf(u1, a1),
        ).normalizedTree()

        // 1. Export to v3 ZIP temp file and re-import
        val tmpZip = File.createTempFile("nuwa_test_archive_", ".zip")
        try {
            FileOutputStream(tmpZip).use { fos ->
                DeepSeekArchiveCodec.exportSessionsToZipStream(fos, listOf(session))
            }
            assertTrue(tmpZip.length() > 100L)

            val imported = DeepSeekArchiveCodec.importFromZipFile(tmpZip)
            assertEquals(1, imported.size)
            assertEquals(session.id, imported[0].id)
            assertEquals("归档测试", imported[0].title)
            assertEquals(2, imported[0].messages.size)
            assertEquals("第一轮回复", imported[0].messages[1].fullTextContent)

            // 2. Protected Merge Rule 1: identical -> skipped
            val r1 = DeepSeekArchiveCodec.mergeSessions(imported, listOf(session)) { it }
            assertEquals(1, r1.outcome.skippedCount)
            assertEquals(0, r1.outcome.updatedCount)

            // 3. Protected Merge Rule 3: incoming strictly ahead -> updated
            val ahead = session.appendBranch(parentId = "a1", newMessages = listOf(ChatMessage(id = "u2", role = "user", content = "第二轮问题")))
            val r3 = DeepSeekArchiveCodec.mergeSessions(listOf(ahead), listOf(session)) { it }
            assertEquals(1, r3.outcome.updatedCount)
            assertEquals(3, r3.mergedSessions.first().messages.size)

            // 4. Protected Merge Rule 4: diverged -> forks N分支· and D分支·
            val localDiverged = session.appendBranch(parentId = "a1", newMessages = listOf(ChatMessage(id = "u2-local", role = "user", content = "本地分支")))
            val remoteDiverged = session.appendBranch(parentId = "a1", newMessages = listOf(ChatMessage(id = "u2-remote", role = "user", content = "远端分支")))
            val r4 = DeepSeekArchiveCodec.mergeSessions(listOf(remoteDiverged), listOf(localDiverged)) { it }
            assertEquals(1, r4.outcome.branchedCount)
            assertEquals(2, r4.mergedSessions.size)
            assertTrue(r4.mergedSessions.any { it.title.startsWith("N分支·") })
            assertTrue(r4.mergedSessions.any { it.title.startsWith("D分支·") })
        } finally {
            tmpZip.delete()
        }
    }

    /**
     * 验证分享接口 Schema 解析兼容 `id: null` + 数值 `message_id`、纯文件开场首轮、`THINK` 耗时片段与悬空 `parent_id` 归一化挂接。
     */
    @Test
    fun sharePayloadSchema_handlesMessageIdOnlyNullIdAndFileOnlyOpeningTurn() {
        val shareBizJson = """
            {
              "title": "Shared Conversation",
              "model_type": "deepseek_chat",
              "messages": [
                {
                  "id": null,
                  "message_id": 1,
                  "parent_id": null,
                  "role": "USER",
                  "status": "FINISHED",
                  "inserted_at": 1796076767.614,
                  "fragments": [
                    {
                      "id": 1,
                      "type": "FILE",
                      "files": [
                        { "id": "file-1", "file_name": "设定集大纲.txt", "file_size": 32818 }
                      ]
                    }
                  ]
                },
                {
                  "id": null,
                  "message_id": 2,
                  "parent_id": 1,
                  "role": "ASSISTANT",
                  "status": "FINISHED",
                  "thinking_enabled": true,
                  "inserted_at": 1796076770.100,
                  "fragments": [
                    { "type": "THINK", "content": "梳理大纲设定", "elapsed_secs": 3.5 },
                    { "type": "RESPONSE", "content": "已阅读完《设定集大纲.txt》，请告诉我第一章从哪里开篇。" }
                  ]
                },
                {
                  "message_id": 3,
                  "parent_id": 999,
                  "role": "USER",
                  "status": "FINISHED",
                  "inserted_at": 1796076780.000,
                  "fragments": [
                    { "type": "REQUEST", "content": "从雨夜渡口第一章开始写" }
                  ]
                },
                {
                  "message_id": 4,
                  "parent_id": 3,
                  "role": "ASSISTANT",
                  "status": "FINISHED",
                  "inserted_at": 1796076795.000,
                  "fragments": [
                    { "type": "RESPONSE", "content": "第一章：江雾锁寒津。" }
                  ]
                }
              ]
            }
        """.trimIndent()

        val sessions = DeepSeekArchiveCodec.importFromJsonBytes(shareBizJson.toByteArray(Charsets.UTF_8))
        assertEquals(1, sessions.size)
        val vis = sessions[0].visibleMessages()
        assertEquals(4, vis.size)
        assertEquals(1, vis[0].files.size)
        assertEquals("设定集大纲.txt", vis[0].files[0].name)
        assertEquals("梳理大纲设定", vis[1].reasoning)
        assertEquals("从雨夜渡口第一章开始写", vis[2].content)
        assertEquals("第一章：江雾锁寒津。", vis[3].fullTextContent)
    }

    /**
     * 验证协程已取消时调用 `detectArchiveSessionsCount` 会在打开磁盘文件前立即响应取消退出。
     */
    @Test
    fun cancelledArchivePreviewStopsBeforeOpeningTheFile() = kotlinx.coroutines.runBlocking {
        var returned = false
        val preview = async(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
            kotlin.coroutines.coroutineContext[kotlinx.coroutines.Job]!!.cancel()
            DeepSeekArchiveCodec.detectArchiveSessionsCount(java.io.File("cancelled.nuwa"))
            returned = true
        }
        preview.join()
        assertTrue(preview.isCancelled)
        assertTrue(!returned)
    }

    /**
     * 验证归档魔数嗅探与容错抢救全面支持 `.nuwa` / 伪 `.zip` BOM JSON、GZIP 包裹 JSON、0 字节/过期 HTML/接口报错 JSON/RAR/7z 友好诊断报错、
     * 超 64KB 尾部垃圾覆盖 ZIP、512 字节前导头 ZIP 以及 Deflate 中段截断的 `conversations.json` 抢救。
     */
    @Test
    fun archiveMagicSniffing_handlesNuwaExtensionlessBomGzipTrailingJunkPreambleAndTruncatedConversations() {
        val dir = kotlin.io.path.createTempDirectory("nuwa_archive_fix_").toFile()
        try {
            fun makeLegacyConversationsJson(count: Int): String = (1..count).joinToString(",", "[", "]") { i ->
                """{"id":"conv-$i","title":"小说第${i}卷","inserted_at":"2026-12-12T10:00:00Z","updated_at":"2026-12-12T10:05:00Z","mapping":{"root":{"children":["m1"]},"m1":{"message":{"inserted_at":"2026-12-12T10:00:00Z","fragments":[{"type":"REQUEST","content":"写第${i}章"}]},"children":["m2"]},"m2":{"message":{"inserted_at":"2026-12-12T10:01:00Z","fragments":[{"type":"RESPONSE","content":"第${i}章正文内容。"}]},"children":[]}}}"""
            }
            val jsonStr = makeLegacyConversationsJson(25)
            val bomJsonBytes = byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte()) + jsonStr.toByteArray(Charsets.UTF_8)

            // 1. .nuwa file & mangled SAF name ("conversations.json (1)" / ".zip" holding BOM JSON) MUST NOT hit ZipFile!
            val nuwaFile = File(dir, "backup_yesterday.nuwa").apply { writeBytes(bomJsonBytes) }
            val mangledFile = File(dir, "import_1734000000.zip").apply { writeBytes(bomJsonBytes) }
            assertEquals(DetectedArchiveFormat.JSON, DeepSeekArchiveCodec.probeArchiveFile(nuwaFile).format)
            assertEquals(25, DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(nuwaFile).sessions.size)
            assertEquals(25, DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(mangledFile).sessions.size)
            assertEquals(25, kotlinx.coroutines.runBlocking { DeepSeekArchiveCodec.detectArchiveSessionsCount(nuwaFile).first })

            // 2. GZIP-wrapped JSON backup (.json.gz renamed to .zip) auto-decompresses cleanly!
            val gzFile = File(dir, "deepseek_export.zip")
            java.util.zip.GZIPOutputStream(FileOutputStream(gzFile)).use { it.write(bomJsonBytes) }
            assertEquals(DetectedArchiveFormat.GZIP, DeepSeekArchiveCodec.probeArchiveFile(gzFile).format)
            assertEquals(25, DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(gzFile).sessions.size)

            // 3. 0-byte empty file, expired HTML error page, API JSON error, RAR & 7z -> friendly localized message + diagnostic!
            val emptyFile = File(dir, "empty.zip").apply { writeBytes(ByteArray(0)) }
            val htmlFile = File(dir, "expired_deepseek.zip").apply {
                writeText("<!DOCTYPE html><html><body>403 Link Expired</body></html>", Charsets.UTF_8)
            }
            val apiErrFile = File(dir, "api_err.zip").apply {
                writeText("""{"code":403,"msg":"download url expired"}""", Charsets.UTF_8)
            }
            val rarFile = File(dir, "repacked.zip").apply { writeBytes(byteArrayOf(0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00)) }
            val sevenZFile = File(dir, "repacked7z.zip").apply { writeBytes(byteArrayOf(0x37, 0x7A, 0xBC.toByte(), 0xAF.toByte(), 0x27, 0x1C, 0x00)) }

            val emptyErr = runCatching { DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(emptyFile) }.exceptionOrNull()
            assertTrue(emptyErr is ArchiveImportUserException && emptyErr.userMessage.contains("0 字节") && emptyErr.userMessage.contains("可重复使用"))

            val htmlErr = runCatching { DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(htmlFile) }.exceptionOrNull() as? ArchiveImportUserException
            assertNotNull(htmlErr)
            assertTrue(htmlErr!!.userMessage.contains("网页") && htmlErr.userMessage.contains("可重复使用"))
            assertTrue(htmlErr.technicalDetail!!.contains("type=html_or_xml"))

            val apiErr = runCatching { DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(apiErrFile) }.exceptionOrNull()
            assertTrue(apiErr is ArchiveImportUserException && apiErr.userMessage.contains("接口报错 JSON"))

            val rarErr = runCatching { DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(rarFile) }.exceptionOrNull()
            assertTrue(rarErr is ArchiveImportUserException && rarErr.userMessage.contains("RAR"))

            val szErr = runCatching { DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(sevenZFile) }.exceptionOrNull()
            assertTrue(szErr is ArchiveImportUserException && szErr.userMessage.contains("7z"))

            // 4. Overwritten ZIP with 128KB trailing garbage (> 64KB EOCD window!) -> salvaged cleanly!
            val baseZip = File(dir, "base_legacy.zip")
            java.util.zip.ZipOutputStream(FileOutputStream(baseZip)).use { zos ->
                zos.putNextEntry(java.util.zip.ZipEntry("conversations.json"))
                zos.write(jsonStr.toByteArray(Charsets.UTF_8))
                zos.closeEntry()
            }
            val validZipBytes = baseZip.readBytes()
            val trailingJunkZip = File(dir, "overwritten_trailing.zip").apply {
                writeBytes(validZipBytes + ByteArray(128 * 1024) { 0x41 })
            }
            val trailingReport = DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(trailingJunkZip)
            assertEquals(25, trailingReport.sessions.size)
            assertTrue(trailingReport.recoveredFromTruncatedZip)

            // 5. ZIP with 512-byte preamble before PK\x03\x04 -> detected & salvaged cleanly!
            val preambleZip = File(dir, "preamble_wrapped.zip").apply {
                writeBytes(ByteArray(512) { 0x20 } + validZipBytes)
            }
            val preProbe = DeepSeekArchiveCodec.probeArchiveFile(preambleZip)
            assertEquals(DetectedArchiveFormat.ZIP_WITH_PREAMBLE, preProbe.format)
            assertEquals(512L, preProbe.zipStartOffset)
            assertEquals(25, DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(preambleZip).sessions.size)

            // 6. Mid-deflate truncated single-entry conversations.json ZIP (missing EOCD + mid-entry EOF!)
            //    Previously discarded 100% of inflated bytes and threw "zip END header not found"!
            val largeJson = makeLegacyConversationsJson(80)
            val fullLargeZip = File(dir, "full_80.zip")
            java.util.zip.ZipOutputStream(FileOutputStream(fullLargeZip)).use { zos ->
                zos.putNextEntry(java.util.zip.ZipEntry("conversations.json"))
                zos.write(largeJson.toByteArray(Charsets.UTF_8))
                zos.closeEntry()
            }
            val fullLargeBytes = fullLargeZip.readBytes()
            // Chop off the last 180 bytes (destroying BOTH EOCD AND the tail of the deflated conversations.json!)
            val midTruncZip = File(dir, "mid_truncated_80.zip").apply {
                writeBytes(fullLargeBytes.copyOf(fullLargeBytes.size - 180))
            }
            val rescuedReport = DeepSeekArchiveCodec.importFromAnyLocalFileDetailed(midTruncZip)
            assertTrue("Must rescue >= 65 of 80 sessions from mid-stream truncated ZIP (got ${rescuedReport.sessions.size})", rescuedReport.sessions.size >= 65)
            assertTrue(rescuedReport.recoveredFromTruncatedZip)
        } finally {
            dir.deleteRecursively()
        }
    }

    /**
     * 验证 `.docx` 流式 XML 文本与实体转义提取、压缩后规则附件保留与哈希去重（剔除 >80KB 参考小说并保持 Prefix Cache 不可变）、
     * 已有摘要下未压缩轮次不足 10 轮时的增量自动压缩防抖，以及携带大体积 PDF 时保持 1M 长上下文模式不提前释放。
     */
    @Test
    fun compactionAttachmentRetention_docxExtraction_incrementalAutoTrigger_and1MRelease() {
        val dir = kotlin.io.path.createTempDirectory("nuwa_compaction_rules_").toFile()
        try {
            // 1. Verify .docx streaming XML extraction (paragraphs, tabs, XML entities, zip-bomb cap)
            val docxFile = File(dir, "写作格式规范.docx")
            val docXml = """
                <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
                <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
                  <w:body>
                    <w:p><w:r><w:t>规则一：每轮必须包含环境描写 &amp; 心理细节</w:t></w:r></w:p>
                    <w:p><w:r><w:t>规则二：单次回复不超过 1200 字</w:t><w:tab/><w:t>禁止使用「突然」&lt;硬性&gt;</w:t></w:r></w:p>
                  </w:body>
                </w:document>
            """.trimIndent()
            java.util.zip.ZipOutputStream(FileOutputStream(docxFile)).use { zos ->
                zos.putNextEntry(java.util.zip.ZipEntry("word/document.xml"))
                zos.write(docXml.toByteArray(Charsets.UTF_8))
                zos.closeEntry()
            }
            val extractedDocx = AttachmentStore.extractDocxPlainText(docxFile)
            assertNotNull(extractedDocx)
            assertTrue(extractedDocx!!.contains("规则一：每轮必须包含环境描写 & 心理细节"))
            assertTrue(extractedDocx.contains("规则二：单次回复不超过 1200 字\t禁止使用「突然」<硬性>"))

            // 2. Build 24-round RP session with rule files (txt, docx, pdf), giant novel txt, rule screenshots, duplicate hashes & casual photos
            val ruleDocFile = com.rankchord.nuwa.nativeapp.model.FileAttachment(
                id = "f-rule-docx", name = "写作格式规范.docx", size = 18_000, isImage = false,
                mimeType = "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                localFileName = "aaaaaaaaaaaaaaaaaaaaaaaa_11111111.docx",
            )
            val giantNovelTxt = com.rankchord.nuwa.nativeapp.model.FileAttachment(
                id = "f-giant-txt", name = "全本小说参考.txt", size = 350_000, isImage = false,
                mimeType = "text/plain", localFileName = "bbbbbbbbbbbbbbbbbbbbbbbb_11111111.txt",
            )
            val rulePdfFile = com.rankchord.nuwa.nativeapp.model.FileAttachment(
                id = "f-rule-pdf", name = "对话格式手册.pdf", size = 620_000, isImage = false,
                mimeType = "application/pdf", localFileName = "cccccccccccccccccccccccc_11111111.pdf",
            )
            val ruleImgOld = com.rankchord.nuwa.nativeapp.model.FileAttachment(
                id = "f-img-rule-old", name = "格式截图.png", size = 240_000, isImage = true,
                mimeType = "image/png", localFileName = "dddddddddddddddddddddddd_11111111.png",
            )
            // Same SHA-256 prefix re-uploaded later -> must deduplicate keeping the latest occurrence!
            val ruleImgResent = com.rankchord.nuwa.nativeapp.model.FileAttachment(
                id = "f-img-rule-new", name = "格式截图_重发.png", size = 240_000, isImage = true,
                mimeType = "image/png", localFileName = "dddddddddddddddddddddddd_22222222.png",
            )
            val openingImg = com.rankchord.nuwa.nativeapp.model.FileAttachment(
                id = "f-img-open", name = "人设卡.jpg", size = 180_000, isImage = true,
                mimeType = "image/jpeg", localFileName = "eeeeeeeeeeeeeeeeeeeeeeee_11111111.jpg",
            )

            val msgs = mutableListOf<ChatMessage>()
            // Round 1 (opening): rule docx + opening image + rule screenshot (old)
            msgs.add(ChatMessage(id = "u1", role = "user", content = "开篇请严格按照附件里的格式和人设写。", files = listOf(ruleDocFile, openingImg, ruleImgOld)))
            msgs.add(ChatMessage(id = "a1", role = "assistant", content = "明白，我将严格遵守附件中的格式规范与环境描写要求。"))
            // Round 2: giant novel txt (must NOT be carried forward forever!)
            msgs.add(ChatMessage(id = "u2", role = "user", content = "这是参考素材。", files = listOf(giantNovelTxt)))
            msgs.add(ChatMessage(id = "a2", role = "assistant", content = "已阅读参考素材，继续推进剧情。"))
            // Rounds 3..10: 8 casual photos (exceeding MAX_CARRIED_COMPACTION_IMAGES = 6)
            for (i in 3..10) {
                val casual = com.rankchord.nuwa.nativeapp.model.FileAttachment(
                    id = "f-casual-$i", name = "风景图$i.jpg", size = 120_000, isImage = true,
                    mimeType = "image/jpeg", localFileName = "f0000000000000000000000${i}_11111111.jpg",
                )
                msgs.add(ChatMessage(id = "u$i", role = "user", content = "看看这张随手拍的图。", files = listOf(casual)))
                msgs.add(ChatMessage(id = "a$i", role = "assistant", content = "画面很美，接下来我们继续赶路。"))
            }
            // Round 11: re-sent identical rule screenshot + rule PDF
            msgs.add(ChatMessage(id = "u11", role = "user", content = "", files = listOf(ruleImgResent, rulePdfFile)))
            msgs.add(ChatMessage(id = "a11", role = "assistant", content = "收到，严格按照对话格式与规则继续。"))
            // Rounds 12..24: verbatim uncompacted tail
            for (i in 12..24) {
                msgs.add(ChatMessage(id = "u$i", role = "user", content = "继续第 $i 轮剧情。"))
                msgs.add(ChatMessage(id = "a$i", role = "assistant", content = "他低声说道：「夜雨未歇，第 $i 轮线索浮现。」"))
            }

            val sp1 = CompactionSpan(
                id = "sp1", startMessageId = "u1", endMessageId = "a6",
                title = "第 1–6 轮剧情记忆", summary = "开篇设定", coveredRounds = 6,
                originalTokensEstimate = 4000, summaryTokensEstimate = 300,
            )
            val sp2 = CompactionSpan(
                id = "sp2", startMessageId = "u7", endMessageId = "a11",
                title = "第 7–11 轮剧情记忆", summary = "中段推进", coveredRounds = 5,
                originalTokensEstimate = 4000, summaryTokensEstimate = 300,
            )

            // 3. Project existing compacted session: rule docx, rule pdf, opening image & resent rule image ALL survive!
            val projected = ContextCompaction.projectContextItems(msgs, listOf(sp1, sp2))
            val c1 = projected[0] as ProjectedContextItem.Compaction
            val c2 = projected[1] as ProjectedContextItem.Compaction
            val allCarried = c1.carriedFiles + c2.carriedFiles
            val carriedIds = allCarried.map { it.id }.toSet()

            assertTrue("Rule .docx must survive compaction", "f-rule-docx" in carriedIds)
            assertTrue("Rule .pdf must survive compaction", "f-rule-pdf" in carriedIds)
            assertTrue("Giant >80KB plain-text novel must NOT be carried forever", "f-giant-txt" !in carriedIds)
            assertTrue("Opening image must survive compaction", "f-img-open" in carriedIds)
            assertTrue("Latest deduped rule image must survive on sp2", c2.carriedFiles.any { it.id == "f-img-rule-new" })
            assertTrue("Old duplicate hash image must be deduplicated out of sp1", c1.carriedFiles.none { it.id == "f-img-rule-old" })
            assertTrue("Total carried images capped at 6", allCarried.count { it.isImage } <= ContextCompaction.MAX_CARRIED_COMPACTION_IMAGES)
            assertTrue("Total carried docs capped at 4", allCarried.count { !it.isImage } <= ContextCompaction.MAX_CARRIED_COMPACTION_DOCS)

            // Prefix Cache immutability: appending new uncompacted tail rounds must NOT alter c1/c2 carriedFiles!
            val msgsPlusTail = msgs + listOf(
                ChatMessage(id = "u25", role = "user", content = "再发一次规则图", files = listOf(ruleImgResent)),
                ChatMessage(id = "a25", role = "assistant", content = "好的。"),
            )
            val projectedAfterTail = ContextCompaction.projectContextItems(msgsPlusTail, listOf(sp1, sp2))
            assertEquals(c1.carriedFiles, (projectedAfterTail[0] as ProjectedContextItem.Compaction).carriedFiles)
            assertEquals(c2.carriedFiles, (projectedAfterTail[1] as ProjectedContextItem.Compaction).carriedFiles)

            // Compaction message pair explicitly instructs model to obey carried rule files/images
            val (pairUser, _) = ContextCompaction.toCompactionMessagePair(c2.span, c2.carriedFiles)
            assertTrue(pairUser.contains("对话格式手册.pdf"))
            assertTrue(pairUser.contains("严格遵循记忆与附件中的格式规范"))

            // 4. buildCompactionUserPrompt injects extracted document text & ### 0 hard-constraint section
            val midTarget = CompactionTarget(
                startRoundIndex = 10, endRoundIndex = 11,
                rounds = listOf(
                    ContextRound(
                        ChatMessage(id = "tx1", role = "user", content = "", files = listOf(ruleDocFile, ruleImgResent)),
                        ChatMessage(id = "tr1", role = "assistant", content = "明白。"),
                    )
                ),
                scene = CompactionScene.CREATIVE, title = "第 11–12 轮剧情记忆",
                originalTokensEstimate = 500, previousSummaries = listOf(sp1),
            )
            val promptWithDocs = ContextCompaction.buildCompactionUserPrompt(CompactionScene.CREATIVE, midTarget) { f ->
                if (f.id == "f-rule-docx") extractedDocx else null
            }
            assertTrue(promptWithDocs.contains("### 0. 硬性格式、篇幅与写作约束"))
            assertTrue(promptWithDocs.contains("【附带文档：《写作格式规范.docx》内容】"))
            assertTrue(promptWithDocs.contains("规则一：每轮必须包含环境描写 & 心理细节"))
            assertTrue(promptWithDocs.contains("【附带图片：《格式截图_重发.png》"))

            // 5. Incremental auto-compaction stops 6-8 round churn on long sessions!
            // Existing spans = 12,000 summary tokens; 14 uncompacted rounds (8 tail + 6 compactable) = 18,000 tokens -> total 30,000 >= 28k!
            // Previously triggered every 6 rounds; NOW must NOT trigger because active spans exist and compactable=6 < 10 & uncompactedTokens=18k < 24k!
            val longMsgs = mutableListOf<ChatMessage>()
            val mediumReply = "夜色渐深，雨点敲打窗棂，两人静静推演着眼前的局势。".repeat(30) // ~750 chars -> ~500 tokens
            for (i in 1..24) {
                longMsgs.add(ChatMessage(id = "lu$i", role = "user", content = "第 $i 轮继续推进剧情。"))
                longMsgs.add(
                    ChatMessage(
                        id = "la$i", role = "assistant", content = mediumReply,
                        usage = if (i == 24) com.rankchord.nuwa.nativeapp.model.MessageTokenUsage(inputTokens = 30_500) else null,
                        createdAt = 1_000_000L + i * 1000L,
                    )
                )
            }
            val heavySpans = listOf(
                CompactionSpan(
                    id = "hsp1", startMessageId = "lu1", endMessageId = "la10",
                    title = "第 1–10 轮剧情记忆", summary = "摘要", coveredRounds = 10,
                    originalTokensEstimate = 25_000, summaryTokensEstimate = 12_000, updatedAt = 500_000L,
                )
            )
            val stats6New = ContextCompaction.inspectContextStats(longMsgs, heavySpans, compactionsUpdatedAt = 500_000L)
            assertEquals(14, stats6New.uncompactedRounds)
            assertTrue("Total effectiveTokens >= 28k", stats6New.effectiveTokens >= 28_000)
            assertEquals("Must NOT churn-compact after only 6 compactable rounds", false, stats6New.shouldAutoCompact)

            // Once 20 uncompacted rounds accumulate (12 compactable >= 10), auto-compaction triggers cleanly
            for (i in 25..30) {
                longMsgs.add(ChatMessage(id = "lu$i", role = "user", content = "第 $i 轮继续推进剧情。"))
                longMsgs.add(ChatMessage(id = "la$i", role = "assistant", content = mediumReply, createdAt = 1_000_000L + i * 1000L))
            }
            val stats12New = ContextCompaction.inspectContextStats(longMsgs, heavySpans, compactionsUpdatedAt = 500_000L)
            assertEquals(true, stats12New.shouldAutoCompact)

            // 6. 1M hysteresis release: below 27k with no large rich doc -> release; with large PDF carried -> keep 1M
            val lightProjected = listOf(ProjectedContextItem.Compaction(sp1, listOf(openingImg)))
            assertEquals(true, ContextCompaction.shouldRelease1MMode(18_000, 500, lightProjected))
            assertEquals(false, ContextCompaction.shouldRelease1MMode(26_800, 500, lightProjected))
            assertEquals(false, ContextCompaction.shouldRelease1MMode(12_000, 500, projected)) // projected carries 620KB rule PDF
        } finally {
            dir.deleteRecursively()
        }
    }
}
