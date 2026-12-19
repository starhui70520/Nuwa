package com.rankchord.nuwa.nativeapp.data

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import java.util.UUID

/**
 * 模块职责：创作工坊目录快照读取与跨实体复合写事务（角色卡连带内嵌世界书保存、带未保存会话校验的安全删项目）扩展函数集。
 * 调用链与依赖：被 `ChatViewModel` 与工坊管理逻辑在单线程会话写入器上调用，协调 [KnowledgeDatabase]、[HistoryCleanup] 与 [SessionBindingJournal]。
 * 核心约束：
 * 1. 读取工坊目录（[readStudioDirectory]）时必须自动剔除主库 [HistoryCleanup] 中已标记待删的角色 ID，确保主库删除提交后即便次库清理尚未跑完，UI 也绝不出现角色“诈尸”。
 * 2. 删除项目（[deleteSavedGroup]）前必须核验内存与 [SessionBindingJournal] 中均无指向该项目的未落盘会话；角色卡与内嵌世界书保存（[saveCharacterWithLore]）共享单一工坊库事务以保证全成或全退。
 */

/** 创作工坊全量角色卡、项目组与分组世界书的内存不可变快照。 */
internal data class StudioSnapshot(
    val characters: List<CharacterCard>,
    val groups: List<CreationGroup>,
    val worldbook: Map<String, List<WorldbookEntry>>,
)

/** 直接从 [KnowledgeDatabase] 读取未经清理日志过滤的工坊快照。 */
internal fun KnowledgeDatabase.readStudioSnapshot() =
    StudioSnapshot(loadAllCharacters(), loadAllCreationGroups(), loadAllWorldbookEntriesByGroup())

/** 读取面向 UI 展示的权威工坊目录：自动屏蔽主库已提交删除意图但尚未异步同步至工坊库的角色。 */
internal fun KnowledgeDatabase.readStudioDirectory(chat: HistoryReader): StudioSnapshot {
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

/** 在单线程会话写入器上安全删除项目组 [groupId]（若仍有属于该项目的未落盘新会话则拒绝并抛错）。 */
internal fun KnowledgeDatabase.deleteSavedGroup(
    groupId: String,
    chat: HistoryReader,
    unsaved: Map<String, SessionCreationBinding>,
) = writeTransaction {
    check(unsaved.values.none { it.groupId == groupId } &&
        SessionBindingJournal.pending(chat).values.none { it.groupId == groupId }) {
        "项目对话尚未保存，已保留原项目"
    }
    deleteCreationGroup(groupId)
    loadAllCreationGroups() to loadAllWorldbookEntriesByGroup()
}

/** 在单一事务内原子保存角色卡（保留既有记忆）、挂载或新建目标创作项目，并批量写入随卡附带的内嵌世界书词条。 */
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
        val updatedGroup = group.withAttachedCharacter(card.id, now)
        if (updatedGroup !== group) upsertCreationGroup(updatedGroup)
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

/**
 * 将角色 [cardId] 挂载到目标项目阵容：`characterIds` 为空约定为「全库开放阵容」，
 * 此时必须保持空数组，绝不能追加单个 ID 把开放项目误收紧成只有该角色的受限阵容（FL-44）。
 */
internal fun CreationGroup.withAttachedCharacter(cardId: String, now: Long): CreationGroup = when {
    characterIds.isEmpty() || cardId in characterIds -> this
    else -> copy(characterIds = characterIds + cardId, updatedAt = now)
}
