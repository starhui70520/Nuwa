package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry

/** Slot equality must be transitive. Similar substrings can refer to two different people. */
internal object MemorySlotPolicy {
    private val TARGET_REL_SLOT_REGEX = Regex("""(?:对|与|和)([\u4e00-\u9fa5A-Za-z0-9]{1,8}?)(?:的)?(?:立场|关系|态度|阵营)""")

    fun normalize(raw: String): String {
        val clean = raw.trim().replace(Regex("""[\s「」【】\[\]]+"""), "")
        if (clean.isEmpty()) return ""
        if (clean.startsWith("关系:对")) return clean
        TARGET_REL_SLOT_REGEX.find(clean)?.let { match ->
            val target = match.groupValues[1].trim()
            if (target.isNotEmpty()) return "关系:对$target"
        }
        return when {
            clean.contains("关系阶段") || clean.contains("恋爱阶段") || clean.contains("感情阶段") -> "当前关系阶段"
            clean.contains("称呼") || clean.contains("昵称") || clean.contains("外号") -> "专属称呼"
            clean.contains("居住") || clean.contains("同居") || clean.contains("异地") || clean.contains("见面状态") -> "当前居住与见面状态"
            clean.contains("近况") || clean.contains("工作状态") || clean.contains("生活状态") -> "用户当前生活近况"
            clean.contains("暗号") -> "当前联络暗号"
            clean.contains("据点") || clean.contains("藏身") || clean.contains("落脚") -> "当前藏身据点"
            clean.contains("伪装") || clean.contains("造型") || clean.contains("假发") -> "当前伪装造型"
            clean.contains("立场") || clean.contains("阵营") -> "当前阵营立场"
            else -> clean
        }
    }

    fun matches(left: String, right: String): Boolean {
        val name = normalize(left)
        return name.isNotEmpty() && name == normalize(right)
    }

    /** The same slot and ownership policy is checked again inside the write transaction. */
    fun canApplyExtractedMemories(
        snapshot: CharacterCard,
        current: List<CharacterMemoryEntry>,
        changes: List<CharacterMemoryEntry>,
    ): Boolean {
        val byId = current.associateBy { it.id }
        if (byId != snapshot.memories.associateBy { it.id }) return false
        val seenIds = HashSet<String>()
        val slots = mutableListOf<String>()
        for (change in changes) {
            if (change.characterId != snapshot.id || !seenIds.add(change.id)) return false
            val original = byId[change.id]
            if (original != null && !original.isMutableStateCategory) return false
            if (original != null && original.slotKey.isNotBlank() && !matches(original.slotKey, change.slotKey)) return false
            if (change.slotKey.isNotBlank()) {
                val owner = owner(current, snapshot.id, change.slotKey)
                if (owner != null && owner.id != change.id) return false
                if (slots.any { matches(it, change.slotKey) }) return false
                slots.add(change.slotKey)
            }
        }
        return true
    }

    /** A full snapshot may predate canonical slot names. Preserve all texts on reimport. */
    fun forSnapshot(memories: List<CharacterMemoryEntry>): List<CharacterMemoryEntry> {
        val claimed = HashSet<String>()
        val newestFirst = memories.sortedWith(compareByDescending<CharacterMemoryEntry> { it.updatedAt }
            .thenByDescending { it.createdAt }.thenByDescending { it.id })
        return newestFirst.map { entry ->
            val key = normalize(entry.slotKey)
            if (key.isNotBlank() && !claimed.add(key)) entry.copy(slotKey = "") else entry
        }.asReversed()
    }

    fun owner(memories: List<CharacterMemoryEntry>, characterId: String, key: String): CharacterMemoryEntry? =
        memories.asSequence().filter { it.characterId == characterId && matches(it.slotKey, key) }
            .maxWithOrNull(compareBy<CharacterMemoryEntry> { it.updatedAt }.thenBy { it.createdAt }.thenBy { it.id })
}
