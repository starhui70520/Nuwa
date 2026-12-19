package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 角色知识三层检索预算与短追问直击（`KnowledgeRetrieval`，FL-48）纯 JVM 回归测试。
 *
 * - 模块职责：验证短追问/停用词使 `queryTerms` 为空时，非置顶记忆仍按最近对话关键词直击唤醒；
 *   Tier-1 常驻世界书与置顶记忆受 60–65% 子预算约束，长篇置顶内容不再饿死实时状态槽与动态关键词召回。
 */
class KnowledgeRetrievalAuditTest {
    private fun lore(id: String, title: String, content: String, keywords: List<String> = emptyList(), mode: LoreActivationMode) =
        WorldbookEntry(
            id = id, groupId = "g", title = title, content = content, keywords = keywords,
            activationMode = mode, visibilityScope = LoreVisibilityScope.ALL_CHARACTERS,
        )

    /** 短追问/停用词不产生 queryTerms，但近期对话命中关键词的非置顶记忆仍必须被唤醒（旧实现直接跳过整段关键词直击）。 */
    @Test
    fun shortFollowUpStillWakesNonPinnedMemoryByKeywordFromRecentContext() {
        val target = CharacterMemoryEntry(
            id = "m-continue", characterId = "c-1", content = "她答应过无论多晚都会等他回家",
            keywords = listOf("继续"), category = "偏好", isPinned = false,
        )
        val unrelated = CharacterMemoryEntry(
            id = "m-beach", characterId = "c-1", content = "她很喜欢在海边看日落",
            keywords = listOf("海边"), category = "偏好", isPinned = false,
        )
        val character = CharacterCard(id = "c-1", name = "小雨", persona = "", memories = listOf(target, unrelated))

        // "嗯？" 无有效检索词；"继续" 属于停用词，extractKnowledgeTerms 为空，旧实现会整段跳过关键词直击
        val fromRecent = KnowledgeRetrieval.retrieveKnowledge(
            queryText = "嗯？", recentContextText = "用户：继续往下说吧", forCharacter = character,
        )
        assertTrue("短追问应凭最近对话关键词唤醒非置顶记忆", fromRecent.recalledMemories.any { it.id == target.id })
        assertFalse(fromRecent.recalledMemories.any { it.id == unrelated.id })

        val fromShortQuery = KnowledgeRetrieval.retrieveKnowledge(queryText = "继续", forCharacter = character)
        assertTrue("停用词短句本身命中的记忆关键词也必须唤醒", fromShortQuery.recalledMemories.any { it.id == target.id })
    }

    /**
     * 4 条长篇常驻世界书 + 置顶记忆若不受限会吃光 2800 Token：新实现仅允许 Tier-1 占用 62%，
     * 并保证全部 8 个实时状态槽与关键词动态设定/非置顶记忆均能获得预算。
     */
    @Test
    fun tier1SubBudgetKeepsActiveStateSlotsAndDynamicRecallAlive() {
        val pinnedLore = (0 until 4).map { i ->
            lore("pinned-$i", "常驻规则$i", "规则".repeat(450), mode = LoreActivationMode.ALWAYS)
        }
        val pinnedMemories = (0 until 2).map { i ->
            CharacterMemoryEntry(
                id = "pinned-mem-$i", characterId = "c-2", content = "珍视".repeat(200),
                category = "偏好", isPinned = true, createdAt = 10L + i, updatedAt = 10L + i,
            )
        }
        val activeStates = (0 until 8).map { i ->
            CharacterMemoryEntry(
                id = "state-$i", characterId = "c-2", content = "当前".repeat(40),
                category = "状态", slotKey = "状态槽$i", isPinned = false,
                createdAt = 100L + i, updatedAt = 100L + i,
            )
        }
        val dynamicMemory = CharacterMemoryEntry(
            id = "dynamic-mem", characterId = "c-2", content = "她答应过无论多晚都会等他回家",
            keywords = listOf("继续"), category = "偏好", isPinned = false,
        )
        val dynamicLore = lore("dynamic-lore", "暗号提示", "继续时提及的暗号是玄武", keywords = listOf("继续"), mode = LoreActivationMode.KEYWORD)
        val character = CharacterCard(
            id = "c-2", name = "小雨", persona = "",
            memories = pinnedMemories + activeStates + dynamicMemory,
        )
        val result = KnowledgeRetrieval.retrieveKnowledge(
            queryText = "嗯？",
            recentContextText = "用户：继续",
            groupEntries = pinnedLore + dynamicLore,
            forCharacter = character,
            maxTokenBudget = 2_800,
        )
        // Tier-1 被 62% 子预算限制：4 条长篇常驻规则只剩 2 条可入，置顶记忆 2 条均入
        assertEquals("长篇常驻世界书不得超过 Tier-1 子预算", 2, result.pinnedLore.size)
        assertEquals(2, result.pinnedMemories.size)
        // 实时状态槽全部 8 个获得保底预算（旧实现只剩 3 个甚至更少）
        assertEquals(8, result.activeStateMemories.size)
        // 动态关键词世界书与关键词直击唤醒的非置顶记忆都能拿到预算
        assertTrue("动态关键词设定不得被常驻内容饿死", result.triggeredLore.any { it.id == "dynamic-lore" })
        assertTrue("非置顶记忆关键词直击不得被常驻内容饿死", result.recalledMemories.any { it.id == "dynamic-mem" })
    }
}
