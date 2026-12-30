package com.rankchord.nuwa.nativeapp.data

import android.os.CancellationSignal
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.service.ReplyEdits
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

/**
 * 搜索变更日志（[SearchJournal]）、后台索引器（[HistoryIndexer]）与混合实时检索（[HistorySearch]）真机测试。
 *
 * - **模块职责**：验证主库 `SearchJournal` 单调序列票据与独立 `SearchIndexDatabase` 异步同步之间在读写锁无阻塞、同时间戳快速连改、导入后杀进程、主库回滚、单行 FTS 触发器失败跨页隔离、未确认重放幂等、ID 删除复用、未建索引前实时直读合并、分支切换防旧分支泄露、超大消息/百行积压部分搜索提示（`INDEX_PENDING` / `RESULT_LIMIT` / `INDEX_UNAVAILABLE`）以及流式检查点与元数据改名下的强一致性。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；每个测试拥有独立 UUID 命名的 [ChatDatabase] 与 [SearchIndexDatabase]，通过 [HistoryIndexer] 与 [HistorySearch] 覆盖从提交票据生成到最终检索命中的完整闭环。
 * - **核心约束**：
 *   1. 慢速索引写入在遍历输入列表期间不得持有阻塞 FTS 读线程的 Helper 监视器锁；搜索读取直读待索引会话时严禁擅自确认（acknowledge）票据。
 *   2. 流式未完结（`ReplyStatus.STREAMING`）检查点不得签发完结票据；单调递增票据必须阻止旧异步 worker 或迟到 `acknowledge` 抹除同会话的新编辑。
 */
@RunWith(AndroidJUnit4::class)
class SearchJournalDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "history-recovery-" + UUID.randomUUID()
    private val store = ChatDatabase(context, "$name.db")
    private val index = SearchIndexDatabase(context, "$name-fts.db")
    private val journal get() = store.searchJournal
    private val writer = HistoryIndexer(store, index) { throw it }

    /** 构造带固定时间戳与单条用户提问的基准测试会话。 */
    private fun row(id: String, body: String = "朝霞") = ChatSession(
        id = id, title = "文库$id", createdAt = 1, updatedAt = 2, rootMessageId = "question",
        messages = listOf(ChatMessage(id = "question", role = "user", content = body, createdAt = 1)),
    )

    /** 调用 [HistorySearch.find] 执行真实混合检索并返回按会话 ID 聚合的命中映射。 */
    private fun hits(query: String, db: ChatDatabase = store, fts: SearchIndexDatabase = index) =
        HistorySearch(db, fts, { null }) { throw it }.find(query, CancellationSignal(), null, emptyMap()).hits

    /** 同步执行一轮完整的后台 [HistoryIndexer.backfill] 将待处理票据刷入 FTS 索引库。 */
    private fun sync() = runBlocking { writer.backfill(index.writeGeneration, { false }, {}) }

    @Test
    fun editedReplySurvivesReopenAndOnlyCurrentBodyMatchesBeforeAndAfterReindex() {
        val source = ChatSession(id = "correction", title = "书馆").appendBranch(null, listOf(
            ChatMessage(id = "q", role = "user", content = "在哪里汇合？"),
            ChatMessage(id = "a", role = "assistant", content = "在朱雀门碰面。", reasoning = "先经过杏花巷。"),
        ))
        store.saveSession(source, false)
        sync()
        assertEquals(setOf(source.id), hits("朱雀门").keys)
        assertEquals(setOf(source.id), hits("杏花巷").keys)
        val draft = ReplyEdits.begin(source, source.visibleMessages().last())
        store.saveSession(ReplyEdits.apply(source, draft, "在白石桥碰面。"), false)
        store.close()
        index.close()
        ChatDatabase(context, "$name.db").use { db ->
            SearchIndexDatabase(context, "$name-fts.db").use { fts ->
                val reopened = requireNotNull(db.loadSession(source.id))
                val saved = reopened.visibleMessages().last()
                assertEquals("在朱雀门碰面。", saved.replyEdit?.original)
                fun verify(corrected: Boolean) {
                    assertEquals(corrected, source.id in hits("白石桥", db, fts))
                    assertEquals(!corrected, source.id in hits("朱雀门", db, fts))
                    assertEquals(!corrected, source.id in hits("杏花巷", db, fts))
                }
                fun reindex() = runBlocking { HistoryIndexer(db, fts) { throw it }.backfill(fts.writeGeneration, { false }, {}) }
                verify(true)
                reindex()
                verify(true)
                db.saveSession(ReplyEdits.apply(reopened, ReplyEdits.begin(reopened, saved), null), false)
                verify(false)
                reindex()
                verify(false)
            }
        }
    }

    /** 关闭并物理清理测试专属的主库与 FTS 索引库。 */
    @After
    fun close() {
        index.close()
        store.close()
        context.deleteDatabase("$name-fts.db")
        context.deleteDatabase("$name.db")
    }

    /** 验证增量索引写入器在拉取延迟列表元素阻塞期间不会霸占 SQLiteOpenHelper 同步锁，并发读线程仍可无阻塞查询文档计数。 */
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

    /** 验证同一时间戳内连续两次提交同一会话时，旧票据的迟到确认与旧 worker 的 `indexCommitted` 均不会擦除最新票据或覆盖最新正文词条。 */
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

    /** 验证同时间戳批量导入覆盖旧会话后即使立即关闭双库模拟进程死亡，重启后的 `backfill` 仅凭持久化票据即可自动替换旧倒排词条而无需二次失效通知。 */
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

    /** 验证主库非独占事务回滚时，`sessions` 旧正文与 `SearchJournal` 旧票据同步回退，不会向 FTS 泄露未提交内容。 */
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

    /** 验证 520 条待回填记录中某单条（`session_id='13'`）在 FTS 库触发异常时，其余 519 条跨页健康会话照常完成索引，仅失败行保留票据待下次重试修复。 */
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

    /** 验证 FTS 索引已写入但主库票据尚未确认、甚至 FTS 库被清空重建（`covers == false`）时，重放回填既不产生重复文档又能完整恢复全量覆盖标记。 */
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

    /** 验证删除会话再以相同 ID 新建会话时分配严格更大的新票据，对旧票据的迟到确认不会误销新会话的待索引状态。 */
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

    /** 验证会话编辑刚在主库提交、后台 FTS 写入器尚未运行前，[HistorySearch] 已能通过待处理日志实时检索到新正文并屏蔽旧正文，且查询动作本身不消费票据。 */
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

    /** 验证切换消息分支后，无论该会话处于实时直读窗口内还是被后续批量写入挤出直读窗口，未选中的旧分支文本在后台索引完成前后均不会泄露为搜索命中。 */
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

    /** 验证超出实时直读尺寸上限的巨型会话与大批量未索引积压在后台追平前明确返回 `INDEX_PENDING`，追平后准确切换为完整命中或 `RESULT_LIMIT` 提示。 */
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

    /** 验证当二级 FTS 表损坏缺失时，搜索自动降级至目录标题匹配并显式标记 `HistorySearchNotice.INDEX_UNAVAILABLE` 且触发异常上报回调。 */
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

    /** 验证 `STREAMING` 流式检查点提交不返回完结票据（保留日志待正式提交），且后续 `metadataOnly` 改名提交能连同原正文一并完整送入索引器。 */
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
