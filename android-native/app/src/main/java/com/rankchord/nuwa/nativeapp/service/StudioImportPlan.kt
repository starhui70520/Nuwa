package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.StudioPackagePayload
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import java.util.UUID

/**
 * 模块职责：角色工作坊导出包（[StudioPackagePayload]）在数据库写事务快照上的纯增量导入规划、确定性冲突改号与外键级联重映射器。
 * 调用链与依赖：在 `KnowledgeDatabase` 串行写事务内根据当前库内快照构建，输出可直接入库的增量角色卡、项目组与世界书词条清单。
 * 核心约束与容错边界：
 * 1. 纯增量零覆盖原则：若导入 ID 与库内既有记录冲突且内容完全等价（[matches]）则幂等跳过；若内容不同则通过 `UUID.nameUUIDFromBytes("nuwa:<kind>:<n>:<source>")` 派生确定性新 UUID（最多尝试 1024 次）并同步重映射项目成员表与世界书 `allowedCharacterIds`，绝不覆盖用户既有角色或设定。
 * 2. 跨设备沙盒隔离：强制清空导入角色卡携带的外部 `avatarUri` 与记忆 `sourceSessionId`，防止异机文件路径越权指向本地私有文件或悬空会话外键。
 * 3. 定向项目导入保护：指定 `targetId` 导入到既有单个项目时拒绝多项目全量备份包，且若目标项目原先配置为空角色表（代表“全角色库共享”），保持空表不变而不强行收窄为局部名单。
 */
internal data class StudioImportPlan(
    val characters: List<CharacterCard>,
    val groups: List<CreationGroup>,
    val entries: List<WorldbookEntry>,
) {
    companion object {
        /** 基于目标数据库当前快照（[cards]、[projects]、[lore]）计算 [payload] 的无冲突增量写入计划。 */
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
                val normalizedCardMemories = MemorySlotPolicy.forSnapshot(card.memories)
                val normalizedCard = card.copy(memories = normalizedCardMemories)
                val newId = choose("character", normalizedCard.id) { id ->
                    id !in reservedCards || existingCards[id]?.let { matches(it, normalizedCard) } == true
                }
                characterIds[normalizedCard.id] = newId
                if (!reservedCards.add(newId)) continue
                val slots = hashSetOf<String>()
                val memories = normalizedCard.memories.map { memory ->
                    val slot = MemorySlotPolicy.normalize(memory.slotKey)
                    val safeSlot = if (slot.isEmpty() || slots.add(slot)) memory.slotKey.trim() else ""
                    val memoryId = choose("memory:$newId", memory.id) { it !in memoryIds }
                    memoryIds.add(memoryId)
                    memory.copy(id = memoryId, characterId = newId, slotKey = safeSlot, sourceSessionId = null)
                }
                // File paths from a different installation do not grant access to local avatars.
                resultCards += normalizedCard.copy(id = newId, avatarUri = null, memories = memories)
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

        /** 判断本地既有角色 [local] 与待导入角色 [incoming] 在忽略时间戳与本地路径后核心设定（含旧版合并 `combinedPersona` 兼容等价）已一致且本地已包含导入的全部记忆内容。 */
        private fun matches(local: CharacterCard, incoming: CharacterCard): Boolean {
            val personaMatches = (local.personality == incoming.personality && local.persona == incoming.persona) ||
                local.combinedPersona == incoming.combinedPersona
            if (!personaMatches) return false
            if (local.copy(
                    id = incoming.id,
                    avatarUri = null,
                    personality = "",
                    persona = "",
                    createdAt = 0L,
                    updatedAt = 0L,
                    memories = emptyList(),
                ) != incoming.copy(
                    avatarUri = null,
                    personality = "",
                    persona = "",
                    createdAt = 0L,
                    updatedAt = 0L,
                    memories = emptyList(),
                )
            ) return false
            fun content(entry: CharacterMemoryEntry) = entry.copy(
                id = "",
                characterId = "",
                slotKey = MemorySlotPolicy.normalize(entry.slotKey),
                sourceSessionId = null,
                createdAt = 0,
                updatedAt = 0,
            )
            val known = MemorySlotPolicy.forSnapshot(local.memories).mapTo(hashSetOf(), ::content)
            return MemorySlotPolicy.forSnapshot(incoming.memories).all { content(it) in known }
        }

        /** 优先复用原编号 [source]，发生非等价主键冲突时按稳定种子递增派生首个满足 [acceptable] 的确定性 UUID。 */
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
