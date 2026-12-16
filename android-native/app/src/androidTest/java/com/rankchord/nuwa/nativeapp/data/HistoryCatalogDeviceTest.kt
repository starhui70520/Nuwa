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

/** Private databases. These checks deliberately damage only their own derived rows. */
@RunWith(AndroidJUnit4::class)
class HistoryCatalogDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "history-window-" + UUID.randomUUID()
    private val store = ChatDatabase(context, "$name.db")
    private val index = SearchIndexDatabase(context, "$name-fts.db")

    @After
    fun close() {
        index.close()
        store.close()
        context.deleteDatabase("$name-fts.db")
        context.deleteDatabase("$name.db")
    }

    private fun session(number: Int, text: String = "旧的回声") = ChatSession(
        id = "item-$number", title = "标题 $number",
        isPinned = number % 4 == 0,
        pinnedAt = if (number % 8 == 0) 29L else null,
        createdAt = 10L, updatedAt = 20L + number / 340,
        rootMessageId = "body",
        messages = listOf(ChatMessage(id = "body", role = "user", content = text)),
    )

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
