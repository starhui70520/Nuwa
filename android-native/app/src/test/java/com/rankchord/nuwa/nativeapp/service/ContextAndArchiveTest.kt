package com.rankchord.nuwa.nativeapp.service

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

class ContextAndArchiveTest {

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
}
