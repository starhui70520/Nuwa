package com.rankchord.nuwa.nativeapp

import android.content.Context
import android.database.sqlite.SQLiteException
import android.os.CancellationSignal
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SearchIndexDatabase
import com.rankchord.nuwa.nativeapp.data.SearchTokenizer
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

/** Uses private throwaway databases, never the application's chat or search databases. */
@RunWith(AndroidJUnit4::class)
class SearchPagingRegressionTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "test-search-" + UUID.randomUUID() + ".db"
    private val index = SearchIndexDatabase(context, name)

    @After
    fun closeDatabase() {
        index.close()
        context.deleteDatabase(name)
    }

    private fun chat(id: String, vararg texts: String) = ChatSession(
        id = id,
        title = "",
        updatedAt = 123L,
        messages = texts.mapIndexed { i, text -> ChatMessage(id = "m$i", role = "user", content = text) },
    )

    @Test
    fun pagesOverRepeatedSessionsAndFalsePositivesUntilDistinctResultsAreFound() {
        val older = chat("older", "林黛玉远足")
        val falsePositives = chat("false", *Array(650) { "林黛和黛玉" })
        val hot = chat("hot", *Array(650) { "林黛玉作诗" })
        val sessions = listOf(older, falsePositives, hot)
        val raw = sessions.associate { it.id to ChatDatabase.encodeSession(it) }
        assertEquals(1_301, index.indexSessionsIncremental(sessions))
        var loads = 0
        val hits = index.search("林黛玉", { id -> loads++; raw[id] }, { null })
        assertEquals(listOf("hot", "older"), hits.map { it.sessionId })
        assertEquals(3, loads)
        assertEquals("m649", hits.first().messageId)
        assertTrue(hits.all { it.snippetText.substring(it.highlightStart, it.highlightEnd) == "林黛玉" })
        val canceled = CancellationSignal()
        val aborted = index.search("林黛玉", { id -> canceled.cancel(); raw[id] }, { null }, cancellationSignal = canceled)
        assertTrue(aborted.isEmpty())
    }

    @Test
    fun punctuationAndSupplementarySymbolsAreSearchableInNonResidentMessages() {
        val a = chat("a", "红🦊蓝🌊 桥下，雪落", "读本_章节 · 石桥")
        val b = chat("b", "红🦁蓝🌳 桥下雪落", "读本章节 石桥")
        val raw = listOf(a, b).associate { it.id to ChatDatabase.encodeSession(it) }
        index.indexSessionsIncremental(listOf(a, b))
        for (query in listOf("🦊", "🌊", "读本_章节", "桥下,雪落", "·", "红🦊蓝")) {
            val hit = index.search(query, raw::get, { null }).single()
            assertEquals("a", hit.sessionId)
            assertEquals(SearchTokenizer.normalizeForMatch(query),
                SearchTokenizer.normalizeForMatch(hit.snippetText.substring(hit.highlightStart, hit.highlightEnd)))
        }
        assertTrue(index.search("🪼", raw::get, { null }).isEmpty())
        assertTrue(index.search("红🦁蓝🌊", raw::get, { null }).isEmpty())
    }

    @Test
    fun mixedWidthInfixBlockOnlyAndOversizeTailAreSearchable() {
        val block = ChatMessage(
            id = "answer",
            role = "assistant",
            blocks = listOf(
                ReplyBlock.Text(text = "北"),
                ReplyBlock.Text(text = "京 ＤｅｅｐＳｅｅｋ AI_a7"),
                ReplyBlock.Thinking(text = "第一条线索"),
            ),
        )
        val source = chat("one").copy(messages = listOf(block))
        val large = chat("large", (1..9_000).joinToString(" ") { "key$it" } + " 稀有末尾")
        val other = chat("other", "北京 se ee ek")
        val sessions = listOf(source, large, other)
        val raw = sessions.associate { it.id to ChatDatabase.encodeSession(it) }
        index.indexSessionsIncremental(sessions)
        for (query in listOf("北京 seek", "ＥＰＳ", "pS", "i_a7", "第一条线索")) {
            val hits = index.search(query, raw::get, { null })
            assertEquals(query, listOf("one"), hits.map { it.sessionId })
            assertEquals("answer", hits.single().messageId)
        }
        assertEquals("large", index.search("稀有末尾", raw::get, { null }).single().sessionId)
        assertTrue(index.search("完全不存在", raw::get, { null }).isEmpty())
    }

    @Test
    fun titleOnlyDoesNotCertifyBodyAndInvalidationRejectsOldBatches() {
        val first = chat("first", "首条")
        val last = chat("last", "末条")
        val ids = listOf("first") + List(1_050) { "unknown$it" } + listOf("last")
        index.indexSessionTitleOnly(first.id, "旧标题", 120)
        assertTrue(index.getIndexedSessionTimestamps(ids).isEmpty())
        index.indexSessionsIncremental(listOf(first, last))
        index.indexSessionTitleOnly(first.id, "新标题", 500)
        assertEquals(mapOf("first" to 123L, "last" to 123L), index.getIndexedSessionTimestamps(ids))
        assertEquals(mapOf("last" to 123L), index.getIndexedSessionTimestamps(listOf("last")))
        assertEquals("first", index.search("新标题", { null }, { null }).single().sessionId)
        assertTrue(index.search("旧标题", { null }, { null }).isEmpty())
        val generation = index.writeGeneration
        index.invalidateSessionBodies(ids.dropLast(1))
        assertEquals(0, index.indexSessionsIncremental(listOf(first), generation))
        assertEquals(mapOf("last" to 123L), index.getIndexedSessionTimestamps(ids))
        index.indexSessionIncremental(chat("first", "相同时间戳的不同正文"))
        assertEquals(123L, index.getIndexedSessionTimestamps(ids)[first.id])
        assertTrue(index.queryRawCandidates("首条").isEmpty())
    }

    @Test
    fun failedBatchRollsBackBodiesPostingsAndTimestamps() {
        val original = chat("saved", "原文")
        index.indexSessionIncremental(original)
        index.writableDatabase.execSQL(
            "CREATE TRIGGER inject BEFORE INSERT ON search_docs WHEN NEW.session_id = 'fail' " +
                "BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END"
        )
        val changed = chat("saved", "修改版").copy(updatedAt = 456L)
        try {
            index.indexSessionsIncremental(listOf(changed, chat("fail", "第二条")))
            fail("The injected transaction must fail")
        } catch (_: SQLiteException) {
            // The entire batch must remain retryable.
        }
        assertEquals(mapOf("saved" to 123L), index.getIndexedSessionTimestamps(listOf("saved", "fail")))
        assertEquals(1, index.queryRawCandidates("原文").size)
        assertTrue(index.queryRawCandidates("修改版").isEmpty())
        index.writableDatabase.execSQL("DROP TRIGGER inject")
        assertEquals(2, index.indexSessionsIncremental(listOf(changed, chat("fail", "第二条"))))
        assertEquals(456L, index.getIndexedSessionTimestamps(listOf("saved"))["saved"])
    }

    @Test
    fun aHiddenAnswerIsNotAJumpTargetUntilItsBranchIsSelectedAgain() {
        fun branch(answer: String) = chat("branch").copy(
            rootMessageId = "q",
            messages = listOf(
                ChatMessage(id = "q", role = "user", content = "问题", selectedChildId = answer),
                ChatMessage(id = "first", role = "assistant", parentId = "q", content = "霜降"),
                ChatMessage(id = "second", role = "assistant", parentId = "q", content = "春分"),
            ),
        )
        for (selected in listOf("first", "second", "first")) {
            val current = branch(selected)
            index.indexSessionIncremental(current)
            val raw = ChatDatabase.encodeSession(current)
            val visible = if (selected == "first") "霜降" else "春分"
            val hidden = if (selected == "first") "春分" else "霜降"
            assertEquals(selected, index.search(visible, { raw }, { null }).single().messageId)
            assertTrue(index.search(hidden, { raw }, { null }).isEmpty())
        }
    }

    @Test
    fun mixedTermsRejectSeparatedNeighborsWithoutLosingInfixOrWidthMatches() {
        val sessions = listOf(
            chat("exact", "剧情。", "第１卷", "写abcXYZ_故事"),
            chat("separate", "剧情继续。", "第1 卷", "写abcXYZ _故事"),
        )
        val sources = sessions.associate { it.id to ChatDatabase.encodeSession(it) }
        assertEquals(6, index.indexSessionsIncremental(sessions))
        for (q in listOf("剧情。", "第1卷", "xyz_故事")) {
            val result = index.search(q, { id -> assertEquals(q, "exact", id); sources[id] }, { null })
            assertEquals(q, "exact", result.single().sessionId)
        }
        assertEquals(2, index.search("第1 卷", { sources[it] }, { null }).size)
        assertEquals(2, index.search("剧情 。", { sources[it] }, { null }).size)
        assertEquals(0, index.indexSessionsIncremental(sessions))
    }

    @Test
    fun versionThreePostingsSurviveUpgradeUntilTheirBoundaryTermsAreReady() {
        val session = chat("version3", "第1卷")
        val raw = ChatDatabase.encodeSession(session)
        val db = index.writableDatabase
        db.execSQL("INSERT INTO indexed_sessions VALUES ('version3','',123,0,1,123)")
        db.execSQL("INSERT INTO history_coverage VALUES (1, 'v3')")
        db.execSQL("INSERT INTO search_docs VALUES (1,'version3','m0',1,'user',123,?,1)",
            arrayOf<Any>(SearchTokenizer.stableHash64("第1卷")))
        db.execSQL("INSERT INTO search_fts(rowid,tokens) VALUES(1,'第 1 卷')")
        db.version = 3
        index.close()
        assertFalse(index.covers("v3"))
        assertTrue(index.getIndexedSessionTimestamps().isEmpty())
        assertEquals("m0", index.search("第1卷", { raw }, { null }, allowLegacySymbols = true).single().messageId)
        assertEquals(1, index.indexSessionIncremental(session))
        assertEquals("m0", index.search("第1卷", { raw }, { null }).single().messageId)
        assertEquals(0, index.indexSessionIncremental(session))
        assertEquals(1L, index.getActiveDocCount())
    }

    @Test
    fun wordOnlyV2PostingsRemainAvailableUntilTheNewSymbolIndexIsBuilt() {
        val session = chat("symbols", "桥下·雪落")
        val raw = ChatDatabase.encodeSession(session)
        val db = index.writableDatabase
        db.execSQL("INSERT INTO indexed_sessions VALUES ('symbols','',123,0,1,123)")
        db.execSQL("INSERT INTO history_coverage VALUES (1, 'v2')")
        db.execSQL("INSERT INTO search_docs VALUES (1,'symbols','m0',1,'user',123,?,1)",
            arrayOf<Any>(SearchTokenizer.stableHash64("桥下·雪落")))
        db.execSQL("INSERT INTO search_fts(rowid,tokens) VALUES(1,'桥下 下 雪落 落')")
        db.version = 2
        index.close()
        assertFalse(index.covers("v2"))
        assertTrue(index.getIndexedSessionTimestamps().isEmpty())
        assertEquals("symbols", index.search("桥下·雪落", { raw }, { null }, allowLegacySymbols = true).single().sessionId)
        assertEquals(1, index.indexSessionIncremental(session))
        assertEquals("m0", index.search("·", { raw }, { null }).single().messageId)
        assertEquals(0, index.indexSessionIncremental(session))
        assertEquals(1L, index.getActiveDocCount())
    }

    @Test
    fun v1PostingsStayVisibleWhileOldAndTitleOnlyBodiesAwaitBackfill() {
        val session = chat("old", "DeepSeek")
        val raw = ChatDatabase.encodeSession(session)
        context.openOrCreateDatabase(name, Context.MODE_PRIVATE, null).use { db ->
            db.execSQL(
                "CREATE TABLE indexed_sessions(session_id TEXT PRIMARY KEY, title TEXT NOT NULL, " +
                    "updated_at INTEGER NOT NULL, title_hash INTEGER NOT NULL, active_doc_count INTEGER NOT NULL)"
            )
            db.execSQL(
                "CREATE TABLE search_docs(doc_id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, " +
                    "message_id TEXT NOT NULL, round_num INTEGER NOT NULL, role TEXT NOT NULL, updated_at INTEGER NOT NULL, " +
                    "content_hash INTEGER NOT NULL, active INTEGER NOT NULL)"
            )
            db.execSQL("CREATE VIRTUAL TABLE search_fts USING fts4(tokens,content=\"\",tokenize=simple,order=desc)")
            db.execSQL("INSERT INTO indexed_sessions VALUES ('old','',123,0,1), ('renamed','草稿',124,0,1)")
            db.execSQL(
                "INSERT INTO search_docs VALUES (1,'old','m0',1,'user',123,?,1)",
                arrayOf<Any>(SearchTokenizer.stableHash64("DeepSeek")),
            )
            db.execSQL("INSERT INTO search_fts(rowid,tokens) VALUES(1,'deepseek')")
            db.version = 1
        }
        assertTrue(index.getIndexedSessionTimestamps(listOf("old", "renamed")).isEmpty())
        assertEquals("old", index.search("Deep", { raw }, { null }).single().sessionId)
        index.indexSessionIncremental(session)
        index.close()
        assertEquals("old", index.search("seek", { raw }, { null }).single().sessionId)
        assertFalse("renamed" in index.getIndexedSessionTimestamps(listOf("old", "renamed")))
        assertEquals(0, index.indexSessionIncremental(session))
        assertEquals(1L, index.getActiveDocCount())
    }
}
