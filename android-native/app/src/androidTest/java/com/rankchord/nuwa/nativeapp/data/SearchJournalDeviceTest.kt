package com.rankchord.nuwa.nativeapp.data

import android.os.CancellationSignal
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

@RunWith(AndroidJUnit4::class)
class SearchJournalDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "history-recovery-" + UUID.randomUUID()
    private val store = ChatDatabase(context, "$name.db")
    private val index = SearchIndexDatabase(context, "$name-fts.db")
    private val journal get() = store.searchJournal
    private val writer = HistoryIndexer(store, index) { throw it }

    private fun row(id: String, body: String = "朝霞") = ChatSession(
        id = id, title = "文库$id", createdAt = 1, updatedAt = 2, rootMessageId = "question",
        messages = listOf(ChatMessage(id = "question", role = "user", content = body, createdAt = 1)),
    )

    private fun hits(query: String, db: ChatDatabase = store, fts: SearchIndexDatabase = index) =
        HistorySearch(db, fts, { null }) { throw it }.find(query, CancellationSignal(), null, emptyMap()).hits

    private fun sync() = runBlocking { writer.backfill(index.writeGeneration, { false }, {}) }

    @After
    fun close() {
        index.close()
        store.close()
        context.deleteDatabase("$name-fts.db")
        context.deleteDatabase("$name.db")
    }

    @Test
    fun aPausedPostingWriterDoesNotHoldTheHelperMonitorNeededByReaders() {
        val original = row("existing")
        index.indexSessionIncremental(original)
        val entered = CountDownLatch(1)
        val proceed = CountDownLatch(1)
        val delayed = object : AbstractList<ChatSession>() {
            override val size = 1
            override fun get(index: Int): ChatSession {
                entered.countDown()
                check(proceed.await(20, TimeUnit.SECONDS))
                return row("new", "后来")
            }
        }
        val executor = Executors.newFixedThreadPool(2)
        try {
            val writing = executor.submit<Int> { index.indexSessionsIncremental(delayed) }
            check(entered.await(5, TimeUnit.SECONDS))
            val reader = executor.submit<Long> { index.getActiveDocCount() }
            assertEquals(2L, reader.get(5, TimeUnit.SECONDS))
            proceed.countDown()
            assertEquals(2, writing.get(5, TimeUnit.SECONDS))
            assertEquals(4L, index.getActiveDocCount())
        } finally {
            proceed.countDown()
            executor.shutdown()
            check(executor.awaitTermination(10, TimeUnit.SECONDS))
        }
    }

    @Test
    fun oldWorkerAndLateAcknowledgementCannotEraseNewerSameClockEdit() {
        sync()
        val first = checkNotNull(store.commitSession(row("a"), null))
        val old = checkNotNull(first.ticket)
        val last = checkNotNull(store.commitSession(row("a", "寒星"), null))
        val latest = checkNotNull(last.ticket)
        assertTrue(latest > old)
        journal.acknowledge(listOf(old))
        assertEquals(mapOf("a" to latest), journal.page(0))
        assertEquals(0, writer.indexCommitted(listOf(first.session), mapOf("a" to old), index.writeGeneration))
        assertEquals(0L, index.getActiveDocCount())
        sync()
        assertEquals(setOf("a"), hits("寒星").keys)
        assertTrue(hits("朝霞").isEmpty())
        assertTrue(journal.page(0).isEmpty())
    }

    @Test
    fun processDeathAfterImportNeedsNoSecondInvalidationEvenWhenTimestampsTie() {
        store.saveSession(row("b"), false)
        sync()
        val uid = journal.identity
        store.saveSessionsBatch(listOf(row("b", "古船").copy(title = "长街")), false)
        assertEquals(setOf("b"), hits("长街").keys)
        assertTrue(hits("文库").isEmpty())
        store.close()
        index.close()
        ChatDatabase(context, "$name.db").use { db ->
            SearchIndexDatabase(context, "$name-fts.db").use { fts ->
                assertEquals(uid, db.searchJournal.identity)
                assertTrue(fts.covers(uid))
                runBlocking { HistoryIndexer(db, fts) { throw it }.backfill(fts.writeGeneration, { false }, {}) }
                assertEquals(setOf("b"), hits("古船", db, fts).keys)
                assertTrue(hits("朝霞", db, fts).isEmpty())
                assertTrue(db.searchJournal.page(0).isEmpty())
            }
        }
    }

    @Test
    fun rollbackReturnsBothTheOldPayloadAndTheOldTicket() {
        store.saveSession(row("rollback"), false)
        val before = journal.page(0)
        val db = store.writableDatabase
        db.beginTransactionNonExclusive()
        try {
            store.saveSession(row("rollback", "风铃"), false)
            store.saveSession(row("new"), false)
            assertEquals(2, journal.page(0).size)
        } finally {
            db.endTransaction()
        }
        assertEquals(before, journal.page(0))
        assertNull(store.loadSession("new"))
        sync()
        assertEquals(setOf("rollback"), hits("朝霞").keys)
        assertTrue(hits("风铃").isEmpty())
    }

    @Test
    fun failedFtsTransactionRetriesAcrossPagesWithoutBlockingHealthyRows() {
        sync()
        store.saveSessionsBatch((1..520).map { row("$it") }, false)
        index.writableDatabase.execSQL(
            "CREATE TRIGGER reject_one BEFORE INSERT ON indexed_sessions WHEN NEW.session_id='13' " +
                "BEGIN SELECT RAISE(ABORT, 'interrupt'); END",
        )
        var failures = 0
        runBlocking { HistoryIndexer(store, index) { failures++ }.backfill(index.writeGeneration, { false }, {}) }
        assertEquals(1, failures)
        assertEquals(setOf("13"), journal.page(0).keys)
        assertEquals(519L * 2, index.getActiveDocCount())
        index.writableDatabase.execSQL("DROP TRIGGER reject_one")
        sync()
        assertTrue(journal.page(0).isEmpty())
        assertEquals(520L * 2, index.getActiveDocCount())
    }

    @Test
    fun afterFtsCommitBeforeAckReplayingProducesNoDuplicatePostings() {
        val saved = checkNotNull(store.commitSession(row("repeat"), null))
        assertNotNull(saved.ticket)
        index.indexSessionIncremental(saved.session)
        assertEquals(2L, index.getActiveDocCount())
        sync()
        assertEquals(2L, index.getActiveDocCount())
        assertTrue(journal.page(0).isEmpty())
        index.clearAll()
        assertFalse(index.covers(journal.identity))
        assertEquals(setOf("repeat"), hits("文库").keys)
        sync()
        assertTrue(index.covers(journal.identity))
        assertEquals(setOf("repeat"), hits("朝霞").keys)
    }

    @Test
    fun deletingAndReusingAnIdDoesNotReuseItsTicket() {
        val old = checkNotNull(store.commitSession(row("again"), null)?.ticket)
        store.deleteSession("again")
        assertTrue(journal.page(0).isEmpty())
        val new = checkNotNull(store.commitSession(row("again", "银河"), null)?.ticket)
        assertTrue(new > old)
        journal.acknowledge(listOf(old))
        assertEquals(new, journal.page(0)["again"])
        sync()
        assertEquals(setOf("again"), hits("银河").keys)
        store.clearAll()
        assertTrue(journal.page(0).isEmpty())
        assertTrue(hits("银河").isEmpty())
    }

    @Test
    fun committedEditIsImmediatelySearchableBeforeItsPostingWriterRuns() {
        val first = row("commit", "晨雾")
        store.saveSession(first, false)
        sync()
        store.saveSession(row("commit", "旧渡口"), false)
        assertTrue(journal.hasPending())
        assertEquals(setOf("commit"), hits("旧渡口").keys)
        assertTrue(hits("晨雾").isEmpty())
        assertTrue("Reading must not acknowledge postings", journal.hasPending())
        sync()
        assertEquals(setOf("commit"), hits("旧渡口").keys)
    }

    @Test
    fun selectedBranchChangesBeforePostingsCannotExposeThePreviousBranch() {
        val parent = row("branch")
        val first = parent.copy(messages = listOf(
            parent.messages.first().copy(selectedChildId = "old"),
            ChatMessage(id = "old", parentId = "question", role = "assistant", content = "隐去的月亮"),
            ChatMessage(id = "new", parentId = "question", role = "assistant", content = "选中的太阳"),
        ))
        store.saveSession(first, false)
        sync()
        store.saveSession(first.selectVersion("new"), false)
        assertTrue(hits("隐去的月亮").isEmpty())
        assertEquals("new", hits("选中的太阳").getValue("branch").messageId)
        // The switched chat has now moved out of the direct-read window.
        store.saveSessionsBatch((0..20).map { row("more$it") }, false)
        assertTrue(hits("隐去的月亮").isEmpty())
        sync()
        assertTrue(hits("隐去的月亮").isEmpty())
    }

    @Test
    fun oversizedPayloadAndImportBacklogStayPartialUntilSearchCatchesUp() {
        val history = HistorySearch(store, index, { null }) { throw it }
        fun search(q: String) = history.find(q, CancellationSignal(), null, emptyMap())
        sync()
        store.saveSession(row("large", "海".repeat(70_000) + "港口"), false)
        assertNull(store.pendingSearchSession("large"))
        assertEquals(HistorySearchNotice.INDEX_PENDING, search("港口").notice)
        store.saveSessionsBatch((1..100).map { row("a$it", "候选") }, false)
        val first = search("候选")
        assertEquals(8, first.hits.size)
        assertEquals(HistorySearchNotice.INDEX_PENDING, first.notice)
        assertEquals(101, journal.page(0).size)
        sync()
        assertEquals(HistorySearchNotice.RESULT_LIMIT, search("候选").notice)
        val result = search("港口")
        assertNull(result.notice)
        assertEquals(setOf("large"), result.hits.keys)
    }

    @Test
    fun secondaryIndexFailureKeepsTitleFallbackExplicitlyPartial() {
        store.saveSession(row("real"), false)
        sync()
        index.writableDatabase.execSQL("DROP TABLE search_fts")
        var failures = 0
        val history = HistorySearch(store, index, { null }) { failures++ }
        val result = history.find("文库", CancellationSignal(), null, emptyMap())
        assertEquals(1, failures)
        assertEquals(HistorySearchNotice.INDEX_UNAVAILABLE, result.notice)
        assertEquals(setOf("real"), result.hits.keys)
    }

    @Test
    fun checkpointDoesNotCertifyIncompleteBodyAndRenameRetainsText() {
        val start = row("live")
        val transient = start.copy(messages = start.messages.map { it.copy(status = ReplyStatus.STREAMING) })
        val checkpoint = checkNotNull(store.commitSession(transient, null))
        assertNull(checkpoint.ticket)
        assertTrue(journal.page(0).containsKey("live"))
        store.commitSession(start, null)
        val rename = checkNotNull(store.commitSession(start.metadataOnly().copy(title = "远帆"), null))
        assertEquals("朝霞", rename.session.messages.single().content)
        writer.indexCommitted(listOf(rename.session), mapOf("live" to checkNotNull(rename.ticket)), index.writeGeneration)
        assertEquals(setOf("live"), hits("朝霞").keys)
        assertTrue(hits("远帆").getValue("live").matchedTitle)
        assertTrue(journal.page(0).isEmpty())
    }
}
