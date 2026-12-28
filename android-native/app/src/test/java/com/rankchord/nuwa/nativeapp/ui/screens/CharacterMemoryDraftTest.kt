package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import org.junit.Assert.*
import org.junit.Test

class CharacterMemoryDraftTest {
    private val original = CharacterMemoryEntry("memory", "actor", "old", listOf("a", "b"),
        category = "关系", sourceSessionId = "source", createdAt = 123, updatedAt = 234)

    @Test fun acceptsTheSameAliasAndKeywordDelimiters() {
        assertEquals(listOf("甲","乙","丙","丁","戊","己","庚","辛"),
            roleTerms(" 甲、、乙，丙 /丁|戊｜己,庚\n辛 "))
        assertTrue(roleTerms(" ，、 / ").isEmpty())
    }

    @Test fun rejectsEmptyOrWrongOwner() {
        assertNull(CharacterMemoryDraft(text = "  ").entry("actor"))
        assertNull(CharacterMemoryDraft(original).entry("other"))
    }

    @Test fun editsPreserveIdentityAndOrigin() {
        val edit = CharacterMemoryDraft(original).copy(text = " changed ", pinned = true)
        assertEquals(original.copy(content = "changed", isPinned = true), edit.entry("actor"))
        assertEquals("old", edit.original?.content)
    }

    @Test fun liveSlotsCannotBePinnedEvenAfterCategoryChange() {
        val draft = CharacterMemoryDraft(original.copy(slotKey = "location"))
            .copy(category = "事件", pinned = true)
        assertFalse(draft.canPin)
        assertFalse(draft.entry("actor")!!.isPinned)
        assertEquals("location", draft.entry("actor")!!.slotKey)
    }

    @Test fun newEntriesAreIndependent() {
        val draft = CharacterMemoryDraft(text = "  at sea ", keywords = "sea、sky", category = "偏好", pinned = true)
        val first = draft.entry("actor")!!
        assertEquals("at sea", first.content)
        assertEquals(listOf("sea","sky"), first.keywords)
        assertEquals("偏好", first.category)
        assertTrue(first.isPinned)
        assertNotEquals(first.id, draft.entry("actor")!!.id)
    }
}
