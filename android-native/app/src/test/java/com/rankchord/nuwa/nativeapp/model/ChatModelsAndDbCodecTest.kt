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
}
