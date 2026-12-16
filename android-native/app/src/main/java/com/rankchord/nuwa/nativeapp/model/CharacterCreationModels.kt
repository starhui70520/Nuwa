package com.rankchord.nuwa.nativeapp.model

import androidx.compose.runtime.Immutable
import java.util.UUID

enum class CharacterAvatarPreset(
    val key: String,
    val badgeGlyph: String,
    val startColorHex: Long,
    val endColorHex: Long,
    val labelZh: String,
) {
    INK_SWORD("ink_sword", "侠", 0xFF1E293B, 0xFF334155, "玄墨侠影"),
    JADE_HERB("jade_herb", "药", 0xFF0F766E, 0xFF14B8A6, "青囊药香"),
    CRIMSON_CROWN("crimson_crown", "焰", 0xFF991B1B, 0xFFDC2626, "赤焰长歌"),
    MOON_SCHOLAR("moon_scholar", "月", 0xFF312E81, 0xFF6366F1, "月华清辉"),
    CYBER_NEON("cyber_neon", "电", 0xFF1D4ED8, 0xFF06B6D4, "霓虹骇客"),
    AMBER_DETECTIVE("amber_detective", "探", 0xFF92400E, 0xFFD97706, "迷雾探案"),
    SAKURA_MUSE("sakura_muse", "樱", 0xFF9D174D, 0xFFEC4899, "落樱幻梦"),
    STAR_ORACLE("star_oracle", "星", 0xFF4C1D95, 0xFF8B5CF6, "星穹秘语");

    companion object {
        fun fromKey(key: String?): CharacterAvatarPreset =
            entries.firstOrNull { it.key == key } ?: INK_SWORD
    }
}

@Immutable
data class CharacterMemoryEntry(
    val id: String = UUID.randomUUID().toString(),
    val characterId: String,
    val content: String,
    val keywords: List<String> = emptyList(),
    val category: String = DEFAULT_CATEGORY,
    val slotKey: String = "",
    val isPinned: Boolean = false,
    val sourceSessionId: String? = null,
    val createdAt: Long = System.currentTimeMillis(),
    val updatedAt: Long = System.currentTimeMillis(),
) {
    val isMutableStateCategory: Boolean
        get() = category in MUTABLE_CATEGORIES || slotKey.isNotBlank()

    companion object {
        const val DEFAULT_CATEGORY = "事件"
        val CATEGORIES = listOf("事件", "关系", "状态", "秘密", "偏好")
        val MUTABLE_CATEGORIES = setOf("状态", "关系", "秘密")
    }
}

@Immutable
data class CharacterCard(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val aliases: List<String> = emptyList(),
    val avatarPreset: CharacterAvatarPreset = CharacterAvatarPreset.INK_SWORD,
    val avatarUri: String? = null,
    val personality: String = "",
    val persona: String,
    val openingGreeting: String = "",
    val memories: List<CharacterMemoryEntry> = emptyList(),
    val createdAt: Long = System.currentTimeMillis(),
    val updatedAt: Long = System.currentTimeMillis(),
) {
    val pinnedMemoryCount: Int get() = memories.count { it.isPinned }
    /** Unified character definition merging legacy `personality` (if still populated) with `persona`. */
    val combinedPersona: String
        get() = listOf(personality.trim(), persona.trim()).filter { it.isNotEmpty() }.joinToString("\n\n")
}

@Immutable
data class StudioPackagePayload(
    val group: CreationGroup? = null,
    val groups: List<CreationGroup> = emptyList(),
    val characters: List<CharacterCard> = emptyList(),
    val worldbook: List<WorldbookEntry> = emptyList(),
    val sourceFormat: String = "nuwa",
    val targetGroupId: String? = null,
) {
    /** A full package can also repeat its leading group in the groups array. First ID wins. */
    internal fun groupsForImport(): Collection<CreationGroup> = buildMap {
        group?.let { put(it.id, it) }
        for (item in groups) {
            if (item.id !in this) put(item.id, item)
        }
    }.values
}

enum class LoreActivationMode(val key: String, val labelZh: String, val descZh: String) {
    ALWAYS("always", "常驻生效", "作为底层法则固定注入（高缓存命中）"),
    KEYWORD("keyword", "关键词/检索触发", "命中触发词或本地 FTS4 知识检索时动态载入"),
    MANUAL_ONLY("manual", "仅主控按需调取", "不自动触发，仅供创作主会话按需抽取");

    companion object {
        fun fromKey(key: String?): LoreActivationMode =
            entries.firstOrNull { it.key == key } ?: KEYWORD
    }
}

enum class LoreVisibilityScope(val key: String, val labelZh: String, val descZh: String) {
    ALL_CHARACTERS("all", "全员知晓", "主会话与所有登场角色均可见"),
    SPECIFIC_CHARACTERS("specific", "指定角色知晓", "仅勾选的知情角色与主会话可见（防其他角色串戏）"),
    DIRECTOR_ONLY("director", "仅主会话(导演)机密", "隐藏伏笔/幕后真相，角色接口不可直接窥探");

    companion object {
        fun fromKey(key: String?): LoreVisibilityScope =
            entries.firstOrNull { it.key == key } ?: ALL_CHARACTERS
    }
}

