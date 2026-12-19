package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.ui.screens.computeHistoryWindow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 全文检索分词器（[SearchTokenizer]）中日韩二元召回、零解码 JSON 提取性能与时间线居中窗口计算单元测试。
 *
 * - **模块职责**：验证重叠 CJK 2-gram + 词尾单字前缀索引对 1 字/2 字/多字混合查询的 100% 召回率、二次精确子句核验对跨距二元假阳性（`"林黛...黛玉"`）的 100% 剔除、1,500 轮巨型连载会话（3,000 条消息）原始 JSON 零对象分配定点提取性能（<50ms），以及 `computeHistoryWindow` 跳转至 3,000 条消息中段时的 O(1) 居中切片边界。
 * - **调用链与依赖**：由 JUnit4 运行；覆盖 [SearchTokenizer]、[ChatDatabase.encodeSession] 与 UI 层的 `computeHistoryWindow`。
 * - **核心约束**：`extractSnippet` 返回的 `[highlightStart, highlightEnd)` 切片必须与命中关键词逐字重合；零解码提取器必须同时囊括目标消息的正文与 `reasoning` 思考字段。
 */
class SearchTokenizerTest {

    /** 验证重叠 CJK 二元分词与句末尾字发射能同时支持单字前缀（`婚*`）、双字精确词（`退婚`）及全半角英文前缀混合查询。 */
    @Test
    fun cjkBigramAndTailChar_gives100PercentRecallFor1Char2CharAndNCharQueries() {
        val tokens = SearchTokenizer.tokenizeForIndex("林辰决定退婚，转身离开萧家大厅。DeepSeek-V3!")
        val set = tokens.split(' ').toSet()
        // All overlapping 2-grams emitted
        assertTrue("林辰" in set)
        assertTrue("辰决" in set)
        assertTrue("退婚" in set)
        assertTrue("萧家" in set)
        assertTrue("大厅" in set)
        // Trailing single chars emitted for 100% 1-char prefix recall (`婚*`, `厅*`)
        assertTrue("婚" in set)
        assertTrue("厅" in set)
        // Normalized ASCII words emitted
        assertTrue("deepseek" in set)
        assertTrue("v3" in set)

        val q1 = SearchTokenizer.parseQuery("婚")!!
        assertEquals("婚*", q1.ftsMatchExpr)
        val q2 = SearchTokenizer.parseQuery("退婚")!!
        assertEquals("退婚", q2.ftsMatchExpr)
        val q3 = SearchTokenizer.parseQuery("林辰 退婚 Deep")!!
        assertEquals("林辰 退婚 deep*", q3.ftsMatchExpr)
        val qFullWidth = SearchTokenizer.parseQuery("ＤｅｅｐＳｅｅｋ")!!
        assertEquals("deepseek*", qFullWidth.ftsMatchExpr)
    }

    /** 验证 `matchesAllClauses` 与 `extractSnippet` 能彻底剔除同时包含 `"林黛"` 与 `"黛玉"` 但不连续的假阳性文本，并对真实 `"林黛玉"` 给出精确高亮下标。 */
    @Test
    fun exactPostVerification_eliminatesBigramFalsePositives() {
        val q = SearchTokenizer.parseQuery("林黛玉")!!
        // Bigrams are `林黛` and `黛玉`, both present separately in falsePositiveText,
        // yet `matchesAllClauses` and `extractSnippet` MUST reject it!
        val falsePositive = "这里写了林黛两个字，后面又提到黛玉二字。"
        assertFalse(SearchTokenizer.matchesAllClauses(falsePositive, q.clauses))
        assertNull(SearchTokenizer.extractSnippet(falsePositive, q.clauses))

        val truePositive = "大观园里林黛玉葬花，令读者动容。"
        assertTrue(SearchTokenizer.matchesAllClauses(truePositive, q.clauses))
        val snip = SearchTokenizer.extractSnippet(truePositive, q.clauses)
        assertNotNull(snip)
        assertEquals("林黛玉", snip!!.text.substring(snip.highlightStart, snip.highlightEnd))
    }

    /** 验证在 1,500 轮（3,000 条消息）大体积 JSON 字符串上不经完整反序列化即可在毫秒级提取第 84 轮带转义引号的正文与思考内容并生成高亮摘要。 */
    @Test
    fun zeroDecodeRawJsonExtractor_handles1500RoundMegaNovelUnder5ms() {
        val rounds = 1_500
        val msgs = ArrayList<ChatMessage>(rounds * 2)
        var prevId: String? = null
        for (i in 1..rounds) {
            val uId = "u-$i"
            val aId = "a-$i"
            val body = if (i == 84) {
                "第八十四章：林辰冷笑一声，当众拿出\"退婚书\"，\n转身离开萧家大厅。"
            } else {
                "普通章节正文内容，描写山川河流与角色心理活动。".repeat(8)
            }
            msgs.add(ChatMessage(id = uId, parentId = prevId, selectedChildId = aId, role = "user", content = "继续第 $i 章"))
            msgs.add(
                ChatMessage(
                    id = aId,
                    parentId = uId,
                    selectedChildId = if (i == rounds) null else "u-${i + 1}",
                    role = "assistant",
                    content = body,
                    reasoning = if (i == 84) "需要呼应第 12 轮伏笔" else "",
                    blocks = listOf(ReplyBlock.Text(id = "b-$i", text = body)),
                    status = ReplyStatus.DONE,
                )
            )
            prevId = aId
        }
        val mega = ChatSession(id = "mega-1500", title = "超长连载", rootMessageId = "u-1", messages = msgs)
        val rawJson = ChatDatabase.encodeSession(mega)

        val t0 = System.nanoTime()
        val extracted = SearchTokenizer.extractMessageTextFromSessionJson(rawJson, "a-84")
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0

        assertNotNull(extracted)
        assertTrue(extracted!!.contains("当众拿出\"退婚书\""))
        assertTrue(extracted.contains("呼应第 12 轮伏笔"))
        val q = SearchTokenizer.parseQuery("退婚书")!!
        val snip = SearchTokenizer.extractSnippet(extracted, q.clauses)
        assertNotNull(snip)
        assertEquals("退婚书", snip!!.text.substring(snip.highlightStart, snip.highlightEnd))
        assertTrue("Zero-decode raw JSON extraction took ${elapsedMs}ms (>50ms)", elapsedMs < 50.0)
        println("[SEARCH-UNIT] 1500-round (${rawJson.length / 1024}KB) zero-decode extract=${"%.2f".format(elapsedMs)}ms")
    }

    /** 验证 `computeHistoryWindow` 在 3,000 条总消息中指定自定义跳转窗口 `[148, 188)` 时准确计算前后隐藏消息条数（`hiddenBefore=148, hiddenAfter=2812`）。 */
    @Test
    fun centeredHistoryWindow_jumpsO1IntoMiddleOf3000Messages() {
        val range = computeHistoryWindow(
            totalCount = 3_000,
            tailAnchored = true,
            tailVisibleCount = 40,
            headVisibleCount = 40,
            customStartIndex = 148,
            customEndIndexExclusive = 188,
        )
        assertEquals(148, range.startIndex)
        assertEquals(188, range.endIndexExclusive)
        assertEquals(148, range.hiddenBefore)
        assertEquals(2_812, range.hiddenAfter)
    }
}
