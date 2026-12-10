package com.rankchord.nuwa.nativeapp.model

import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatModelsAndDbCodecTest {

    @Test
    fun makeUniqueBranchTitle_avoidsCollisionsAndChainedSuffixes() {
        assertEquals("春日随笔 · 分支", makeUniqueBranchTitle("春日随笔", emptySet()))
        assertEquals("春日随笔 · 分支 2", makeUniqueBranchTitle("春日随笔", setOf("春日随笔 · 分支")))
        assertEquals(
            "春日随笔 · 分支 3",
            makeUniqueBranchTitle("春日随笔 · 分支 2", setOf("春日随笔 · 分支", "春日随笔 · 分支 2")),
        )
        assertEquals("新对话 · 分支", makeUniqueBranchTitle("   ", emptySet()))
    }

    @Test
    fun branchingTree_tracksVersionsAndSwitchesBranchesCleanly() {
        var session = ChatSession(id = "s-tree", title = "分支测试")
        val u1 = ChatMessage(id = "u1", role = "user", content = "第一问")
        val a1 = ChatMessage(id = "a1", role = "assistant", content = "第一版回答")
        session = session.appendBranch(parentId = null, newMessages = listOf(u1, a1))

        // Regenerate assistant under u1 -> creates version 2
        val a2 = ChatMessage(id = "a2", role = "assistant", content = "第二版回答")
        session = session.appendBranch(parentId = "u1", newMessages = listOf(a2))

        assertEquals(listOf("u1", "a2"), session.visibleMessages().map { it.id })
        val vInfo = session.messageVersions()["a2"]
        assertNotNull(vInfo)
        assertEquals(1, vInfo!!.index)
        assertEquals(2, vInfo.ids.size)
        assertEquals(listOf("a1", "a2"), vInfo.ids)

        // Switch back to version 1
        session = session.selectVersion(messageId = "a1")
        assertEquals(listOf("u1", "a1"), session.visibleMessages().map { it.id })
    }

    @Test
    fun clonedAsBranch_deepClonesActivePathAndNormalizesInFlightStatus() {
        val u1 = ChatMessage(id = "m-1", role = "user", content = "hello", parentId = null)
        val a1 = ChatMessage(
            id = "m-2",
            role = "assistant",
            content = "partial",
            parentId = "m-1",
            status = ReplyStatus.STREAMING,
        )
        val src = ChatSession(
            id = "s-1",
            title = "原对话",
            isPinned = true,
            pinnedAt = 123456L,
            rootMessageId = "m-1",
            messages = listOf(u1, a1),
        ).normalizedTree()

        val branch = src.clonedAsBranch(setOf("原对话"), now = 999L)

        assertNotEquals(src.id, branch.id)
        assertEquals("原对话 · 分支", branch.title)
        assertFalse(branch.isPinned)
        assertNull(branch.pinnedAt)
        assertEquals(2, branch.messages.size)
        assertNotEquals(src.messages[0].id, branch.messages[0].id)
        assertEquals(ReplyStatus.STOPPED, branch.messages[1].status)
        assertEquals(ReplyStatus.STREAMING, src.messages[1].status)
    }

    @Test
    fun dbCodec_roundTripsFullSessionIncludingBlocksCompactionsAndNulls() {
        val span = CompactionSpan(
            id = "sp-1",
            startMessageId = "msg-1",
            endMessageId = "msg-2",
            title = "长安初遇",
            summary = "已压缩摘要",
            keywords = listOf("玄铁剑", "长安"),
            source = CompactionSource.MANUAL,
            coveredRounds = 1,
            originalTokensEstimate = 1200,
            summaryTokensEstimate = 120,
        )
        val session = ChatSession(
            id = "sess-42",
            title = "完整序列化",
            isPinned = true,
            pinnedAt = 555L,
            rootMessageId = "msg-1",
            autoCompact = false,
            compactions = listOf(span),
            messages = listOf(
                ChatMessage(
                    id = "msg-1",
                    parentId = null,
                    role = "user",
                    content = "测试一下",
                    files = listOf(
                        FileAttachment(
                            id = "f-1",
                            name = "pic.jpg",
                            size = 1024,
                            isImage = true,
                            mimeType = "image/jpeg",
                            localFileName = "abc.jpg",
                        ),
                    ),
                ),
                ChatMessage(
                    id = "msg-2",
                    parentId = "msg-1",
                    role = "assistant",
                    content = "好的",
                    reasoning = "思考过程",
                    blocks = listOf(
                        ReplyBlock.Thinking(text = "思考过程", elapsedSeconds = 2.4),
                        ReplyBlock.Text(
                            text = "好的",
                            citations = listOf(TextCitation(url = "https://example.com", title = "示例", citedText = "片段")),
                        ),
                    ),
                    thinkingSeconds = 2.4,
                    status = ReplyStatus.STREAMING,
                    errorMessage = null,
                    usage = MessageTokenUsage(inputTokens = 10, outputTokens = 20, cachedInputTokens = 5),
                    recalledMemory = RecalledMemory(roundNumbers = listOf(1, 2), spanTitles = listOf("第1段")),
                ),
            ),
        ).normalizedTree()

        val encoded = ChatDatabase.encodeSession(session)
        val decoded = ChatDatabase.decodeSession(encoded)

        assertEquals(session.id, decoded.id)
        assertEquals(session.title, decoded.title)
        assertTrue(decoded.isPinned)
        assertEquals(555L, decoded.pinnedAt)
        assertEquals(false, decoded.autoCompact)
        assertEquals(1, decoded.compactions?.size)
        assertEquals(listOf("玄铁剑", "长安"), decoded.compactions?.first()?.keywords)
        assertEquals(2, decoded.messages.size)
        assertEquals(1, decoded.messages[0].files.size)
        assertEquals(ReplyStatus.STOPPED, decoded.messages[1].status)
        assertNull(decoded.messages[1].errorMessage)
        assertEquals(2.4, decoded.messages[1].thinkingSeconds ?: 0.0, 0.001)
        assertEquals(10, decoded.messages[1].usage?.inputTokens)
        assertEquals(20, decoded.messages[1].usage?.outputTokens)
        assertEquals(listOf(1, 2), decoded.messages[1].recalledMemory?.roundNumbers)
        assertEquals(2, decoded.messages[1].blocks.size)

        val explicitNullJson = """
            {
              "id": "s-null",
              "title": "空字段测试",
              "pinnedAt": null,
              "messages": [
                {
                  "id": "m-null",
                  "role": "assistant",
                  "content": "正文",
                  "reasoning": null,
                  "thinkingSeconds": null,
                  "status": "done",
                  "errorMessage": null
                }
              ]
            }
        """.trimIndent()
        val decodedNull = ChatDatabase.decodeSession(explicitNullJson)
        assertNull(decodedNull.pinnedAt)
        assertEquals("", decodedNull.messages[0].reasoning)
        assertNull(decodedNull.messages[0].errorMessage)
        assertNull(decodedNull.messages[0].thinkingSeconds)
    }

    @Test
    fun replyPresentation_coalescesStepsAndHandlesSearchAndRefusal() {
        val msg = ChatMessage(
            role = "assistant",
            status = ReplyStatus.DONE,
            blocks = listOf(
                ReplyBlock.Thinking(text = "先思考一下", elapsedSeconds = 1.8),
                ReplyBlock.ServerToolUse(
                    info = ServerToolUseInfo(
                        id = "tu-1",
                        name = "deepseek_web_search",
                        kind = "search",
                        action = "search",
                        queries = listOf("Nuwa Android"),
                    ),
                ),
                ReplyBlock.WebSearchResult(
                    toolUseId = "tu-1",
                    items = listOf(WebSearchResultItem(url = "https://rankchord.com", title = "Nuwa")),
                ),
                ReplyBlock.Text(text = "最终回答在这里"),
            ),
        )
        val pres = ReplyPresentation.build(msg)
        assertTrue(pres.hasDisclosure)
        assertTrue(pres.hasThinking)
        assertFalse(pres.processing)
        assertFalse(pres.refused)
        assertEquals("最终回答在这里", pres.answer)
        assertEquals(1, pres.results.size)
        assertTrue(pres.steps.any { it is ReplyStep.Thought })
        assertTrue(pres.steps.any { it is ReplyStep.Search })

        val refusedMsg = ChatMessage(
            role = "assistant",
            content = "抱歉，无法回答。",
            stopReason = "refusal",
            status = ReplyStatus.DONE,
        )
        val refusedPres = ReplyPresentation.build(refusedMsg)
        assertTrue(refusedPres.refused)
        assertFalse(refusedPres.hasDisclosure)
    }

    @Test
    fun dbCodec_deduplicatesLongNovelBlocksAndRecoversContentAndReasoningLosslessly() {
        val longThinking = "推演本章长安暗线与人物动机：".repeat(220)
        val longBody = "第一章 雨落朱雀街，青石板泛起冷光，沈言握紧手中玄铁剑。".repeat(420)
        val msg = ChatMessage(
            id = "m-novel-1",
            role = "assistant",
            content = longBody,
            reasoning = longThinking,
            blocks = listOf(
                ReplyBlock.Thinking(text = longThinking, elapsedSeconds = 5.2),
                ReplyBlock.Text(text = longBody),
            ),
            thinkingSeconds = 5.2,
            status = ReplyStatus.DONE,
        )
        val session = ChatSession(
            id = "s-novel",
            title = "长篇小说压测",
            rootMessageId = msg.id,
            messages = listOf(msg),
        ).normalizedTree()

        val encoded = ChatDatabase.encodeSession(session)
        // Deduplicated JSON must store each long text only once inside blocks (well under 1.4x raw text size, not ~2x)
        val rawCombinedLen = longThinking.length + longBody.length
        assertTrue(
            "Expected deduplicated JSON (${encoded.length}) < 1.35x raw text ($rawCombinedLen)",
            encoded.length < (rawCombinedLen * 1.35).toInt(),
        )

        val decoded = ChatDatabase.decodeSession(encoded)
        assertEquals(1, decoded.messages.size)
        assertEquals(longBody, decoded.messages[0].content)
        assertEquals(longThinking, decoded.messages[0].reasoning)
        assertEquals(2, decoded.messages[0].blocks.size)
        // Verify zero-copy single-block String sharing (saves ~45% RAM on 1,000-round sessions!)
        val decodedTextBlock = decoded.messages[0].blocks.filterIsInstance<ReplyBlock.Text>().first()
        assertTrue(decoded.messages[0].content === decodedTextBlock.text)
    }

    @Test
    fun ultraScaleSession_1000Rounds_400Images_encodesDecodesIndexesAndComputesStatsQuickly() {
        val msgs = ArrayList<ChatMessage>(2000)
        var prevId: String? = null
        var imgCounter = 0
        for (round in 1..1000) {
            val uId = "u-$round"
            val aId = "a-$round"
            val files = mutableListOf<FileAttachment>()
            // Spread 400 images across user rounds + attach 6 giant novel .txt files
            if (round <= 400) {
                imgCounter += 1
                files.add(
                    FileAttachment(
                        id = "img-$imgCounter",
                        name = "scene_$imgCounter.jpg",
                        size = 420_000L,
                        isImage = true,
                        mimeType = "image/jpeg",
                        localFileName = "scene_$imgCounter.jpg",
                    )
                )
            }
            if (round % 160 == 0 && round <= 960) {
                files.add(
                    FileAttachment(
                        id = "novel-$round",
                        name = "长篇卷${round / 160}.txt",
                        size = 2_097_152L,
                        isImage = false,
                        mimeType = "text/plain",
                        localFileName = "novel_$round.txt",
                    )
                )
            }
            val uMsg = ChatMessage(
                id = uId,
                parentId = prevId,
                selectedChildId = aId,
                role = "user",
                content = "第${round}轮指令：继续推进\"长安夜雨\"\\卷宗\t并结合附件图片细节。",
                files = files,
            )
            val body = "第${round}章：风吹过朱雀大街，沈言翻开卷宗，发现第${round}条隐秘线索与“玄铁令”有关。\n「天色将明。」"
            val aMsg = ChatMessage(
                id = aId,
                parentId = uId,
                selectedChildId = if (round < 1000) "u-${round + 1}" else null,
                role = "assistant",
                content = body,
                blocks = listOf(ReplyBlock.Text(id = "tb-$round", text = body)),
                status = ReplyStatus.DONE,
            )
            msgs.add(uMsg)
            msgs.add(aMsg)
            prevId = aId
        }
        val session = ChatSession(
            id = "sess-1k",
            title = "千轮长篇 · 400图压测",
            rootMessageId = "u-1",
            messages = msgs,
        ).normalizedTree()

        val t0 = System.nanoTime()
        val encoded = ChatDatabase.encodeSession(session)
        val decoded = ChatDatabase.decodeSession(encoded)
        val visible = decoded.visibleMessages()
        val searchBody = ChatDatabase.buildSearchBodyLower(decoded)
        val stats = com.rankchord.nuwa.nativeapp.service.ContextCompaction.inspectContextStats(visible, null, null)
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000L

        assertEquals(2000, visible.size)
        assertEquals(400, visible.sumOf { m -> m.files.count { it.isImage } })
        assertEquals(6, visible.sumOf { m -> m.files.count { !it.isImage } })
        assertTrue(visible[0].content.contains("\"长安夜雨\"\\卷宗\t"))
        assertTrue(searchBody.contains("第1000条隐秘线索"))
        assertTrue(searchBody.contains("长篇卷6.txt"))
        assertTrue(stats.effectiveTokens > 10_000)
        assertEquals(1000, stats.totalRounds)
        assertTrue("Expected 1,000-round pipeline < 5000ms, took ${elapsedMs}ms", elapsedMs < 5000L)
    }
}
