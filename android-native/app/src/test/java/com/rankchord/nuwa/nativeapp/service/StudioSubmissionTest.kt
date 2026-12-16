package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.viewmodel.commitStudioEdit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class StudioSubmissionTest {
    @Test fun doubleTapAndStaleAcknowledgementsNeverReopenOrAdvanceTheNextSave() {
        val states = mutableListOf<Boolean>()
        val submissions = StudioSubmission { states.add(it) }
        val replies = mutableListOf<(Boolean) -> Unit>()
        var navigations = 0
        fun save() = submissions.submit({ replies.add(it) }) { navigations++ }
        save()
        save()
        assertEquals(1, replies.size)
        replies.first()(false)
        assertEquals(0, navigations)
        save()
        replies.first()(true)
        assertEquals(listOf(true, false, true), states)
        replies.last()(true)
        replies.last()(true)
        assertEquals(1, navigations)
        assertEquals(listOf(true, false, true, false), states)
    }

    @Test fun detachedEditorCannotDismissItsReplacementButStillSettlesItsPortrait() {
        for (saved in listOf(true, false)) {
            val released = mutableListOf<String>()
            val portraits = DraftPortraits { released.addAll(it) }
            portraits.track("chosen")
            portraits.track("unused")
            val scope = StudioSubmission {}
            lateinit var result: (Boolean) -> Unit
            scope.submit({ result = it }, portraits.holdForCommit("chosen")) { fail() }
            scope.close()
            portraits.close()
            assertEquals(listOf("unused"), released)
            result(saved)
            assertEquals(if (saved) listOf("unused") else listOf("unused", "chosen"), released)
            scope.submit({ fail("detached") })
        }
    }

    @Test fun failedSaveKeepsTheDraftForRetryAndNeverRetiresAnExistingPortrait() {
        val files = DraftPortraits { fail("wrongly purged $it") }
        files.holdForCommit("in-database")(false)
        files.track("draft")
        files.holdForCommit("draft")(false)
        files.holdForCommit("draft")(true)
        files.close()
    }

    @Test fun durableWriteAndFailedRefreshDoNotInviteDuplicateInserts() = runBlocking {
        val calls = mutableListOf<String>()
        commitStudioEdit(
            transaction = { calls += "commit"; 7 },
            publish = { calls += "refresh:$it"; error("publication") },
            failed = { _, committed -> calls += "error:$committed" },
            complete = { calls += "done:$it" },
        )
        assertEquals(listOf("commit", "refresh:7", "error:true", "done:true"), calls)
    }

    @Test fun rollbackAndCancellationNeverPublishOrCloseTheDraft() = runBlocking {
        val finished = mutableListOf<Boolean>()
        var classified = 0
        for (error in listOf(IllegalStateException("full"), CancellationException("gone"))) {
            try {
                commitStudioEdit<Unit>(
                    transaction = { throw error }, publish = { fail() },
                    failed = { _, committed -> assertFalse(committed); classified++ },
                    complete = { finished.add(it) },
                )
                assertFalse(error is CancellationException)
            } catch (stop: CancellationException) {
                assertSame(error, stop)
            }
        }
        assertEquals(1, classified)
        assertEquals(listOf(false, false), finished)
    }

    @Test fun retryUsesTheSameWorldbookDraftAndDoesNotModifyItsBase() {
        val draft = WorldbookDraft("project").copy(
            title = "  title  ", keywordsRaw = " north、 east / west ", content = "  text ",
            enabled = false, allowedChars = setOf("character"),
        )
        assertTrue(draft.ready)
        assertFalse(draft.copy(content = " ").ready)
        val saved = draft.toEntry()
        assertEquals(listOf("north", "east", "west"), saved.keywords)
        assertEquals(draft.id, saved.id)
        assertEquals("  text ", draft.content)
        assertFalse(saved.enabled)
        val revision = WorldbookDraft("project", saved).copy(content = "different")
        assertEquals(saved.id, revision.toEntry().id)
        assertEquals(saved.createdAt, revision.toEntry().createdAt)
        assertEquals(saved, revision.original)
        assertEquals("text", revision.original!!.content)
        assertThrows(IllegalArgumentException::class.java) { WorldbookDraft("other", saved) }
    }

    @Test fun userTextAndExplicitClearsWinOverDelayedVisionFields() {
        val started = CardDraftFields("old", "nick", "original", "intro")
        val edited = started.copy(name = "new", greeting = "")
        val draft = ImportedCharacterDraft(
            name = "reader", aliases = listOf("a", "b"), persona = "story",
            openingGreeting = "hello", sourceKind = ImportedCharacterSourceKind.AI_VISION,
        )
        assertEquals(CardDraftFields("new", "a、b", "story", ""), edited.fillUnchanged(started, draft))
        val empty = draft.copy(name = " ", aliases = emptyList(), persona = "", openingGreeting = "")
        assertEquals(started, started.fillUnchanged(started, empty))
    }
}
