package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import java.util.Locale

/**
 * 模块职责：角色动态状态记忆槽（`slotKey`）的跨表述归一化、等价传递性判定、乐观并发写入校验与快照重导入冲突消解策略。
 * 调用链与依赖：由 [CharacterCreationService] 在角色记忆抽取、SQLite 写事务校验及 Studio 角色包导入恢复时调用。
 * 核心约束与容错边界：
 * 1. 等价传递性与人物区分：[normalize] 优先提取带明确人物指向的 `关系:对<目标>` 槽位（防止对甲与对乙的态度互相覆盖；同一目标的省略/带「的…态度/立场」等表述收敛为同一槽位），其次将同义状态词收敛至固定标准槽名（如 `当前关系阶段`、`专属称呼`、`当前藏身据点` 等）；全角冒号统一折叠为半角 `:`，ASCII 字符统一小写比较（FL-38）。
 * 2. 写入双重守卫（[canApplyExtractedMemories]）：在异步抽取返回后与数据库写事务内重复核验角色记忆基线未变、仅允许可变状态分类修改已有条目、严禁篡改原槽位归属且单批变更内无重复 ID 或冲突槽位。
 * 3. 历史快照无损重导（[forSnapshot]）：导入旧版未归一化角色包时若多个条目碰撞同一标准槽名，仅最新一条保留 `slotKey`，其余降级为普通无槽记忆（`slotKey = ""`），绝不丢弃任何记忆正文。
 */
internal object MemorySlotPolicy {
    private val TARGET_REL_SLOT_REGEX = Regex(
        """^(?:关系:?)?(?:对|与|和)([\u4e00-\u9fa5A-Za-z0-9\u00B7\u2022\u30FB\-_]{1,20}?)(?:的)?(?:立场|关系|态度|阵营|看法|印象|好感|信任)(?!阶段)$""",
    )

    /** 将自由文本记忆槽键 [raw] 清洗并映射为具备传递等价性的规范化槽名。 */
    fun normalize(raw: String): String {
        val clean = raw.trim()
            .replace(Regex("""[\s「」【】\[\]]+"""), "")
            .replace('：', ':')
            .lowercase(Locale.ROOT)
        if (clean.isEmpty()) return ""
        // 不可在此对 "关系:对..." 提前短路返回：否则「关系:对林晚的态度」无法剥离后缀并收敛到「关系:对林晚」。
        TARGET_REL_SLOT_REGEX.find(clean)?.let { match ->
            val target = match.groupValues[1].trim('·', '•', '・', '-', '_')
            if (target.isNotEmpty() && target != "用户" && target != "对方") return "关系:对$target"
        }
        val hasTargetPrefix = (clean.startsWith("对") || clean.startsWith("与") || clean.startsWith("和")) &&
            !clean.startsWith("对用户") && !clean.startsWith("对对方") &&
            !clean.startsWith("与用户") && !clean.startsWith("和用户")
        return when {
            clean.contains("关系阶段") || clean.contains("恋爱阶段") || clean.contains("感情阶段") -> "当前关系阶段"
            clean.contains("称呼") || clean.contains("昵称") || clean.contains("外号") -> "专属称呼"
            clean.contains("居住") || clean.contains("同居") || clean.contains("异地") || clean.contains("见面状态") -> "当前居住与见面状态"
            clean.contains("近况") || clean.contains("工作状态") || clean.contains("生活状态") -> "用户当前生活近况"
            clean.contains("暗号") -> "当前联络暗号"
            clean.contains("据点") || clean.contains("藏身") || clean.contains("落脚") -> "当前藏身据点"
            clean.contains("伪装") || clean.contains("造型") || clean.contains("假发") -> "当前伪装造型"
            (clean.contains("立场") || clean.contains("阵营")) && !hasTargetPrefix -> "当前阵营立场"
            hasTargetPrefix && clean.startsWith("对") &&
                (clean.contains("立场") || clean.contains("阵营") || clean.contains("关系") || clean.contains("态度")) -> "关系:$clean"
            else -> clean
        }
    }

    /** 判断两个非空槽名在规范化后是否指向同一唯一状态槽。 */
    fun matches(left: String, right: String): Boolean {
        val name = normalize(left)
        return name.isNotEmpty() && name == normalize(right)
    }

    /** 仅无实时状态槽位的普通记忆允许置顶；带 `slotKey` 的实时状态由专属通道注入，不允许常驻置顶（FL-36）。 */
    fun pinAllowed(slotKey: String): Boolean = normalize(slotKey).isEmpty()

    /**
     * 校验基于快照 [snapshot] 异步抽取出的记忆变更集 [changes] 是否可安全合入当前最新记忆列表 [current]。
     */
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
            // 用户手动置顶的常驻核心记忆绝不允许 AI 提炼更新覆写或解除置顶（FL-36）。
            if (original != null && (original.isPinned || !original.isMutableStateCategory)) return false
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

    /** 消解重导入角色快照中撞槽的历史记忆条目：按更新时间保留最新占有者的 `slotKey`，其余清空槽键转为普通记忆保留。 */
    fun forSnapshot(memories: List<CharacterMemoryEntry>): List<CharacterMemoryEntry> {
        val claimed = HashSet<String>()
        val newestFirst = memories.sortedWith(compareByDescending<CharacterMemoryEntry> { it.updatedAt }
            .thenByDescending { it.createdAt }.thenByDescending { it.id })
        return newestFirst.map { entry ->
            val key = normalize(entry.slotKey)
            if (key.isNotBlank() && !claimed.add(key)) entry.copy(slotKey = "") else entry
        }.asReversed()
    }

    /** 查找指定角色当前持有目标槽位 [key] 的最新一条记忆记录。 */
    fun owner(memories: List<CharacterMemoryEntry>, characterId: String, key: String): CharacterMemoryEntry? =
        memories.asSequence().filter { it.characterId == characterId && matches(it.slotKey, key) }
            .maxWithOrNull(compareBy<CharacterMemoryEntry> { it.updatedAt }.thenBy { it.createdAt }.thenBy { it.id })
}
