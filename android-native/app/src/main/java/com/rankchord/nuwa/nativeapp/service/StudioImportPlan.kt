package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.StudioPackagePayload
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import java.util.UUID

/** Calculate identities against the same database snapshot that will receive the writes.
 * Imports are additive. Only the explicitly chosen project's roster may change in place.
 */
internal data class StudioImportPlan(
    val characters: List<CharacterCard>,
    val groups: List<CreationGroup>,
    val entries: List<WorldbookEntry>,
) {
    companion object {
        fun build(
            payload: StudioPackagePayload,
            targetId: String?,
            cards: List<CharacterCard>,
            projects: List<CreationGroup>,
            lore: Collection<WorldbookEntry>,
        ): StudioImportPlan {
            val incoming = payload.groupsForImport()
            val existingCards = cards.associateBy { it.id }
            val existingGroups = projects.associateBy { it.id }
            val existingLore = lore.associateBy { it.id }
            val target = targetId?.let {
                require(incoming.size <= 1 && payload.worldbook.map { e -> e.groupId }.distinct().size <= 1) {
                    "多项目备份请从工作室全量导入"
                }
                requireNotNull(existingGroups[it]) { "导入目标项目已被删除" }
            }
            val characterIds = mutableMapOf<String, String>()
            val groupIds = mutableMapOf<String, String>()
            val memoryIds = cards.flatMapTo(hashSetOf()) { c -> c.memories.map { it.id } }
            val resultCards = mutableListOf<CharacterCard>()
            val resultGroups = mutableListOf<CreationGroup>()
            val resultLore = mutableMapOf<String, WorldbookEntry>()
            val reservedCards = existingCards.keys.toMutableSet()
            val reservedGroups = existingGroups.keys.toMutableSet()

            for (card in payload.characters) {
                require(card.id.isNotBlank() && card.id !in characterIds) { "角色编号为空或重复" }
                val newId = choose("character", card.id) { id ->
                    id !in reservedCards || existingCards[id]?.let { matches(it, card) } == true
                }
                characterIds[card.id] = newId
                if (!reservedCards.add(newId)) continue
                val slots = hashSetOf<String>()
                val memories = card.memories.map { memory ->
                    val slot = memory.slotKey.trim()
                    require(slot.isEmpty() || slots.add(slot)) { "同一角色的记忆槽位重复，请先处理冲突" }
                    val memoryId = choose("memory:$newId", memory.id) { it !in memoryIds }
                    memoryIds.add(memoryId)
                    memory.copy(id = memoryId, characterId = newId, sourceSessionId = null)
                }
                // File paths from a different installation do not grant access to local avatars.
                resultCards += card.copy(id = newId, avatarUri = null, memories = memories)
            }

            fun link(id: String): String = characterIds[id] ?: if (id !in reservedCards) id else
                choose("missing", id) { it !in reservedCards }

            if (target != null) {
                for (g in incoming) groupIds[g.id] = target.id
                val added = incoming.flatMap { it.characterIds }.map(::link) + characterIds.values
                // An empty roster is the user's existing "whole library" setting.
                val ids = if (target.characterIds.isEmpty()) emptyList() else (target.characterIds + added).distinct()
                if (ids != target.characterIds) resultGroups += target.copy(characterIds = ids,
                    updatedAt = maxOf(target.updatedAt, System.currentTimeMillis()))
            } else {
                for (group in incoming) {
                    val members = group.characterIds.map(::link).distinct()
                    val newId = choose("group", group.id) { id ->
                        id !in reservedGroups || existingGroups[id]?.let {
                            it.name == group.name && it.description == group.description && it.characterIds == members
                        } == true
                    }
                    groupIds[group.id] = newId
                    if (reservedGroups.add(newId)) resultGroups += group.copy(id = newId, characterIds = members)
                }
            }
            for (entry in payload.worldbook) {
                val groupId = target?.id ?: groupIds[entry.groupId] ?: groupIds.values.singleOrNull()
                    ?: error("世界书缺少有效的所属项目")
                val incomingEntry = entry.copy(groupId = groupId,
                    allowedCharacterIds = entry.allowedCharacterIds.map(::link).distinct())
                val newId = choose("lore:$groupId", entry.id) { id ->
                    val local = resultLore[id] ?: existingLore[id]
                    local == null || local.copy(id = entry.id, createdAt = entry.createdAt,
                        updatedAt = entry.updatedAt) == incomingEntry
                }
                if (newId !in existingLore) resultLore[newId] = incomingEntry.copy(id = newId)
            }
            return StudioImportPlan(resultCards, resultGroups, resultLore.values.toList())
        }

        private fun matches(local: CharacterCard, incoming: CharacterCard): Boolean {
            if (local.copy(id = incoming.id, avatarUri = null, createdAt = 0L, updatedAt = 0L, memories = emptyList()) !=
                incoming.copy(avatarUri = null, createdAt = 0L, updatedAt = 0L, memories = emptyList())) return false
            fun content(entry: CharacterMemoryEntry) = entry.copy(
                id = "", characterId = "", sourceSessionId = null, createdAt = 0, updatedAt = 0,
            )
            val known = local.memories.mapTo(hashSetOf(), ::content)
            return incoming.memories.all { content(it) in known }
        }

        private inline fun choose(kind: String, source: String, acceptable: (String) -> Boolean): String {
            require(source.isNotBlank() && source.length <= 512 && !source.contains('\u0000')) { "无效的工作室编号" }
            if (acceptable(source)) return source
            for (n in 1..1024) {
                val id = UUID.nameUUIDFromBytes("nuwa:$kind:$n:$source".toByteArray()).toString()
                if (acceptable(id)) return id
            }
            error("导入冲突过多，请检查工作室文件")
        }
    }
}
