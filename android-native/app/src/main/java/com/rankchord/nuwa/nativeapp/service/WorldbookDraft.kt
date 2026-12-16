package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import java.util.UUID

/** One draft per editing session, independent of the currently visible project tab. */
internal data class WorldbookDraft(
    val groupId: String,
    val original: WorldbookEntry? = null,
    val id: String = original?.id ?: UUID.randomUUID().toString(),
    val createdAt: Long = original?.createdAt ?: System.currentTimeMillis(),
    val title: String = original?.title.orEmpty(),
    val category: String = original?.category ?: "设定",
    val keywordsRaw: String = original?.keywords?.joinToString("、").orEmpty(),
    val content: String = original?.content.orEmpty(),
    val activation: LoreActivationMode = original?.activationMode ?: LoreActivationMode.KEYWORD,
    val visibility: LoreVisibilityScope = original?.visibilityScope ?: LoreVisibilityScope.ALL_CHARACTERS,
    val allowedChars: Set<String> = original?.allowedCharacterIds?.toSet().orEmpty(),
    val priority: Int = original?.priority ?: 70,
    val enabled: Boolean = original?.enabled ?: true,
) {
    init {
        require(original == null || (original.groupId == groupId && original.id == id))
    }

    val ready: Boolean get() = title.isNotBlank() && content.isNotBlank()

    fun toEntry(): WorldbookEntry {
        check(ready)
        return WorldbookEntry(
            id = id,
            createdAt = createdAt,
            groupId = groupId,
            title = title.trim(),
            category = category.trim().ifEmpty { "设定" },
            content = content.trim(),
            keywords = keywordsRaw.split(Regex("""[、,，/｜|\s]+""")).map { it.trim() }.filter { it.isNotEmpty() },
            activationMode = activation,
            visibilityScope = visibility,
            allowedCharacterIds = allowedChars.toList(),
            priority = priority,
            enabled = enabled,
        )
    }
}
