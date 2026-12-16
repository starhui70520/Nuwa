package com.rankchord.nuwa.nativeapp.data

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterInvocationRecord
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.CreationStudioUiState
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.HistoryImportSource
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class StudioHistoryDeviceTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext
    private val name = "links-" + UUID.randomUUID()
    private val chat = ChatDatabase(app, "$name.db")
    private val studio = KnowledgeDatabase(app, "$name-studio.db")
    private val staged = mutableMapOf<String, SessionCreationBinding>()
    private val db = StudioHistory(chat, studio, staged)
    private val groupId = "test ' project 中文"
    private val hero = "studio-hero"

    @After fun close() {
        chat.close()
        studio.close()
        app.deleteDatabase("$name.db")
        app.deleteDatabase("$name-studio.db")
        app.deleteDatabase("$name-index.db")
    }

    private fun session(n: Int) = ChatSession(
        id = "s-$n", title = "标题 $n", createdAt = 10L, updatedAt = 20L + n / 200,
        isPinned = n % 11 == 0, pinnedAt = if (n % 11 == 0) 1_000L - n else null,
        rootMessageId = "answer",
        messages = listOf(ChatMessage(id = "answer", role = "user", content = "test")),
    )

    private fun link(n: Int, group: String? = groupId) = SessionCreationBinding(
        "s-$n", if (group == null) SessionRoleMode.CHARACTER_CHAT else SessionRoleMode.CREATION_SESSION,
        groupId = group, characterId = if (group == null) hero else null, createdAt = 10000L - n,
    )

    @Test fun denseAndSparseProjectsAreIndependentFromOrdinaryPagesAndKeepBothWals() {
        val sessions = (1..2167).map(::session)
        chat.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        studio.writeTransaction {
            for (n in 1..1328) saveSessionBinding(when {
                n <= 1100 -> link(n)
                n <= 1200 -> link(n, "sparse")
                else -> link(n, null)
            })
            saveSessionBinding(link(9000, null))
        }
        val sort = compareByDescending<ChatSession> { it.updatedAt }.thenByDescending { it.id }
        val roleExpected = sessions.subList(1200, 1328).sortedWith(sort).first()
        assertEquals(roleExpected.id, db.dedicated(hero).page.rows.single().id)
        assertTrue(db.dedicated("other").page.rows.isEmpty())
        for ((id, expected) in listOf(groupId to sessions.take(1100), "sparse" to sessions.subList(1100, 1200))) {
            val all = mutableListOf<String>()
            var loaded = db.project(id, size = 37)
            while (true) {
                val page = loaded.page
                assertTrue(page.rows.size <= 37)
                assertEquals(page.rows.map { it.id }.toSet(), loaded.bindings.keys)
                assertTrue(loaded.bindings.values.all { it.groupId == id })
                all.addAll(page.rows.map { it.id })
                if (!page.hasOlder) break
                loaded = db.project(id, page.rows.last(), CatalogDirection.OLDER, size = 37)
                val previous = db.project(id, loaded.page.rows.first(), CatalogDirection.NEWER, size = 37)
                assertEquals(page.rows, previous.page.rows)
            }
            assertEquals(expected.sortedWith(sort).map { it.id }, all)
        }
        val all = mutableListOf<String>()
        var page = db.ordinary()
        while (true) {
            all.addAll(page.rows.map { it.id })
            if (!page.hasOlder) break
            val next = db.ordinary(page.rows.last(), CatalogDirection.OLDER)
            assertEquals(page.rows, db.ordinary(next.rows.first(), CatalogDirection.NEWER).rows)
            page = next
        }
        assertEquals(sessions.drop(1328).map { it.id }.toSet(), all.toSet())
        assertEquals(sessions.size - 1328, all.size)
        assertTrue(studio.writableDatabase.isWriteAheadLoggingEnabled)
        assertTrue(chat.writableDatabase.isWriteAheadLoggingEnabled)
        assertEquals(sessions.size, chat.catalog.count())
        assertEquals(1328, db.links(sessions.map { it.id }).size)
    }

    @Test fun primaryBindingBeatsSecondaryUntilDeliveryAndCleanupImmediatelyHidesStaleLinks() {
        val session = session(1)
        studio.saveSessionBinding(link(1, "old"))
        val binding = link(1)
        chat.saveSession(session, binding = binding)
        assertTrue(db.ordinary().rows.isEmpty())
        assertTrue(db.project("old").page.rows.isEmpty())
        assertEquals(binding, db.project(groupId).bindings[session.id])
        SessionBindingJournal.recover(chat, studio)
        assertEquals(binding, db.project(groupId).bindings[session.id])
        chat.deleteSession(session.id)
        assertTrue(db.project(groupId).page.rows.isEmpty())
        assertTrue(db.links(setOf(session.id)).isEmpty())
        chat.saveSession(session)
        assertEquals(session.id, db.ordinary().rows.single().id)
        assertTrue(db.project(groupId).page.rows.isEmpty())
        staged["s-2"] = link(2, null)
        assertEquals(staged, db.links(setOf("s-2")))
    }

    @Test fun importPreviewSkipsEntireBoundPagesAndFindsFocusInAFoldedProject() {
        val sessions = (1..900).map { n ->
            session(n).copy(isPinned = false, pinnedAt = null, updatedAt = n.toLong())
        }
        chat.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        studio.writeTransaction { for (n in 320..900) saveSessionBinding(link(n)) }
        val focus = sessions.last()
        val followUp = ChatMessage(id = "next", parentId = "answer", role = "assistant", content = "next")
        val source = HistoryImportSource.of(listOf(
            session(0).copy(isPinned = false, pinnedAt = null, updatedAt = 0),
            focus.copy(messages = focus.messages + followUp),
        ))
        val preview = HistoryImportWriter(chat, studio).write(source, null, emptySet(), {}) { imported ->
            val id = checkNotNull(imported.outcome.focusSessionId)
            assertEquals(focus.id, id)
            assertEquals(focus.id, imported.summaries[id]?.id)
            assertEquals(groupId, db.links(listOf(id))[id]?.groupId)
            db.importPreview {}
        }
        assertEquals((319 downTo 64).map { "s-$it" }, preview.rows.map { it.id })
        assertTrue(preview.hasOlder && !preview.hasNewer)
        assertEquals(preview, db.ordinary())
        assertEquals(64, db.ordinary(preview.rows.last(), CatalogDirection.OLDER).rows.size)
    }

    @Test fun orphanedOwnershipIsHiddenOnlyAfterCommitAndCleanedAfterRestart() {
        val lost = session(1)
        val independent = session(2)
        val existing = session(3)
        studio.saveSessionBinding(link(1, null))
        studio.saveSessionBinding(link(3))
        chat.saveSession(existing)
        studio.upsertCharacterCall(CharacterInvocationRecord(sessionId = independent.id, assistantMessageId = "m",
            characterId = hero, characterName = "old"))
        val incoming = listOf(lost, independent, existing)
        fun merge(fail: Boolean) {
            HistoryImportWriter(chat, studio).write(HistoryImportSource.of(incoming), null, emptySet(), {}) {
                assertEquals(setOf(existing.id), db.links(incoming.map { r -> r.id }).keys)
                assertEquals(setOf(lost.id, independent.id), db.importPreview {}.rows.map { r -> r.id }.toSet())
                check(!fail)
            }
        }
        assertTrue(runCatching { merge(true) }.isFailure)
        assertEquals(1, chat.catalog.count())
        assertTrue(HistoryCleanup.pending(chat)?.sessions.orEmpty().isEmpty())
        assertEquals(link(1, null), studio.loadAllSessionBindings()[lost.id])
        merge(false)
        assertEquals(setOf(lost.id, independent.id), HistoryCleanup.pending(chat)?.sessions.orEmpty())
        assertTrue(db.dedicated(hero).page.rows.isEmpty())
        assertEquals(setOf(lost.id, independent.id), db.ordinary().rows.map { it.id }.toSet())
        studio.writableDatabase.execSQL("CREATE TRIGGER fail BEFORE DELETE ON session_creation_bindings " +
            "BEGIN SELECT RAISE(ABORT, 'test'); END")
        fun recover() = SearchIndexDatabase(app, "$name-index.db").use { index ->
            HistoryCleanup.recover(chat, studio, AttachmentStore(app), index)
        }
        assertTrue(runCatching { recover() }.isFailure)
        assertTrue(db.links(listOf(lost.id)).isEmpty())
        assertTrue(studio.loadCharacterCallsForSession(independent.id).isNotEmpty())
        studio.writableDatabase.execSQL("DROP TRIGGER fail")
        chat.close()
        studio.close()
        repeat(2) { recover() }
        assertTrue(studio.loadCharacterCallsForSession(independent.id).isEmpty())
        assertTrue(HistoryCleanup.pending(chat)?.sessions.orEmpty().isEmpty())
        assertEquals(mapOf(existing.id to link(3)), studio.loadAllSessionBindings())
        assertTrue(studio.characterChatIds(hero).isEmpty())
        assertEquals(3, chat.catalog.count())
        assertEquals(lost.id, chat.loadSession(lost.id)?.id)
    }

    @Test fun globalCompactionChecksOffPageCharactersAndRollsBackIfExclusionsFail() {
        val sessions = (1..542).map { session(it).copy(autoCompact = true) }
        chat.saveSessionsBatch(sessions, updateLegacySearchIndex = false)
        val keep = listOf(1, 209, 530)
        studio.writeTransaction {
            keep.forEach { saveSessionBinding(link(it, null)) }
            saveSessionBinding(link(105))
        }
        var pages = 0
        fun change(fail: Boolean) = chat.disableAllCompactions(true) { ids ->
            check(!fail || ++pages != 2)
            db.links(ids).filterValues { it.mode == SessionRoleMode.CHARACTER_CHAT }.keys
        }
        assertTrue(runCatching { change(true) }.isFailure)
        assertTrue(chat.catalog.find(sessions.map { it.id }).all { it.autoCompact == true })
        assertEquals(539, change(false))
        assertEquals(0, change(false))
        for (n in keep + listOf(105, 511, 542)) assertEquals(n in keep, chat.loadSession("s-$n")?.autoCompact)
    }

    @Test fun deletingTheLastAllowedCardCannotExposeUnrelatedCardsEvenWhileCleanupIsPending() {
        val old = CharacterCard(id = hero, name = "A", persona = "old")
        val other = CharacterCard(id = "other", name = "B", persona = "unrelated")
        studio.upsertCharacter(old)
        studio.upsertCharacter(other)
        studio.upsertCreationGroup(CreationGroup(groupId, "only A", characterIds = listOf(hero)))
        fun verifyRestricted() {
            val directory = studio.readStudioDirectory(chat)
            val state = CreationStudioUiState(characters = directory.characters)
            assertEquals(listOf(other.id), state.characters.map { it.id })
            assertTrue(state.castFor(directory.groups.single()).isEmpty())
            assertEquals(listOf(other.id), state.castFor(CreationGroup(name = "open")).map { it.id })
        }
        chat.deleteSessions(emptySet(), characterId = hero)
        verifyRestricted()
        studio.deleteCharacter(hero)
        chat.writableDatabase.delete(HistoryCleanup.TABLE, null, null)
        studio.close()
        verifyRestricted()
    }
}
