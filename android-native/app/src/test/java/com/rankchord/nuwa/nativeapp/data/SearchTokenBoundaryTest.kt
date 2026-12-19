package com.rankchord.nuwa.nativeapp.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 历史全文检索与工坊知识检索双轨分词边界、符号编码及原始 JSON 零解码提取（[SearchTokenizer]）JVM 单元测试。
 *
 * - **模块职责**：精细校验 [SearchTokenizer] 在历史会话索引（`tokenizeForHistory`，支持 ASCII 二元中缀、单码点符号/Emoji 词条、跨语种脚本紧邻边界与 8,192 词 `OVERFLOW_TERM` 溢出标记）与工坊知识库索引（`tokenizeForIndex`，保持纯词项排序不受符号与中缀污染）之间的契约隔离，以及 `extractMessageTextFromSessionJson` 对格式化旧版 JSON、转义双引号消息 ID 和 `ReplyBlock` 显示块边界的精确还原。
 * - **调用链与依赖**：由 JUnit4 运行；直接测试 [SearchTokenizer] 与 [ParsedSearchQuery] 各静态解析/校验入口。
 * - **核心约束**：
 *   1. FTS 匹配表达式与中缀表达式最多截取 32 个高区分度词条控制 SQLite 查询开销，但 `clauses` 必须完整保留原始全部子句用于加载后的内存精确校验。
 *   2. 当消息同时存在旧 `content` 与结构化 `blocks` 时，`extractMessageTextFromSessionJson` 必须以实际渲染的 `blocks` 拼接边界为准（相邻 `text` 块直接拼接，`thinking` 块换行分隔），且严禁把块内部 `"id":"b"` 误当作顶层消息 ID。
 */
class SearchTokenBoundaryTest {
    /** 验证历史分词额外生成 ASCII 二元中缀与尾字符以支持子串检索（如 `"ＳｅｅＫ"` -> `"se ee ek"`），而知识库分词保持整词不变且拒绝离散二元组假命中。 */
    @Test
    fun historyPairsSupportInfixWithoutChangingKnowledgeTerms() {
        val source = "北极 ＤｅｅｐＳｅｅｋ AI_a7 55678"
        val history = SearchTokenizer.tokenizeForHistory(source).split(' ').toSet()
        assertTrue(history.containsAll(setOf("北极", "极", "deepseek", "se", "ee", "ek", "k", "ai", "a7", "56", "67")))
        assertEquals("北极 极 deepseek ai_a7 55678", SearchTokenizer.tokenizeForIndex(source))
        val query = SearchTokenizer.parseQuery("ＳｅｅＫ 北京")!!
        assertEquals("seek* 北京", query.ftsMatchExpr)
        assertEquals("se ee ek 北京", SearchTokenizer.infixExpression(query))
        assertNull(SearchTokenizer.infixExpression(SearchTokenizer.parseQuery("北极 56")!!))
        assertNotNull(SearchTokenizer.extractSnippet(source, listOf("seek", "67")))
        assertNull(SearchTokenizer.extractSnippet("se ee ek 北京", query.clauses))
    }

    /** 验证补充平面 Emoji（`🦊`、`🐳`）与标点在历史索引中按单码点独立成词、不混入知识库分词，且支持 `withoutSymbolTerms` 向旧版无符号索引降级。 */
    @Test
    fun historySymbolTermsUseOnePerCodePointAndStayOutOfKnowledgeRanking() {
        val source = "一次🦊🐳，ＦＯＯ_雪落"
        val terms = SearchTokenizer.tokenizeForHistory(source).split(' ')
        val fox = SearchTokenizer.parseQuery("🦊")!!
        assertTrue(fox.ftsMatchExpr in terms)
        assertFalse(fox.ftsMatchExpr.contains(' '))
        assertFalse(fox.ftsMatchExpr in SearchTokenizer.tokenizeForIndex(source))
        assertNull(SearchTokenizer.withoutSymbolTerms(fox))
        val query = SearchTokenizer.parseQuery("🐳,foo_雪落")!!
        assertTrue(query.ftsMatchExpr.split(' ').all { it.removeSuffix("*") in terms })
        assertEquals("foo* 雪落", SearchTokenizer.withoutSymbolTerms(query)?.ftsMatchExpr)
        assertTrue(SearchTokenizer.historyHash("桥下·雪落") != SearchTokenizer.stableHash64("桥下·雪落"))
    }

