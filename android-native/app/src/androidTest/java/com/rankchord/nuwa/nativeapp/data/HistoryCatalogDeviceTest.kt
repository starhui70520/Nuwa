package com.rankchord.nuwa.nativeapp.data

import android.os.CancellationSignal
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionSummary
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

/**
 * 会话目录分页索引（[HistoryCatalog]）、计数缓存（[CatalogCounts]）与目录自愈机制真机测试。
 *
 * - **模块职责**：验证 `session_catalog` 派生表在双向游标翻页（`OLDER` / `NEWER`）、时间戳并列与置顶时间回退、旧版未置顶 `pinned_at` 索引迁移、事务回滚计数一致性、孤立/缺失目录行对账修复（`reconcileCatalog`）以及同时间戳重导入/删除代数栅栏下的正确性。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；使用私有 UUID 命名的 [ChatDatabase] 与 [SearchIndexDatabase]，联合测试 [HistoryCatalog]、[CatalogCounts]、[HistoryCleanup]、[HistorySearch] 与 [HistoryIndexer]。
 * - **核心约束**：
 *   1. 排序序关系严格为 `isPinned DESC -> (pinnedAt ?: updatedAt) DESC -> updatedAt DESC -> id DESC`，任意页大小正向遍历与反向回翻必须完全无损对称。
 *   2. 目录对账修复不得改写 `sessions.payload_json`（哪怕正文 JSON 已损坏）；已删除会话不得被离页置顶批处理或滞后的异步索引任务“复活”。
 */
