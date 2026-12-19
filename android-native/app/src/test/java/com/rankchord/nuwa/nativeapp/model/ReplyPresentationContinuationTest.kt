package com.rankchord.nuwa.nativeapp.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 思考模式续写正文保真（`ReplyPresentation.build`，FL-03）纯 JVM 回归测试。
 *
 * - 模块职责：验证续写产生的 `[Thinking_1, Text_1, Thinking_2, Text_2]` 块序列中，第一段已落定正文不会被第二段思考吞进折叠步骤。
 * - 核心约束：answer / copyAnswer 必须同时包含两段正文；仅真正位于工具调用之前的过渡文本才归入 `ReplyStep.Preamble`。
 */
class ReplyPresentationContinuationTest {
    private fun searchTool(id: String = "tu-1") = ReplyBlock.ServerToolUse(
        id = id,
        info = ServerToolUseInfo(
            id = id,
            name = "deepseek_web_search",
            kind = "search",
            action = "search",
            queries = listOf("Nuwa 续写"),
        ),
    )

    /** 思考模式续写：第二段 Thinking 到达时不得把第一段正文降级为 preamble，复制/TTS 文本完整保留前后两段。 */
    @Test
    fun continuationThinkingDoesNotDemoteSettledFirstParagraphIntoPreamble() {
        val msg = ChatMessage(
            role = "assistant",
            status = ReplyStatus.DONE,
            blocks = listOf(
                ReplyBlock.Thinking(text = "第一段思考", elapsedSeconds = 1.2),
                ReplyBlock.Text(text = "第一段正文，风起长安。"),
                ReplyBlock.Thinking(text = "续写思考", elapsedSeconds = 0.8),
                ReplyBlock.Text(text = "第二段正文，雨落朱雀街。"),
            ),
        )
        val pres = ReplyPresentation.build(msg)
        assertEquals("第一段正文，风起长安。第二段正文，雨落朱雀街。", pres.answer)
        assertEquals(pres.answer, pres.copyAnswer)
        val preambleText = pres.steps.filterIsInstance<ReplyStep.Preamble>().joinToString("") { it.text }
        assertFalse("已落定的第一段正文绝不能进入 preamble 折叠步骤", preambleText.contains("第一段正文"))
        val thoughtText = pres.steps.filterIsInstance<ReplyStep.Thought>().joinToString("") { it.text }
        assertTrue(thoughtText.contains("第一段思考"))
        assertTrue(thoughtText.contains("续写思考"))
    }

    /** 工具调用前的过渡文本仍归入 preamble，最终回答只保留工具结果之后的正文。 */
    @Test
    fun transitionalTextBeforeToolCallStillBecomesPreamble() {
        val msg = ChatMessage(
            role = "assistant",
            status = ReplyStatus.DONE,
            blocks = listOf(
                ReplyBlock.Thinking(text = "先想一下", elapsedSeconds = 1.0),
                ReplyBlock.Text(text = "让我先搜索一下最新资料。"),
                searchTool(),
                ReplyBlock.WebSearchResult(
                    toolUseId = "tu-1",
                    items = listOf(WebSearchResultItem(url = "https://rankchord.com", title = "Nuwa")),
                ),
                ReplyBlock.Thinking(text = "根据搜索结果整理", elapsedSeconds = 0.6),
                ReplyBlock.Text(text = "最终回答在这里。"),
            ),
        )
        val pres = ReplyPresentation.build(msg)
        assertEquals("最终回答在这里。", pres.answer)
        val preambleText = pres.steps.filterIsInstance<ReplyStep.Preamble>().joinToString("") { it.text }
        assertTrue(preambleText.contains("让我先搜索一下最新资料。"))
        assertTrue(pres.steps.any { it is ReplyStep.Search })
    }

    /** 首段含工具过渡文本且随后发生续写时：preamble 只收编过渡文本，首段与续写的全部正文都留在最终回答。 */
    @Test
    fun continuationAfterToolPreambleKeepsAllAnswerParagraphs() {
        val msg = ChatMessage(
            role = "assistant",
            status = ReplyStatus.DONE,
            blocks = listOf(
                ReplyBlock.Thinking(text = "需要查资料", elapsedSeconds = 0.5),
                ReplyBlock.Text(text = "我查一下。"),
                searchTool(),
                ReplyBlock.WebSearchResult(
                    toolUseId = "tu-1",
                    items = listOf(WebSearchResultItem(url = "https://rankchord.com", title = "Nuwa")),
                ),
                ReplyBlock.Text(text = "查到的第一段正文。"),
                ReplyBlock.Thinking(text = "继续写完", elapsedSeconds = 0.4),
                ReplyBlock.Text(text = "续写的第二段正文。"),
            ),
        )
        val pres = ReplyPresentation.build(msg)
        assertTrue(pres.answer.contains("查到的第一段正文。"))
        assertTrue(pres.answer.contains("续写的第二段正文。"))
        assertEquals(pres.answer, pres.copyAnswer)
        val preambleText = pres.steps.filterIsInstance<ReplyStep.Preamble>().joinToString("") { it.text }
        assertTrue(preambleText.contains("我查一下。"))
        assertFalse(preambleText.contains("查到的第一段正文。"))
        assertFalse(preambleText.contains("续写的第二段正文。"))
    }
}