@Immutable
data class WorldbookEntry(
    val id: String = UUID.randomUUID().toString(),
    val groupId: String,
    val title: String,
    val category: String = "设定",
    val content: String,
    val keywords: List<String> = emptyList(),
    val activationMode: LoreActivationMode = LoreActivationMode.KEYWORD,
    val visibilityScope: LoreVisibilityScope = LoreVisibilityScope.ALL_CHARACTERS,
    val allowedCharacterIds: List<String> = emptyList(),
    val priority: Int = 50,
    val enabled: Boolean = true,
    val createdAt: Long = System.currentTimeMillis(),
    val updatedAt: Long = System.currentTimeMillis(),
) {
    fun isVisibleToCharacter(characterId: String): Boolean = when (visibilityScope) {
        LoreVisibilityScope.ALL_CHARACTERS -> true
        LoreVisibilityScope.SPECIFIC_CHARACTERS -> characterId in allowedCharacterIds
        LoreVisibilityScope.DIRECTOR_ONLY -> false
    }
}

@Immutable
data class CreationGroup(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val description: String = "",
    val characterIds: List<String> = emptyList(),
    val createdAt: Long = System.currentTimeMillis(),
    val updatedAt: Long = System.currentTimeMillis(),
) {
    /**
     * Empty means that the user made the whole library available. If automatic
     * removal would widen that choice, keep the unresolved reference until the
     * user chooses a new roster. No persona, memory or card data is retained.
     */
    fun afterCardRemoval(removed: Set<String>): CreationGroup {
        val remaining = characterIds.filterNot { it in removed }
        return if (remaining.isEmpty() || remaining.size == characterIds.size) this
        else copy(characterIds = remaining)
    }
}

enum class SessionRoleMode(val key: String) {
    CHARACTER_CHAT("character_chat"),
    CREATION_SESSION("creation_session");

    companion object {
        fun fromKey(key: String?): SessionRoleMode =
            entries.firstOrNull { it.key == key } ?: CREATION_SESSION
    }
}

@Immutable
data class SessionCreationBinding(
    val sessionId: String,
    val mode: SessionRoleMode,
    val groupId: String? = null,
    val characterId: String? = null,
    val createdAt: Long = System.currentTimeMillis(),
)

enum class CharacterCallStatus(val key: String) {
    STREAMING("streaming"),
    DONE("done"),
    ERROR("error");

    companion object {
        fun fromKey(key: String?): CharacterCallStatus =
            entries.firstOrNull { it.key == key } ?: DONE
    }
}

@Immutable
data class CharacterInvocationRecord(
    val id: String = UUID.randomUUID().toString(),
    val sessionId: String,
    val assistantMessageId: String,
    val characterId: String,
    val characterName: String,
    val avatarPreset: CharacterAvatarPreset = CharacterAvatarPreset.INK_SWORD,
    val avatarUri: String? = null,
    val injectedKnowledge: String = "",
    val promptToCharacter: String = "",
    val characterReply: String = "",
    val recalledMemoriesUsed: Int = 0,
    val triggeredLoreTitles: List<String> = emptyList(),
    val status: CharacterCallStatus = CharacterCallStatus.STREAMING,
    val elapsedMs: Long? = null,
    val seqOrder: Int = 0,
    val createdAt: Long = System.currentTimeMillis(),
)

@Immutable
data class KnowledgeRetrievalResult(
    val pinnedLore: List<WorldbookEntry> = emptyList(),
    val triggeredLore: List<WorldbookEntry> = emptyList(),
    val ftsRecalledLore: List<WorldbookEntry> = emptyList(),
    val pinnedMemories: List<CharacterMemoryEntry> = emptyList(),
    val activeStateMemories: List<CharacterMemoryEntry> = emptyList(),
    val recalledMemories: List<CharacterMemoryEntry> = emptyList(),
    val blockedSecretTitles: List<String> = emptyList(),
) {
    val totalHitCount: Int
        get() = pinnedLore.size + triggeredLore.size + ftsRecalledLore.size +
            pinnedMemories.size + activeStateMemories.size + recalledMemories.size

    val allMatchedLoreTitles: List<String>
        get() = (pinnedLore + triggeredLore + ftsRecalledLore).map { it.title }.distinct()
}

/** Only expanded projects own a window. Long histories use a stable (time, id) cursor. */
@Immutable
data class ProjectHistoryWindow(
    val rows: List<SessionSummary> = emptyList(),
    val newer: Boolean = false,
    val older: Boolean = false,
    val loading: Boolean = false,
    val failed: Boolean = false,
) {
    companion object {
        const val MAX_EXPANDED = 4
    }
}

@Immutable
data class CreationStudioUiState(
    val characters: List<CharacterCard> = emptyList(),
    val creationGroups: List<CreationGroup> = emptyList(),
    val worldbookByGroupId: Map<String, List<WorldbookEntry>> = emptyMap(),
    /** Only resident sessions. Database-wide commands query the store directly. */
    val bindingsBySessionId: Map<String, SessionCreationBinding> = emptyMap(),
    val projectWindows: Map<String, ProjectHistoryWindow> = emptyMap(),
    /** Pending binding when user created a brand-new empty Character or Creation session before sending message #1 */
    val pendingNewSessionBinding: SessionCreationBinding? = null,
    val invocationsByMessageId: Map<String, List<CharacterInvocationRecord>> = emptyMap(),
    val extractingMemoryCharacterId: String? = null,
) {
    fun characterById(id: String?): CharacterCard? =
        if (id == null) null else characters.firstOrNull { it.id == id }

    fun groupById(id: String?): CreationGroup? =
        if (id == null) null else creationGroups.firstOrNull { it.id == id }

    /** An explicitly empty roster allows the library. Missing members never enlarge a restricted roster. */
    fun castFor(group: CreationGroup): List<CharacterCard> =
        if (group.characterIds.isEmpty()) characters else group.characterIds.mapNotNull(::characterById)

    fun activeBinding(activeSessionId: String?): SessionCreationBinding? =
        if (activeSessionId != null) bindingsBySessionId[activeSessionId] else pendingNewSessionBinding
}
