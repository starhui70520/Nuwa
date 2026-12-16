package com.rankchord.nuwa.nativeapp.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SearchTokenBoundaryTest {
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

    @Test
    fun boundedTermsKeepTheWholeQueryForVerification() {
        val nine = SearchTokenizer.parseQuery("甲 乙 丙 丁 戊 己 庚 辛 壬")!!
        assertNull(SearchTokenizer.extractSnippet("甲乙丙丁戊己庚辛", nine.clauses))
        assertTrue(SearchTokenizer.matchesAllClauses("甲乙丙丁戊己庚辛壬", nine.clauses))
        val many = SearchTokenizer.parseQuery((1..2_000).joinToString("-") { "word$it" })!!
        assertTrue(many.ftsMatchExpr.split(' ').size <= 32)
        assertTrue(SearchTokenizer.infixExpression(many)!!.split(' ').size <= 32)
    }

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