    /** 验证汉字、数字、拉丁字母与连接符交界处能严格区分无空格紧邻（如 `"第1卷"` 匹配全角 `"第１卷"` 但拒绝 `"第1 卷"`），同时 `narrowHistoryExpression` 自动剔除已被复合边界覆盖的冗余单字前缀。 */
    @Test
    fun scriptTransitionsRespectSpacingWidthAndLegacyWordMatches() {
        val cases = listOf(
            Triple("剧情。", "剧情继续。", "剧情。"),
            Triple("第1卷", "第1 卷", "第１卷"),
            Triple("A_甲", "a_ 甲", "Ａ＿甲"),
            Triple("桥-2", "桥- 2", "桥-２"),
        )
        for ((q, miss, exact) in cases) {
            val parsed = SearchTokenizer.parseQuery(q)!!
            val old = SearchTokenizer.withoutSymbolTerms(parsed)!!
            fun accepts(text: String, query: ParsedSearchQuery): Boolean {
                val terms = SearchTokenizer.tokenizeForHistory(text).split(' ')
                return query.ftsMatchExpr.split(' ').all { token ->
                    if (token.endsWith('*')) terms.any { it.startsWith(token.dropLast(1)) }
                    else token in terms
                }
            }
            assertTrue(q, accepts(miss, old))
            assertFalse(q, accepts(miss, parsed))
            assertTrue(q, accepts(exact, parsed))
            assertTrue(SearchTokenizer.matchesAllClauses(exact, parsed.clauses))
        }
        val mixed = SearchTokenizer.parseQuery("第1卷 2")!!.ftsMatchExpr
        val fast = SearchTokenizer.narrowHistoryExpression(mixed)
        assertTrue("2*" in fast)
        assertFalse(fast.split(' ').any { it == "1*" || it == "第*" || it == "卷*" })
        assertEquals("第* 1* 卷*", SearchTokenizer.parseQuery("第 1 卷")!!.ftsMatchExpr)
    }

    /** 验证超长多词查询（如 2,000 个连字符词）将 FTS 查询词条数限制在 `<= 32` 以内，同时保留全部 9+ 子句在二次验证阶段淘汰缺词文档。 */
    @Test
    fun boundedTermsKeepTheWholeQueryForVerification() {
        val nine = SearchTokenizer.parseQuery("甲 乙 丙 丁 戊 己 庚 辛 壬")!!
        assertNull(SearchTokenizer.extractSnippet("甲乙丙丁戊己庚辛", nine.clauses))
        assertTrue(SearchTokenizer.matchesAllClauses("甲乙丙丁戊己庚辛壬", nine.clauses))
        val many = SearchTokenizer.parseQuery((1..2_000).joinToString("-") { "word$it" })!!
        assertTrue(many.ftsMatchExpr.split(' ').size <= 32)
        assertTrue(SearchTokenizer.infixExpression(many)!!.split(' ').size <= 32)
    }

    /** 验证超过 8,192 词上限的超长文档在末尾追加 `OVERFLOW_TERM` 哨兵词，使尾部未入倒排表的关键词仍能通过精确文本回扫命中。 */
    @Test
    fun capMarksDocumentsForExactTailVerification() {
        val body = (1..9_000).joinToString(" ") { "key$it" } + " 针对末尾"
        val tokens = SearchTokenizer.tokenizeForHistory(body).split(' ')
        assertTrue(tokens.size <= 8_193)
        assertEquals(SearchTokenizer.OVERFLOW_TERM, tokens.last())
        assertFalse("针对" in tokens)
        assertNotNull(SearchTokenizer.extractSnippet(body, listOf("针对末尾")))
        assertEquals(SearchTokenizer.stableHash64("中文短句"), SearchTokenizer.historyHash("中文短句"))
        assertTrue(SearchTokenizer.stableHash64("DeepSeek") != SearchTokenizer.historyHash("DeepSeek"))
    }

    /** 验证含换行缩进空格的旧版格式化 JSON、`rootMessageId`/`selectedChildId` 同名引用字段以及含转义引号的特殊消息 ID（`m\"3`）均能零偏差定位到正确的目标消息正文。 */
    @Test
    fun oldPrettyJsonAndReferencesCannotResolveToTheWrongMessage() {
        val old = """
            {"rootMessageId":"m2","messages":[
               {"id" : "m1", "selectedChildId":"m2","role":"user","content":"不是这一条"},
               {"id" : "m2", "role":"assistant","content":"命中正文"},
               {"id" : "m\"3", "role":"user","content":"特殊编号"}
            ]}
        """.trimIndent()
        assertEquals("命中正文", SearchTokenizer.extractMessageTextFromSessionJson(old, "m2"))
        assertEquals("特殊编号", SearchTokenizer.extractMessageTextFromSessionJson(old, "m\"3"))
        assertNull(SearchTokenizer.extractMessageTextFromSessionJson(old, "missing"))
    }

    /** 验证包含 `blocks` 数组的助手消息忽略过期的顶层 `content`，按实际显示块拼接规则（连续文本块无缝合并、思考块换行追加）提取待核验文本，且不误匹配子块 ID。 */
    @Test
    fun messageVerificationUsesTheDisplayedBlockBoundaries() {
        val json = """
            {"messages":[{"id":"a","role":"assistant","content":"过期正文","blocks":[
                {"id":"b","type":"text","text":"北"},
                {"id":"c","type":"text","text":"京"},
                {"id":"d","type":"thinking","text":"线索一"},
                {"id":"e","type":"thinking","text":"线索二"}
            ]}]}
        """.trimIndent()
        val text = SearchTokenizer.extractMessageTextFromSessionJson(json, "a")
        assertEquals("北京\n线索一\n线索二", text)
        assertNull(SearchTokenizer.extractMessageTextFromSessionJson(json, "b"))
    }
}
