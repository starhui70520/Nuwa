package com.rankchord.nuwa.nativeapp.ui.screens

import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry

private val roleSeparators = Regex("""[、,，/｜|\s]+""")
internal fun roleTerms(raw: String): List<String> =
    raw.split(roleSeparators).map { it.trim() }.filter { it.isNotEmpty() }

/** Keep the original snapshot for the database conflict check, even if extraction finishes mid-edit. */
internal data class CharacterMemoryDraft(
    val original: CharacterMemoryEntry? = null,
    val text: String = original?.content.orEmpty(),
    val keywords: String = original?.keywords?.joinToString("、").orEmpty(),
    val category: String = original?.category ?: CharacterMemoryEntry.DEFAULT_CATEGORY,
    val pinned: Boolean = original?.isPinned == true,
) {
    val canPin get() = original?.slotKey.isNullOrBlank()
    fun entry(characterId: String): CharacterMemoryEntry? {
        if (text.isBlank() || (original != null && characterId != original.characterId)) return null
        val base = original ?: CharacterMemoryEntry(characterId = characterId, content = "")
        return base.copy(content = text.trim(), keywords = roleTerms(keywords), category = category,
            isPinned = canPin && pinned)
    }
}