@RunWith(AndroidJUnit4::class)
class HistoryCatalogDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "history-window-" + UUID.randomUUID()
    private val store = ChatDatabase(context, "$name.db")
    private val index = SearchIndexDatabase(context, "$name-fts.db")

    /** 关闭并清理当前测试私有的聊天主库与全文检索库。 */
    @After
    fun close() {
        index.close()
        store.close()
        context.deleteDatabase("$name-fts.db")
        context.deleteDatabase("$name.db")
    }

    /** 构造故意制造 `updatedAt` 批量并列及部分置顶缺省 `pinnedAt` 的合成会话夹具。 */
    private fun session(number: Int, text: String = "旧的回声") = ChatSession(
        id = "item-$number", title = "标题 $number",
        isPinned = number % 4 == 0,
        pinnedAt = if (number % 8 == 0) 29L else null,
        createdAt = 10L, updatedAt = 20L + number / 340,
        rootMessageId = "body",
        messages = listOf(ChatMessage(id = "body", role = "user", content = text)),
    )

    /** 验证 1,057 条存在大量时间戳并列与 `pinnedAt == null` 回退的会话在多种非对齐页尺寸（256 / 53 / 151）下正反向游标翻页零丢行、零重行。 */
    @Test
    fun timestampTiesPinnedFallbackAndBothDirectionsAreLossless() {
        val sessions = (1..1_057).map { session(it) }
        val order = sessions.sortedWith(
            compareByDescending<ChatSession> { it.isPinned }
                .thenByDescending { it.pinnedAt ?: it.updatedAt }
                .thenByDescending { it.updatedAt }
                .thenByDescending { it.id }
        ).map { it.id }
        store.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        assertEquals(sessions.size, store.prepareCatalog())
        for (size in listOf(256, 53, 151)) {
            val pages = mutableListOf<List<SessionSummary>>()
            var next = store.catalog.page(size = size)
            while (true) {
                assertEquals(pages.isNotEmpty(), next.hasNewer)
                assertTrue(next.rows.size in 1..size)
                pages.add(next.rows)
                if (!next.hasOlder) break
                next = store.catalog.page(next.rows.last(), CatalogDirection.OLDER, size)
            }
            assertEquals(order, pages.flatten().map { it.id })
            for (p in pages.lastIndex - 1 downTo 0) {
                next = store.catalog.page(next.rows.first(), CatalogDirection.NEWER, size)
                assertTrue(next.hasOlder)
                assertEquals(p != 0, next.hasNewer)
                assertEquals(pages[p], next.rows)
            }
        }
        assertEquals(order.toSet(), store.catalog.find(order).map { it.id }.toSet())
        assertEquals(order.sorted(), store.catalog.allById().map { it.id }.toList())
        assertEquals(order, store.loadCatalog().map { it.id })
    }

    /** 验证删去 `idx_catalog_unpinned_time` 模拟旧库升级后自动重建索引，且带历史残留 `pinned_at` 的非置顶会话严格按 `updatedAt` 归并翻页而不篡改源字段。 */
    @Test
    fun legacyUnpinnedTimestampsMergeAtBoundariesAndUpgradeWithoutChangingTheSource() {
        val sessions = (1..937).map { n ->
            session(n).copy(isPinned = false, pinnedAt = if (n % 3 == 1) 20_000L - n else null)
        }
        store.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        val expected = sessions.sortedWith(compareByDescending<ChatSession> { it.updatedAt }
            .thenByDescending { it.id })
        store.writableDatabase.execSQL("DROP INDEX IF EXISTS idx_catalog_unpinned_time")
        store.close()
        val db = store.writableDatabase
        db.rawQuery("SELECT count(*) FROM session_catalog INDEXED BY idx_catalog_unpinned_time " +
            "WHERE is_pinned = 0 AND pinned_at IS NOT NULL", null).use {
            assertTrue(it.moveToFirst())
            assertEquals(sessions.count { row -> row.pinnedAt != null }, it.getInt(0))
        }
        var page = store.catalog.page(size = 49)
        var position = 0
        while (true) {
            for (row in page.rows) {
                assertEquals(expected[position].id, row.id)
                assertEquals(expected[position++].pinnedAt, row.pinnedAt)
            }
            if (!page.hasOlder) break
            val next = store.catalog.page(page.rows.last(), CatalogDirection.OLDER, size = 49)
            assertEquals(page.rows, store.catalog.page(next.rows.first(), CatalogDirection.NEWER, size = 49).rows)
            page = next
        }
        assertEquals(expected.size, position)
    }

    /** 验证 [CatalogCounts] 缓存总数在批量写入、覆盖保存、未提交事务回滚、删除、重开数据库及 `clearAll` 全周期内与真实事务严格同步。 */
    @Test
    fun cachedTotalsMatchTheTransactionAcrossReplaceDeleteRollbackAndReopen() {
        assertEquals(0, store.prepareCatalog())
        store.saveSessionsBatch((1..50).map { session(it) }, updateLegacySearchIndex = false)
        store.saveSession(session(1, "新正文"), updateSearchIndex = false)
        assertEquals(50, store.prepareCatalog())
        val db = store.writableDatabase
        db.beginTransactionNonExclusive()
        try {
            store.saveSession(session(51), updateSearchIndex = false)
            assertEquals(51, store.catalog.count())
            // No success flag. Both rows and counters must roll back together.
        } finally {
            db.endTransaction()
        }
        assertEquals(50, store.catalog.count())
        assertEquals(1, store.deleteSessions(setOf("item-2", "missing")))
        assertEquals(CatalogCounts(49, 49), CatalogCounts.cached(db))
        assertEquals(49, store.prepareCatalog())
        ChatDatabase(context, "$name.db").use { reopened -> assertEquals(49, reopened.prepareCatalog()) }
        store.clearAll()
        assertEquals(0, store.prepareCatalog())
        store.saveSession(session(4), updateSearchIndex = false)
        assertEquals(1, store.catalog.count())
    }

    /** 验证已知工坊关联会话清单时，`clearAll` 仅将受影响的工坊会话 ID 与附件记入 [HistoryCleanup] 待清理日志并清空搜索日志。 */
    @Test
    fun clearOnlyJournalsAffectedStudioRowsWhenTheInventoryIsKnown() {
        store.saveSessionsBatch((1..1_050).map { session(it) }, updateLegacySearchIndex = false)
        val targets = setOf("item-1", "item-999", "studio-orphan")
        store.clearAll(targets, setOf("old.file"))
        val cleanup = checkNotNull(HistoryCleanup.pending(store))
        assertEquals(targets, cleanup.sessions)
        assertTrue(cleanup.resetIndex)
        assertEquals(setOf("old.file"), cleanup.attachments)
        assertEquals(0, store.prepareCatalog())
        assertTrue(store.searchJournal.page(0).isEmpty())
    }

    /** 验证当 `session_catalog` 出现数量相等的孤立错行或整表丢失、且某行 `payload_json` 已损坏时，`prepareCatalog` 与 `reconcileCatalog` 能精准修复目录而不破坏原始正文。 */
    @Test
    fun recoveryRepairsEqualCountsAndMissingPagesWithoutRewritingBodies() {
        val sessions = (1..540).map { session(it) }
        store.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        val db = store.writableDatabase
        db.execSQL("UPDATE session_catalog SET id='orphan' WHERE id='item-4'")
        assertEquals(540, store.prepareCatalog())
        assertTrue(store.reconcileCatalog())
        assertFalse(store.reconcileCatalog())
        assertEquals("item-4", store.catalog.find(setOf("item-4", "orphan")).single().id)
        db.execSQL("DELETE FROM session_catalog")
        db.execSQL("UPDATE sessions SET payload_json='invalid' WHERE id='item-5'")
        assertEquals(540, store.prepareCatalog())
        assertEquals("标题 5", store.catalog.find(listOf("item-5")).single().title)
        assertEquals("invalid", store.readRawSessionJson("item-5"))
        assertNull(store.loadSession("item-5"))
        assertEquals("旧的回声", store.loadSession("item-540")?.messages?.single()?.content)
    }

    /** 验证对跨页摘要执行元数据置顶批处理后再删除其中一条时，迟到的元数据保存（`metadataOnly`）绝不会复活已删除会话。 */
    @Test
    fun changingPinsOffPageDoesNotResurrectDeletedSessions() {
        store.saveSessionsBatch((1..754).map { session(it) }, updateLegacySearchIndex = false)
        val first = store.catalog.page()
        val second = store.catalog.page(first.rows.last(), CatalogDirection.OLDER)
        val selected = listOf(first.rows.last(), second.rows.last())
        val pinned = selected.map { it.copy(isPinned = true, pinnedAt = 100L).toMetadataSession() }
        store.saveSessionsBatch(pinned, updateLegacySearchIndex = false)
        assertEquals(selected.map { it.id }.toSet(), store.catalog.page().rows.take(2).map { it.id }.toSet())
        store.deleteSession(selected.last().id)
        store.saveSession(pinned.last(), updateSearchIndex = false)
        assertNull(store.loadSession(pinned.last().id))
        assertEquals(753, store.prepareCatalog())
        assertEquals("旧的回声", store.loadSession(pinned.first().id)?.messages?.single()?.content)
    }

    /** 验证相同时间戳下导入覆盖旧正文并调用 `invalidateSessionBodies`、或删除会话调用 `markSessionsDeleted` 后，持有旧 `writeGeneration` 的增量索引任务被代数栅栏安全拦截。 */
    @Test
    fun importReplacesSameTimestampAndDeleteInvalidatesQueuedWork() = runBlocking {
        val original = session(1)
        val replacement = session(1, "远方星辰")
        val history = HistorySearch(store, index, { null }) { throw it }
        store.saveSession(original, updateSearchIndex = false)
        index.indexSessionIncremental(original)
        val queued = index.writeGeneration
        store.saveSession(replacement, updateSearchIndex = false)
        index.invalidateSessionBodies(listOf(original.id))
        assertEquals(0, index.indexSessionIncremental(original, queued))
        HistoryIndexer(store, index) { throw it }.backfill(index.writeGeneration, { false }, {})
        assertEquals("body", history.find("远方星辰", CancellationSignal(), null, emptyMap()).hits[original.id]?.messageId)
        assertTrue(history.find("旧的回声", CancellationSignal(), null, emptyMap()).hits.isEmpty())
        val beforeDelete = index.writeGeneration
        store.deleteSession(original.id)
        index.markSessionsDeleted(setOf(original.id))
        assertEquals(0, index.indexSessionIncremental(replacement, beforeDelete))
        assertTrue(history.find("远方星辰", CancellationSignal(), null, emptyMap()).hits.isEmpty())
        assertEquals(0, store.catalog.count())
    }
}
