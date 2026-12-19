package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import java.util.UUID

/**
 * 模块职责：单次世界书词条创建/编辑会话的不可变表单草稿快照与领域实体转换器。
 * 调用链与依赖：由世界书编辑抽屉 UI 状态持有，独立于底层背后可能发生切换的当前可见项目标签页。
 * 核心约束与容错边界：构造时强校验既有词条 `original` 的 `groupId` 与 `id` 必须与草稿绑定值完全一致，防止跨项目串改主键；[toEntry] 要求标题与正文均非空白（[ready]），并对分隔符切分出的触发关键词去空清洗。
 */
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

    /** 标题与设定正文均非空白时允许提交保存。 */
    val ready: Boolean get() = title.isNotBlank() && content.isNotBlank()

    /** 将已就绪的表单草稿转换为持久化的 [WorldbookEntry] 领域对象。 */
    fun toEntry(): WorldbookEntry {
        check(ready)
        return WorldbookEntry(
            id = id,
            createdAt = createdAt,
            groupId = groupId,
            title = title.trim(),
            category = category.trim().ifEmpty { "设定" },
            content = content.trim(),
            // 只按标点与换行切开。空格留在词内，避免把 "Night City" 拆成两个触发词。
            keywords = keywordsRaw.split(Regex("""[,，;；、/／｜|\r\n]+""")).map { it.trim() }.filter { it.isNotEmpty() },
            activationMode = activation,
            visibilityScope = visibility,
            allowedCharacterIds = allowedChars.toList(),
            priority = priority,
            enabled = enabled,
        )
    }
}
