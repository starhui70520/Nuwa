package com.rankchord.nuwa.nativeapp.ui.components

import org.junit.Assert.assertEquals
import org.junit.Test

class ComposerActionTest {
    @Test fun stopWinsEvenWhenDraftingTheNextMessage() {
        for (text in listOf("", "next")) for (media in listOf(false, true)) {
            for (hold in listOf(false, true)) {
                assertEquals(ComposerAction.STOP, composerAction(text, media, true, hold, false))
            }
        }
    }

    @Test fun draftAndAttachmentsReplaceVoiceInsteadOfAddingMoreControls() {
        for (hold in listOf(false, true)) {
            assertEquals(ComposerAction.SEND, composerAction("好", false, false, hold, false))
            assertEquals(ComposerAction.SEND, composerAction("", true, false, hold, false))
            assertEquals(ComposerAction.SEND, composerAction("caption", true, false, hold, false))
        }
    }

    @Test fun blankTextAndHoldToTalkKeepTheInputControl() {
        assertEquals(ComposerAction.VOICE, composerAction(" \t\n", false, false, false, false))
        assertEquals(ComposerAction.KEYBOARD, composerAction("", false, false, true, false))
        assertEquals(ComposerAction.VOICE, composerAction("partial", false, false, false, true))
        assertEquals(ComposerAction.KEYBOARD, composerAction("partial", false, false, true, true))
    }

    @Test fun replyEndingRestoresTheRightButtonForTheCurrentDraft() {
        val states = listOf(
            composerAction("", false, false, false, false),
            composerAction("a", false, false, false, false),
            composerAction("", false, true, false, false),
            composerAction("b", false, true, false, false),
            composerAction("b", false, false, false, false),
            composerAction("", false, false, false, false),
        )
        assertEquals(listOf(ComposerAction.VOICE, ComposerAction.SEND, ComposerAction.STOP,
            ComposerAction.STOP, ComposerAction.SEND, ComposerAction.VOICE), states)
    }
}
