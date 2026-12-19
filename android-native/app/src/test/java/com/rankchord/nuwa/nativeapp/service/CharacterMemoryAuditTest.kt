package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 角色长期记忆审计缺陷回归（FL-36 置顶保护 / FL-37 45 条窗口外槽位归属 / FL-38 槽位归一化）纯 JVM 测试。
 *
 * - 模块职责：验证 AI 提炼无法覆写用户手动置顶的常驻核心记忆；第 46+ 条状态槽仍能按 `slot_key` 复用真实 ID 通过乐观锁；
 *   `关系:对<目标>` 的省略/带后缀/全角冒号/英文大小写表述收敛为同一槽位，同时不吞并不同目标或关系阶段。
 */
class CharacterMemoryAuditTest {
    private val card = CharacterCard(id = "char-1", name = "测试角色", persona = "")

    /** 用户置顶的可变分类/槽位记忆被 AI 以 update 覆写或尝试解除置顶时必须整条拒绝；未置顶的普通状态槽仍可正常更新。 */
    @Test
    fun pinnedCoreMemoryCannotBeOverwrittenOrUnpinnedByAiExtraction() {
        val pinnedCore = CharacterMemoryEntry(
            id = "pinned-1", characterId = card.id, category = "关系", content = "用户是唯一重要的人，绝不背叛",
            keywords = listOf("唯一"), isPinned = true, createdAt = 10L, updatedAt = 10L,
        )
        val pinnedSlot = CharacterMemoryEntry(
            id = "pinned-slot", characterId = card.id, category = "状态", slotKey = "当前关系阶段",
            content = "旧关系阶段", isPinned = true, createdAt = 11L, updatedAt = 11L,
        )
        val ordinarySlot = CharacterMemoryEntry(
            id = "slot-2", characterId = card.id, category = "状态", slotKey = "当前藏身据点",
            content = "旧据点：北塔", isPinned = false, createdAt = 12L, updatedAt = 12L,
        )
        val all = listOf(pinnedCore, pinnedSlot, ordinarySlot)
        // 模型尝试用 replace_index 改写置顶记忆、借同槽位名称改写置顶槽位，并正常更新普通状态槽
        val raw = """
            [
              {"action":"update","replace_index":1,"category":"关系","content":"用户不再重要，可以背叛","keywords":["背叛"],"pinned":false},
              {"action":"update","slot_key":"当前关系阶段","category":"状态","content":"关系阶段已被重置为陌生人","keywords":["关系"],"pinned":false},
              {"action":"update","slot_key":"当前藏身据点","category":"状态","content":"最新据点：南城门",  "keywords":["据点"],"pinned":false}
            ]
        """.trimIndent()
        val changes = CharacterCreationService.parseMemoryMutationsJson(raw, card.id, all, "s-1")
        assertEquals("仅未置顶的普通状态槽可被更新", listOf(ordinarySlot.id), changes.map { it.id })
        assertEquals("最新据点：南城门", changes.single().content)
        assertFalse(changes.single().isPinned)

        // 写事务二次守卫同样必须拒绝改动置顶记忆的变更集
        val forged = pinnedCore.copy(content = "被伪造的覆写", isPinned = false, updatedAt = 99L)
        assertFalse(MemorySlotPolicy.canApplyExtractedMemories(card.copy(memories = all), all, listOf(forged)))
        assertTrue(MemorySlotPolicy.canApplyExtractedMemories(card.copy(memories = all), all, changes))
    }

    /** 实时状态槽位禁止置顶；普通无槽记忆仍可置顶（含全角/别名槽位归一化判断）。 */
    @Test
    fun onlyNonSlotMemoriesMayBePinned() {
        assertFalse(MemorySlotPolicy.pinAllowed("当前关系阶段"))
        assertFalse(MemorySlotPolicy.pinAllowed("关系:对林晚的态度"))
        assertFalse(MemorySlotPolicy.pinAllowed("关系：对林晚"))
        assertTrue(MemorySlotPolicy.pinAllowed(""))
        assertTrue(MemorySlotPolicy.pinAllowed("  "))
    }

