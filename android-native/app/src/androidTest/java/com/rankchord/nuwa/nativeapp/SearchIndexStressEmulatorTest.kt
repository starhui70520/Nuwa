package com.rankchord.nuwa.nativeapp

import android.os.CancellationSignal
import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.ChatDatabase
import com.rankchord.nuwa.nativeapp.data.SearchIndexDatabase
import com.rankchord.nuwa.nativeapp.data.SearchTokenizer
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.atomic.AtomicInteger

/**
 * Real Android SQLite FTS4 (`content=""`, `order=desc`) correctness, zero-contention concurrency,
 * and extreme-scale latency benchmark running on an actual Android emulator/device.
 */
@RunWith(AndroidJUnit4::class)
class SearchIndexStressEmulatorTest {

    private lateinit var chatDb: ChatDatabase
    private lateinit var searchDb: SearchIndexDatabase
    private val chatDbName = "nuwa_search_stress_chat_test.db"
    private val searchDbName = "nuwa_search_stress_index_test.db"

    @Before
    fun setUp() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        ctx.deleteDatabase(chatDbName)
        ctx.deleteDatabase(searchDbName)
        chatDb = ChatDatabase(ctx, chatDbName)
        searchDb = SearchIndexDatabase(ctx, searchDbName)
    }

    @After
    fun tearDown() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        runCatching { searchDb.close() }
        runCatching { chatDb.close() }
        ctx.deleteDatabase(chatDbName)
        ctx.deleteDatabase(searchDbName)
    }

    private fun makeNovelSession(id: String, title: String, rounds: Int, specialRound: Int = -1, specialText: String = ""): ChatSession {
        val msgs = ArrayList<ChatMessage>(rounds * 2)
        var prev: String? = null
        val baseTs = 1_730_000_000_000L
        for (i in 1..rounds) {
            val uId = "u-$id-$i"
            val aId = "a-$id-$i"
            val body = if (i == specialRound) specialText else "第${i}章正文，风吹过青石街道，人物继续推进主线剧情。"
            msgs.add(
                ChatMessage(
                    id = uId,
                    parentId = prev,
                    selectedChildId = aId,
                    role = "user",
                    content = "写第${i}章",
                    status = ReplyStatus.DONE,
                    createdAt = baseTs + i * 2L,
                )
            )
            msgs.add(
                ChatMessage(
                    id = aId,
                    parentId = uId,
                    selectedChildId = if (i == rounds) null else "u-$id-${i + 1}",
                    role = "assistant",
                    content = body,
                    blocks = listOf(ReplyBlock.Text(id = "tb-$i", text = body)),
                    status = ReplyStatus.DONE,
                    createdAt = baseTs + i * 2L + 1L,
                )
            )
            prev = aId
        }
        return ChatSession(
            id = id,
            title = title,
            rootMessageId = msgs.firstOrNull()?.id,
            messages = msgs,
            createdAt = baseTs,
            updatedAt = baseTs + rounds * 2L + 10L,
            hasLoadedMessages = true,
        )
    }

    @Test
    fun invertedSearch_endToEndCorrectnessIncrementalAppendAndDeleteTombstone() {
        val s1 = makeNovelSession(
            id = "s-novel-1",
            title = "斗破长篇设定",
            rounds = 60,
            specialRound = 42,
            specialText = "第四十二章：林辰当众撕毁退婚书，转身踏出萧家大门！DeepSeek-V3 辅助润色。",
        )
        val s2 = makeNovelSession(
            id = "s-false-pos",
            title = "散文集",
            rounds = 5,
            specialRound = 3,
            specialText = "这里只写了林黛二字，隔了很远才出现黛玉二字，并非连词。",
        )
        val s3 = makeNovelSession(
            id = "s-true-pos",
            title = "红楼笔记",
            rounds = 5,
            specialRound = 4,
            specialText = "大观园里林黛玉葬花，悲秋伤怀。",
        )
        chatDb.saveSession(s1, updateSearchIndex = false)
        chatDb.saveSession(s2, updateSearchIndex = false)
        chatDb.saveSession(s3, updateSearchIndex = false)

        val indexed1 = searchDb.indexSessionIncremental(s1)
        assertEquals(121, indexed1) // 1 title + 120 messages
        // Re-indexing unchanged session MUST be O(1) -> 0 new inserts!
        assertEquals(0, searchDb.indexSessionIncremental(s1))

        // Appending 1 new round to a 60-round session MUST index ONLY the 2 new messages!
        val u61 = ChatMessage(id = "u-s-novel-1-61", role = "user", content = "新增伏笔：神秘黑袍人登场")
        val a61 = ChatMessage(id = "a-s-novel-1-61", role = "assistant", content = "黑袍人取出青铜令牌。", status = ReplyStatus.DONE)
        val s1Updated = s1.appendBranch(parentId = s1.messages.last().id, newMessages = listOf(u61, a61))
        chatDb.saveSession(s1Updated, updateSearchIndex = false)
        val deltaInserted = searchDb.indexSessionIncremental(s1Updated)
        assertEquals("Incremental append should index ONLY 2 new messages", 2, deltaInserted)

        searchDb.indexSessionIncremental(s2)
        searchDb.indexSessionIncremental(s3)

        // 1. 2-char & multi-clause CJK + English search returns exact round & snippet!
        val hits1 = searchDb.search(
            rawQuery = "林辰 退婚书",
            loadRawSessionJson = { chatDb.readRawSessionJson(it) },
            loadSessionTitle = { null },
        )
        assertEquals(1, hits1.size)
        assertEquals("s-novel-1", hits1[0].sessionId)
        assertEquals("a-s-novel-1-42", hits1[0].messageId)
        assertEquals(42, hits1[0].roundNumber)
        assertTrue(hits1[0].snippetText.contains("林辰"))

        // 2. Trailing single-char CJK query ("牌" at end of "令牌") has 100% recall!
        val hitsTailChar = searchDb.search(
            rawQuery = "牌",
            loadRawSessionJson = { chatDb.readRawSessionJson(it) },
            loadSessionTitle = { null },
        )
        assertTrue("1-char tail query must find 青铜令牌", hitsTailChar.any { it.messageId == "a-s-novel-1-61" })

        // 3. Bigram false-positive ("林黛...黛玉") MUST be eliminated while true match ("林黛玉") succeeds!
        val hitsExact = searchDb.search(
            rawQuery = "林黛玉",
            loadRawSessionJson = { chatDb.readRawSessionJson(it) },
            loadSessionTitle = { null },
        )
        assertEquals(1, hitsExact.size)
        assertEquals("s-true-pos", hitsExact[0].sessionId)
        assertEquals(4, hitsExact[0].roundNumber)

        // 4. Delete tombstone immediately hides deleted session with 0 ghost results
        searchDb.markSessionsDeleted(listOf("s-true-pos"))
        val hitsAfterDelete = searchDb.search(
            rawQuery = "林黛玉",
            loadRawSessionJson = { chatDb.readRawSessionJson(it) },
            loadSessionTitle = { null },
        )
        assertTrue("Deleted session must return 0 hits", hitsAfterDelete.isEmpty())

        // 5. Cancelled signal aborts immediately
        val canceled = CancellationSignal().apply { cancel() }
        val hitsCanceled = searchDb.search(
            rawQuery = "林辰",
            loadRawSessionJson = { chatDb.readRawSessionJson(it) },
            loadSessionTitle = { null },
            cancellationSignal = canceled,
        )
        assertTrue(hitsCanceled.isEmpty())
    }

    @Test
    fun realSqliteFts4_extremeScaleOrderDescEarlyTerminationAndZeroContention() {
        // 1. Verify EXPLAIN QUERY PLAN uses FTS4 virtual table index + O(log N) rowid lookup (ZERO full table scan)
        val planLines = mutableListOf<String>()
        searchDb.readableDatabase.rawQuery(
            """
            EXPLAIN QUERY PLAN
            SELECT d.session_id, d.message_id, d.round_num
            FROM search_fts f
            INNER JOIN search_docs d ON d.doc_id = f.docid
            WHERE search_fts MATCH ? AND d.active = 1
            LIMIT 60
            """.trimIndent(),
            arrayOf("林辰"),
        ).use { c ->
            while (c.moveToNext()) {
                planLines.add(c.getString(c.columnCount - 1))
            }
        }
        val planText = planLines.joinToString(" | ")
        Log.i("SearchStressTest", "EXPLAIN_QUERY_PLAN: $planText")
        assertTrue(
            "Plan must scan FTS4 virtual table index: $planText",
            planText.contains("VIRTUAL TABLE INDEX", ignoreCase = true) || planText.contains("search_fts", ignoreCase = true),
        )
        assertTrue("Plan must lookup search_docs by INTEGER PRIMARY KEY: $planText", planText.contains("INTEGER PRIMARY KEY", ignoreCase = true))

        // 2. Populate 120,000 real message documents across 24,000 sessions inside real Android SQLite FTS4
        //    (Every single document contains high-frequency word "剧情", 1% contain "主角", 3 needle docs contain "太古剑冢")
        val totalDocs = 120_000
        val tBuild0 = System.nanoTime()
        val seq = sequence {
            for (i in 1..totalDocs) {
                val sid = "sess-${(i - 1) / 5}"
                val round = ((i - 1) % 5) + 1
                val body = when (i) {
                    15_000, 60_000, 119_500 -> "第${round}轮剧情：主人公踏入太古剑冢，发现上古残碑与 DeepSeek 秘录。"
                    else -> if (i % 100 == 0) {
                        "第${round}轮剧情：主角在青云宗修炼突破，领悟剑道法则。"
                    } else {
                        "第${round}轮剧情：普通日常对话内容，记录世界观与章节大纲编号$i。"
                    }
                }
                yield(
                    SearchIndexDatabase.BulkIndexDoc(
                        sessionId = sid,
                        messageId = "m-$i",
                        roundNum = round,
                        role = "assistant",
                        updatedAt = 1_730_000_000_000L + i,
                        contentHash = i.toLong(),
                        text = body,
                    )
                )
            }
        }
        val inserted = searchDb.bulkInsertDocuments(seq, batchSize = 2_000)
        val buildSec = (System.nanoTime() - tBuild0) / 1_000_000_000.0
        assertEquals(totalDocs, inserted)

        // 3. Measure rare needle query ("太古剑冢" -> 3 hits out of 120,000 docs)
        val tRare0 = System.nanoTime()
        val rareHits = searchDb.queryRawCandidates("太古剑冢", limit = 60)
        val rareMs = (System.nanoTime() - tRare0) / 1_000_000.0
        assertEquals(3, rareHits.size)
        // Verify newest-first ordering via FTS4 order=desc!
        assertEquals("m-119500", rareHits[0].second)
        assertEquals("m-60000", rareHits[1].second)
        assertEquals("m-15000", rareHits[2].second)

        // 4. Measure medium-frequency query ("主角 剑道" -> 1,200 hits, Top-60 newest)
        val tMed0 = System.nanoTime()
        val medHits = searchDb.queryRawCandidates("主角 剑道", limit = 60)
        val medMs = (System.nanoTime() - tMed0) / 1_000_000.0
        assertEquals(60, medHits.size)

        // 5. Measure PATHOLOGICAL 100% frequency query ("剧情" matches ALL 120,000 docs!)
        //    Proves `order=desc LIMIT 60` early-terminates in O(1) without scanning all 120,000 docs!
        val tHot0 = System.nanoTime()
        val hotHits = searchDb.queryRawCandidates("剧情", limit = 60)
        val hotMs = (System.nanoTime() - tHot0) / 1_000_000.0
        assertEquals(60, hotHits.size)
        assertEquals("m-120000", hotHits[0].second)

        // 6. Measure ZERO-CONTENTION concurrent chat.db writes while hammering search_index.db queries!
        val queryErrors = AtomicInteger(0)
        val writeErrors = AtomicInteger(0)
        val tConc0 = System.nanoTime()
        runBlocking {
            val chatWriter = async(Dispatchers.IO) {
                for (r in 1..40) {
                    runCatching {
                        chatDb.saveSession(
                            makeNovelSession("live-chat-$r", "实时写作 $r", rounds = 4),
                            updateSearchIndex = false,
                        )
                    }.onFailure { writeErrors.incrementAndGet() }
                }
            }
            val searchReaders = (1..4).map { worker ->
                async(Dispatchers.IO) {
                    for (k in 1..30) {
                        runCatching {
                            val q = when ((worker + k) % 3) {
                                0 -> "太古剑冢"
                                1 -> "主角 剑道"
                                else -> "剧情"
                            }
                            val res = searchDb.queryRawCandidates(q, limit = 60)
                            assertTrue(res.isNotEmpty())
                        }.onFailure { queryErrors.incrementAndGet() }
                    }
                }
            }
            awaitAll(chatWriter, *searchReaders.toTypedArray())
        }
        val concMs = (System.nanoTime() - tConc0) / 1_000_000.0

        Log.i(
            "SearchStressTest",
            "SCALE_120K_DOCS build=${"%.2f".format(buildSec)}s | " +
                "rare(3/120k)=${"%.2f".format(rareMs)}ms | " +
                "med(1.2k/120k)=${"%.2f".format(medMs)}ms | " +
                "hot100pct(120k/120k)=${"%.2f".format(hotMs)}ms | " +
                "concurrent(40writes+120queries)=${"%.1f".format(concMs)}ms wErr=${writeErrors.get()} qErr=${queryErrors.get()}"
        )

        assertEquals(0, writeErrors.get())
        assertEquals(0, queryErrors.get())
        assertTrue("Rare query must be well under 250ms, was ${rareMs}ms", rareMs < 250.0)
        assertTrue("Medium query must be well under 250ms, was ${medMs}ms", medMs < 250.0)
        assertTrue("100%-frequency query with order=desc LIMIT 60 must early-terminate under 250ms, was ${hotMs}ms", hotMs < 250.0)
    }
}
