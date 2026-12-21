package com.rankchord.nuwa.nativeapp.model

import androidx.compose.runtime.Immutable
import java.util.UUID

/**
 * 模块职责：创作工坊（Creation Studio）领域不可变数据模型集合，涵盖角色卡、角色长期记忆、世界书（Lorebook）、
 * 创作项目组、会话角色绑定、导演调用角色记录与本地知识检索结果。
 * 调用链与依赖：由 `data/KnowledgeDatabase`、`data/StudioHistory`、`service/KnowledgeRetrieval` 及创作工坊 UI 层共同消费。
 * 核心约束：所有暴露给 Compose 的模型均标注 `@Immutable` 并使用不可变集合，保证重组跳过优化与跨线程快照传递的线程安全；
 * 信息迷雾（[LoreVisibilityScope]）与项目阵容缩减（[CreationGroup.afterCardRemoval]）遵循默认最小暴露原则，防止角色串戏或权限意外扩大。
 */

/** 角色默认渐变头像预设枚举，提供无自定义头像图片时的徽章文字与起止渐变色。 */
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
        /** 按持久化键名恢复预设头像，未知或空键回退至 [INK_SWORD]。 */
        fun fromKey(key: String?): CharacterAvatarPreset =
            entries.firstOrNull { it.key == key } ?: INK_SWORD
    }
}

/**
 * 角色单条长期记忆模型，支持按分类或归一化 `slotKey` 执行可变状态覆盖更新，或作为常驻置顶/FTS 召回条目注入。
 */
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

/**
 * 角色卡完整快照模型，包含人设定义、开场白、头像配置及关联的长期记忆列表。
 */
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

/**
 * 创作工坊导入/导出标准包载荷，兼容单项目包与包含多项目、多角色卡及世界书的完整 `.nuwa.json` 备份。
 */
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

/** 世界书词条激活触发模式：常驻注入、关键词/FTS4 检索触发、或仅导演主会话按需调取。 */
enum class LoreActivationMode(val key: String, val labelZh: String, val descZh: String) {
    ALWAYS("always", "常驻生效", "作为底层法则固定注入（高缓存命中）"),
    KEYWORD("keyword", "关键词/检索触发", "命中触发词或本地 FTS4 知识检索时动态载入"),
    MANUAL_ONLY("manual", "仅主控按需调取", "不自动触发，仅供创作主会话按需抽取");

    companion object {
        fun fromKey(key: String?): LoreActivationMode =
            entries.firstOrNull { it.key == key } ?: KEYWORD
    }
}

/** 世界书词条信息迷雾可见域：控制设定对全员可见、仅指定知情角色可见或仅主控导演可见。 */
enum class LoreVisibilityScope(val key: String, val labelZh: String, val descZh: String) {
    ALL_CHARACTERS("all", "全员知晓", "主会话与所有登场角色均可见"),
    SPECIFIC_CHARACTERS("specific", "指定角色知晓", "仅勾选的知情角色与主会话可见（防其他角色串戏）"),
    DIRECTOR_ONLY("director", "仅主会话(导演)机密", "隐藏伏笔/幕后真相，角色接口不可直接窥探");

    companion object {
        fun fromKey(key: String?): LoreVisibilityScope =
            entries.firstOrNull { it.key == key } ?: ALL_CHARACTERS
    }
}

/**
 * 世界书（Lorebook）单条设定模型，绑定所属创作项目 [groupId] 并声明触发模式、优先级与角色可见域。
 */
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
    /** 判断指定角色 [characterId] 在信息迷雾规则下是否有权获知本词条内容。 */
    fun isVisibleToCharacter(characterId: String): Boolean = when (visibilityScope) {
        LoreVisibilityScope.ALL_CHARACTERS -> true
        LoreVisibilityScope.SPECIFIC_CHARACTERS -> characterId in allowedCharacterIds
        LoreVisibilityScope.DIRECTOR_ONLY -> false
    }
}

/**
 * 创作项目（世界观分组）模型，维护项目名称、简介及允许登场的角色卡 ID 阵容。
 * 注：`characterIds` 为空列表代表允许调取全库角色。
 */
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

/** 会话创作角色模式：单角色专属私聊（[CHARACTER_CHAT]）或导演多角色创作主会话（[CREATION_SESSION]）。 */
enum class SessionRoleMode(val key: String) {
    CHARACTER_CHAT("character_chat"),
    CREATION_SESSION("creation_session");

    companion object {
        fun fromKey(key: String?): SessionRoleMode =
            entries.firstOrNull { it.key == key } ?: CREATION_SESSION
    }
}

/** 会话与创作工坊项目/角色卡的持久化关联关系。 */
@Immutable
data class SessionCreationBinding(
    val sessionId: String,
    val mode: SessionRoleMode,
    val groupId: String? = null,
    val characterId: String? = null,
    val createdAt: Long = System.currentTimeMillis(),
)

/** 导演模式下单次子角色推理调用的生命周期状态。 */
enum class CharacterCallStatus(val key: String) {
    STREAMING("streaming"),
    DONE("done"),
    ERROR("error");

    companion object {
        fun fromKey(key: String?): CharacterCallStatus =
            entries.firstOrNull { it.key == key } ?: DONE
    }
}

/**
 * 创作主会话中单次子角色演绎调用记录，完整留存注入设定、导演提示词、角色回复与耗时以供回溯展示。
 */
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

/**
 * 本地三层知识检索引擎单次检索产出，聚合常驻/触发/FTS 召回的世界书词条与角色记忆，以及被信息迷雾拦截的机密标题。
 */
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

/**
 * 侧边栏展开项目的分页历史窗口模型；仅当前展开的项目驻留窗口，使用 `(updatedAt, id)` 稳定游标翻页。
 */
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
        /** Keep several pages resident for continuous scrolling without retaining an entire project archive. */
        const val MAX_RESIDENT_ROWS = 256
    }
}

/**
 * 创作工坊顶层 Compose UI 聚合状态快照；会话绑定表仅驻留当前可见窗口关联项，全库查询直接下沉至 SQLite。
 */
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