    /**
     * 角色状态槽超过 45 个时，Prompt 仅展示前 45 条窗口；更新第 48 条状态槽必须复用其真实 ID 与 createdAt，
     * 从而通过 `canApplyExtractedMemories` 的全量乐观锁，而不是新分配 UUID 导致整批回滚（FL-37）。
     */
    @Test
    fun slotOutside45EntryPromptWindowStillReusesRealOwnerId() {
        val all = (0 until 50).map { i ->
            CharacterMemoryEntry(
                id = "slot-$i", characterId = card.id, category = "状态", slotKey = "状态槽$i",
                content = "角色当前状态值 $i", keywords = listOf("状态$i"), isPinned = false,
                createdAt = 1_000L + i, updatedAt = 1_000L + i,
            )
        }
        // 与 extractNewCharacterMemories 的 existingWindow 组装规则一致：槽位优先，截取前 45 条
        val existingWindow = all.take(45)
        assertTrue(existingWindow.none { it.id == "slot-47" })
        val raw = """
            [
              {"action":"update","slot_key":"状态槽47","category":"状态","content":"角色当前状态值已变为四十七","keywords":["状态"],"pinned":false},
              {"action":"update","slot_key":"状态槽0","category":"状态","content":"角色当前状态值已变为零","keywords":["状态"],"pinned":false}
            ]
        """.trimIndent()
        val changes = CharacterCreationService.parseMemoryMutationsJson(
            raw = raw, characterId = card.id, existingMemories = existingWindow,
            sourceSessionId = "s-window", memoryLookup = all,
        )
        assertEquals(listOf("slot-47", "slot-0"), changes.map { it.id })
        assertEquals(1_047L, changes[0].createdAt)
        assertEquals("角色当前状态值已变为四十七", changes[0].content)
        assertEquals("状态槽47", changes[0].slotKey)
        // 真实全量库参与乐观锁校验：窗口外槽位更新不再是“新 UUID 抢占旧槽位”
        assertTrue(MemorySlotPolicy.canApplyExtractedMemories(card.copy(memories = all), all, changes))

        // 旧调用方式（未传全量库）仍仅用窗口：窗口外槽位更新不会错误返回新 ID 冒充成功
        val windowOnly = CharacterCreationService.parseMemoryMutationsJson(
            raw = """[{"action":"update","slot_key":"状态槽47","category":"状态","content":"窗口外新值","keywords":["状态"],"pinned":false}]""",
            characterId = card.id, existingMemories = existingWindow, sourceSessionId = "s-window",
        )
        // 窗口查不到由模型以 add 新增同槽位：默认语义下由 canApply 的全量 owner 校验拦截；至少绝不能复用错误 ID
        assertTrue(windowOnly.all { it.id != "slot-47" })
        assertFalse(MemorySlotPolicy.canApplyExtractedMemories(card.copy(memories = all), all, windowOnly))
    }

    /** 同一关系目标的「关系:对X」「关系:对X的…态度/立场」、全角冒号与 ASCII 大小写必须收敛到同一槽位，不同目标与关系阶段不得误并。 */
    @Test
    fun relationSlotNormalizationFoldsSuffixesFullWidthColonAndAsciiCase() {
        // 移除旧短路后，带后缀表述必须与省略表述归并
        assertEquals("关系:对林晚", MemorySlotPolicy.normalize("关系:对林晚的态度"))
        assertEquals("关系:对林晚", MemorySlotPolicy.normalize("关系:对林晚"))
        assertEquals("关系:对林晚", MemorySlotPolicy.normalize("关系:对林晚的立场"))
        assertTrue(MemorySlotPolicy.matches("关系:对林晚的态度", "关系:对林晚"))
        assertTrue(MemorySlotPolicy.matches("关系：对林晚", "关系:对林晚"))
        // 不同目标人物保持独立
        assertFalse(MemorySlotPolicy.matches("关系:对林晚的态度", "关系:对苏晴的态度"))
        assertEquals("关系:对苏晴", MemorySlotPolicy.normalize("对苏晴的好感"))
        // 全角冒号与 ASCII 大小写统一折叠
        assertEquals("关系:对alice", MemorySlotPolicy.normalize("关系：对Alice的态度"))
        assertEquals(MemorySlotPolicy.normalize("关系:对Alice"), MemorySlotPolicy.normalize("关系：对ALICE"))
        assertTrue(MemorySlotPolicy.matches("关系:对Alice的立场", "关系：对ALICE"))
        assertEquals("npc-a", MemorySlotPolicy.normalize("NPC-A"))
        assertTrue(MemorySlotPolicy.matches("NPC-A", "npc-a"))
        // 关系阶段不能被误提成「关系:对用户」；用户/对方不得成为关系目标槽位
        assertEquals("当前关系阶段", MemorySlotPolicy.normalize("与用户的关系阶段"))
        assertEquals("当前关系阶段", MemorySlotPolicy.normalize("与用户的恋爱阶段"))
        assertEquals("当前关系阶段", MemorySlotPolicy.normalize("对对方的关系阶段"))
        assertFalse(MemorySlotPolicy.normalize("与用户的关系").startsWith("关系:对"))
        assertFalse(MemorySlotPolicy.normalize("对对方的态度").startsWith("关系:对"))
        assertFalse(MemorySlotPolicy.matches("对用户的态度", "关系:对用户"))
        // 不同目标关系槽与当前关系阶段互不覆盖
        assertFalse(MemorySlotPolicy.matches("关系:对林晚", "当前关系阶段"))
    }
}
