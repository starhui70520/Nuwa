package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import java.util.UUID

internal class StudioEditConflict : IllegalStateException("记录已被修改，请核对最新内容")

internal data class StudioSnapshot(
    val characters: List<CharacterCard>,
    val groups: List<CreationGroup>,
    val worldbook: Map<String, List<WorldbookEntry>>,
)

internal fun KnowledgeDatabase.readStudioSnapshot() =
    StudioSnapshot(loadAllCharacters(), loadAllCreationGroups(), loadAllWorldbookEntriesByGroup())

/** The primary commit already removed these records, even if the secondary WAL is still busy. */
internal fun KnowledgeDatabase.readStudioDirectory(chat: ChatDatabase): StudioSnapshot {
    val snapshot = readStudioSnapshot()
    val hidden = HistoryCleanup.pendingCharacters(chat)
    if (hidden.isEmpty()) return snapshot
    return snapshot.copy(
        characters = snapshot.characters.filterNot { it.id in hidden },
        groups = snapshot.groups.map { group ->
            group.afterCardRemoval(hidden)
        },
    )
}

/** Call on the session writer while creation and branching are paused. */
internal fun KnowledgeDatabase.deleteSavedGroup(
    groupId: String,
    chat: ChatDatabase,
    unsaved: Map<String, SessionCreationBinding>,
) = writeTransaction {
    check(unsaved.values.none { it.groupId == groupId } &&
        SessionBindingJournal.pending(chat).values.none { it.groupId == groupId }) {
        "项目对话尚未保存，已保留原项目"
    }
    deleteCreationGroup(groupId)
    loadAllCreationGroups() to loadAllWorldbookEntriesByGroup()
}

/** The card, memories, group membership and embedded lore must all survive, or all roll back. */
internal fun KnowledgeDatabase.saveCharacterWithLore(
    card: CharacterCard,
    attachToGroupId: String?,
    embeddedWorldbook: List<WorldbookEntry>,
    embeddedWorldbookName: String,
): StudioSnapshot = writeTransaction {
    upsertCharacter(card, preserveExistingMemories = true)
    val now = System.currentTimeMillis()
    val groupId = if (!attachToGroupId.isNullOrBlank()) {
        val group = checkNotNull(loadAllCreationGroups().firstOrNull { it.id == attachToGroupId }) { "项目已不存在" }
        if (card.id !in group.characterIds) {
            upsertCreationGroup(group.copy(characterIds = group.characterIds + card.id, updatedAt = now))
        }
        group.id
    } else if (embeddedWorldbook.isNotEmpty()) {
        val group = CreationGroup(
            name = embeddedWorldbookName.trim().ifEmpty { "${card.name} · 角色世界书" },
            description = "随角色卡「${card.name}」自动导入的内嵌世界书（共 ${embeddedWorldbook.size} 条）",
            characterIds = listOf(card.id), createdAt = now, updatedAt = now,
        )
        upsertCreationGroup(group)
        group.id
    } else null
    if (groupId != null) embeddedWorldbook.forEachIndexed { index, entry ->
        upsertWorldbookEntry(entry.copy(
            id = UUID.randomUUID().toString(), groupId = groupId,
            createdAt = now + index, updatedAt = now + index,
        ))
    }
    readStudioSnapshot()
}
