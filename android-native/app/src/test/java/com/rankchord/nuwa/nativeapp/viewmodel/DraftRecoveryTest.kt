package com.rankchord.nuwa.nativeapp.viewmodel

import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.network.AiFailureKind
import com.rankchord.nuwa.nativeapp.network.RequestAttachments
import org.junit.Assert.*
import org.junit.Test

class DraftRecoveryTest {
    private val original = FileAttachment(id = "picture", serverId = "old", name = "image.png",
        size = 128, isImage = true, mimeType = "image/png", localFileName = "keep.png")
    private val submitted = ComposerDraftState("带图", listOf(DraftAttachment(original.id, original)))
    private val question = ChatMessage(role = "user", content = submitted.text,
        files = listOf(original.copy(serverId = "new")))

    @Test fun onlyEmptyOriginalSessionCanRecoverWithNewFileIds() {
        val draft = DraftRecovery.recover(submitted, ComposerDraftState(), question)!!
        assertEquals(submitted.text, draft.text)
        assertEquals("new", draft.attachments.single().file.serverId)
        assertTrue(draft.attachments.single().sharedWithHistory)
        for (busy in listOf(ComposerDraftState("下一条"), submitted, ComposerDraftState(pendingReads = 1))) {
            assertNull(DraftRecovery.recover(submitted, busy, question))
        }
        assertNull(DraftRecovery.recover(null, ComposerDraftState(), question))
        assertNull(DraftRecovery.recover(submitted, ComposerDraftState(), question.copy(files = emptyList())))
    }

    @Test fun historicalOrAmbiguousFailureCannotOverwriteTheComposer() {
        val wire = RequestAttachments(mapOf(
            (2 to 1) to RequestAttachments.Part(original, current = false, reference = true),
            (7 to 2) to RequestAttachments.Part(question.files.single(), current = true, reference = true),
        ), 0, 0)
        assertTrue(DraftRecovery.shouldRestore(AiFailureKind.MissingCurrentAttachments, null))
        assertTrue(DraftRecovery.shouldRestore(AiFailureKind.UnsupportedImage(7, 2), wire))
        assertTrue(DraftRecovery.shouldRestore(AiFailureKind.InvalidatedFiles(setOf("new")), wire))
        assertFalse(DraftRecovery.shouldRestore(AiFailureKind.InvalidatedFiles(setOf("old")), wire))
        assertFalse(DraftRecovery.shouldRestore(AiFailureKind.UnsupportedImage(2, 1), wire))
        assertFalse(DraftRecovery.shouldRestore(AiFailureKind.UnsupportedImage(8, 9), wire))
        assertFalse(DraftRecovery.shouldRestore(AiFailureKind.InterruptedStream, wire))
    }

    @Test fun onlyAnExplicitlyEmptyRosterAllowsTheEntireLibrary() {
        val actor = CharacterCard(id = "c", name = "角色", persona = "设定")
        val studio = CreationStudioUiState(characters = listOf(actor))
        assertEquals(listOf(actor), studio.castFor(CreationGroup(name = "开放")))
        assertTrue(studio.castFor(CreationGroup(name = "丢失", characterIds = listOf("deleted"))).isEmpty())
        assertEquals(listOf(actor), studio.castFor(CreationGroup(name = "名单", characterIds = listOf("c", "deleted"))))
    }
}
