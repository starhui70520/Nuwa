package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import kotlinx.coroutines.CoroutineDispatcher
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID
import kotlin.coroutines.CoroutineContext

@RunWith(AndroidJUnit4::class)
class HistoryCleanupPagingDeviceTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val prefix = UUID.randomUUID().toString()
    private val chat = ChatDatabase(context, "$prefix-chat")
    private val studio = KnowledgeDatabase(context, "$prefix-studio")
    private val index = SearchIndexDatabase(context, "$prefix-search")
    private val files = AttachmentStore(context)
    private val ids = (0..CLEANUP_PAGE_SIZE).map { "private-" + it.toString().padStart(5, '0') }

    @After fun close() {
        chat.close()
        studio.close()
        index.close()
        for (suffix in listOf("chat", "studio", "search")) context.deleteDatabase("$prefix-$suffix")
    }

    private fun sample(id: String) = ChatSession(
        id = id, title = id, messages = listOf(ChatMessage(role = "user", content = id)),
    ).normalizedTree()

    private fun seed() {
        chat.saveSessionsBatch((ids + listOf("project", "other")).map(::sample), updateLegacySearchIndex = false)
        studio.writeTransaction {
            upsertCharacter(CharacterCard(id = "a", name = "A", persona = "card"))
            for (id in ids + "orphan") saveSessionBinding(SessionCreationBinding(
                id, SessionRoleMode.CHARACTER_CHAT, characterId = "a",
                groupId = if (id == ids.first()) "g" else null,
            ))
            saveSessionBinding(SessionCreationBinding("project", SessionRoleMode.CREATION_SESSION,
                groupId = "g", characterId = "a"))
            saveSessionBinding(SessionCreationBinding("other", SessionRoleMode.CHARACTER_CHAT, characterId = "b"))
            upsertCharacterCall(CharacterInvocationRecord(
                sessionId = "calls-only", assistantMessageId = "reply", characterId = "a", characterName = "A",
            ))
        }
    }

    @Test fun rollbackInSecondPageKeepsEveryBodyAndOnlyReportsWatchedDeletionsAfterCommit() {
        seed()
        val watched = setOf(ids.first(), ids.last(), "other", "project", "orphan", "missing")
        fun delete() = chat.deleteCharacterHistory(studio, "a", setOf("unsaved", ids.first()), watched)
        chat.writableDatabase.execSQL("CREATE TRIGGER fail_tail BEFORE DELETE ON sessions WHEN old.id='${ids.last()}' " +
            "BEGIN SELECT RAISE(ABORT, 'tail'); END")
        assertTrue(runCatching { delete() }.isFailure)
        assertEquals(ids.size + 2, chat.prepareCatalog())
        assertEquals(ids.first(), chat.loadSession(ids.first())?.id)
        assertNull(HistoryCleanup.pending(chat))
        chat.writableDatabase.execSQL("DROP TRIGGER fail_tail")
        val result = delete()
        assertEquals(ids.size, result.deletedCount)
        assertEquals(setOf(ids.first(), ids.last(), "unsaved"), result.affectedIds)
        assertEquals(CatalogCounts(2, 2), CatalogCounts.cached(chat.readableDatabase))
        assertTrue(HistoryCleanup.filterBindings(chat, studio.loadSessionBindings(listOf("project"))).containsKey("project"))
        HistoryCleanup.recover(chat, studio, files, index)
        assertEquals(setOf("project", "other"), studio.loadAllSessionBindings().keys)
        assertEquals(setOf("project", "other"), chat.catalog.page().rows.map { it.id }.toSet())
        assertTrue(studio.loadAllCharacters().isEmpty())
        assertFalse(studio.loadCharacterCallsForSession("calls-only").isEmpty())
    }

    @Test fun clearFencesOldCheckpointsAndAllowsANewCommitWithTheSameId() {
        val tasks = ArrayDeque<Runnable>()
        val writer = object : CoroutineDispatcher() {
            override fun dispatch(context: CoroutineContext, block: Runnable) { tasks.addLast(block) }
        }
        val written = mutableListOf<String>()
        var inFlight = emptySet<String>()
        lateinit var queue: SessionPersistenceCoordinator
        queue = SessionPersistenceCoordinator(writer, { row, _ ->
            inFlight = queue.pendingSessionIds()
            written.add(row.title)
        }, {})
        val old = sample("reuse")
        val before = queue.enqueueCommit(old)
        assertEquals(setOf(old.id), queue.pendingSessionIds())
        queue.markAllDeleted()
        assertTrue(queue.pendingSessionIds().isEmpty())
        assertFalse(queue.enqueueCheckpoint(old, before))
        val next = old.copy(title = "new")
        val after = queue.enqueueCommit(next)
        assertFalse(queue.enqueueCheckpoint(old, before))
        assertTrue(queue.enqueueCheckpoint(next, after))
        while (tasks.isNotEmpty()) tasks.removeFirst().run()
        assertEquals(listOf("new"), written)
        assertEquals(setOf(old.id), inFlight)
        assertTrue(queue.pendingSessionIds().isEmpty())
    }

    @Test fun replayRollsBackTheWholeStudioAndLeavesPostClearSessionsAndPostingsAlone() {
        seed()
        index.indexSessionIncremental(sample("other"))
        chat.clearAll(studio)
        assertEquals(0, chat.prepareCatalog())
        chat.close()
        studio.close()
        studio.writableDatabase.execSQL("CREATE TRIGGER fail_tail BEFORE DELETE ON session_creation_bindings " +
            "WHEN old.session_id='${ids.last()}' BEGIN SELECT RAISE(ABORT, 'tail'); END")
        assertTrue(runCatching { HistoryCleanup.recover(chat, studio, files, index) }.isFailure)
        assertTrue(studio.loadSessionBindings(listOf(ids.first())).isNotEmpty())
        assertTrue(studio.loadCharacterCallsForSession("calls-only").isNotEmpty())
        studio.writableDatabase.execSQL("DROP TRIGGER fail_tail")
        chat.saveSession(sample("new"), updateSearchIndex = false)
        studio.saveSessionBinding(SessionCreationBinding("new", SessionRoleMode.CREATION_SESSION, groupId = "g"))
        index.indexSessionIncremental(sample("new"))
        repeat(2) { HistoryCleanup.recover(chat, studio, files, index) }
        assertEquals(setOf("new"), studio.historySessionIds())
        assertEquals(setOf("new"), index.getIndexedSessionTimestamps().keys)
        assertEquals("new", chat.catalog.page().rows.single().id)
        assertEquals("a", studio.loadAllCharacters().single().id)
        assertNull(HistoryCleanup.pending(chat))
    }
}
