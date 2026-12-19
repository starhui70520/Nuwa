package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.StudioPackagePayload
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import org.junit.Assert.*
import org.junit.Test

/**
 * 创作工坊包导入规划器（`StudioImportPlan`）与混合知识检索过滤（`KnowledgeRetrieval`）单元测试。
 *
 * - 模块职责：验证 `StudioImportPlan.build` 在定向导入已有企划时的外键（角色 ID、记忆 ID、世界书 `groupId` 与 `allowedCharacterIds`）一次性重写与幂等去重、
 *   本机全量自备份恢复的头像保留与开放阵容（空 `characterIds`）语义、多企划/失效目标防误导，以及 `KnowledgeRetrieval` FTS 稀疏页外的手动/导演机密词条过滤。
 * - 调用链与依赖：被 `ChatViewModel` 导入工坊 JSON 包及角色/导演对话前检索关联世界书时调用。
 * - 核心约束：
 *   1. 将外部包定向导入指定企划（`targetGroupId`）时，若角色 ID 与本地冲突则派生新确定性 ID、剥离不可信外部 `avatarUri`，并同步改写其记忆与世界书白名单外键；重复导入同一外部包必须幂等产出空变更集。
 *   2. 企划 `characterIds` 为空代表「开放全角色库可用」，定向导入角色时不得破坏该开放属性；将多企划全量备份传给单企划定向导入或目标企划已删除时必须报错拦截，严禁静默降级为全量覆盖恢复。
 *   3. `KnowledgeRetrieval.retrieveKnowledge` 即使在 FTS 召回集包含 `MANUAL_ONLY` 或 `DIRECTOR_ONLY` 词条且同组存在大量普通词条时，仍须严格剔除越权词条并找回跨组有效匹配。
 */
class StudioImportPlanTest {
    private val card = CharacterCard(id = "c", name = "老角色", persona = "原设定", avatarUri = "local",
        memories = listOf(CharacterMemoryEntry(id = "m", characterId = "c", content = "原文")))
    private val project = CreationGroup(id = "g", name = "本地", description = "不覆盖", characterIds = listOf(card.id))
    private val entry = WorldbookEntry(id = "l", groupId = "other", title = "旧", content = "本地")
    private val foreign = StudioPackagePayload(
        group = project.copy(id = "foreign", name = "新", description = ""),
        characters = listOf(card.copy(name = "外来", avatarUri = "ignored")),
        worldbook = listOf(entry.copy(groupId = "foreign", allowedCharacterIds = listOf(card.id),
            visibilityScope = LoreVisibilityScope.SPECIFIC_CHARACTERS, title = "新")),
    )

    /**
     * 验证将主键冲突的外部企划包定向导入本地企划 `"g"` 时，重写角色/记忆/世界书关联外键、清除外部 `avatarUri`、保留原企划名称描述，且二次重复导入完全幂等。
     */
    @Test fun targetedImportRewritesAllForeignKeysOnlyOnce() {
        val plan = StudioImportPlan.build(foreign, "g", listOf(card), listOf(project), listOf(entry))
        val second = plan.characters.single()
        assertNotEquals(card.id, second.id)
        assertNull(second.avatarUri)
        assertNotEquals(card.memories.single().id, second.memories.single().id)
        assertEquals(second.id, second.memories.single().characterId)
        val updated = plan.groups.single()
        assertEquals(listOf(card.id, second.id), updated.characterIds)
        assertEquals(project.copy(characterIds = updated.characterIds, updatedAt = updated.updatedAt), updated)
        assertNotEquals(entry.id, plan.entries.single().id)
        assertEquals(listOf(second.id), plan.entries.single().allowedCharacterIds)
        assertEquals("g", plan.entries.single().groupId)
        val retry = StudioImportPlan.build(foreign, "g", listOf(card, second), listOf(updated), listOf(entry) + plan.entries)
        assertTrue(retry.groups.isEmpty() && retry.characters.isEmpty() && retry.entries.isEmpty())
    }

    /**
     * 验证本机全量备份自恢复识别既有实体不产生重复克隆，且向空 `characterIds`（全库开放模式）的企划定向导入角色时不篡改其空名单语义。
     */
    @Test fun localSelfRestorePreservesAvatarAndEmptyRosterMeansWholeLibrary() {
        val backup = StudioPackageCodec.exportAllStudioDataJson(listOf(project), listOf(card), emptyMap())
        val payload = StudioPackageCodec.importProjectOrWorldbookJson(backup)!!
        val plan = StudioImportPlan.build(payload, null, listOf(card), listOf(project), emptyList())
        assertTrue(plan.characters.isEmpty() && plan.groups.isEmpty())
        val open = project.copy(characterIds = emptyList())
        assertTrue(StudioImportPlan.build(foreign, "g", listOf(card), listOf(open), emptyList()).groups.isEmpty())
    }

    /**
     * 验证携带多企划列表的备份包指定单企划目标、或指定的目标企划 ID 不存在时直接抛错，绝不滑落到全量导入分支。
     */
    @Test fun wrongTargetAndMultipleProjectsNeverFallThroughToMassRestore() {
        val other = foreign.copy(groups = listOf(project))
        for (test in listOf(other to "g", foreign to "deleted")) {
            assertTrue(runCatching {
                StudioImportPlan.build(test.first, test.second, listOf(card), listOf(project), emptyList())
            }.isFailure)
        }
    }

    /**
     * 验证纯世界书数组格式的社区词条包自动生成稳定的宿主企划 ID 与词条 ID，无悬空 `groupId`，且重复导入零冗余新增。
     */
    @Test fun repeatedCommunityImportHasStableIdentitiesAndNoDanglingWorldbook() {
        val text = """[{"content":"欢迎","title":"开场"}]"""
        val one = StudioPackageCodec.importProjectOrWorldbookJson(text)!!
        val two = StudioPackageCodec.importProjectOrWorldbookJson(text)!!
        assertEquals(one.group?.id, one.worldbook.single().groupId)
        assertEquals(one.worldbook.single().id, two.worldbook.single().id)
        val retry = StudioImportPlan.build(two, null, emptyList(), listOf(one.group!!), one.worldbook)
        assertTrue(retry.groups.isEmpty() && retry.entries.isEmpty())
    }

    /**
     * 验证 `KnowledgeRetrieval.retrieveKnowledge` 在检索角色知识时自动跳过 `MANUAL_ONLY` 与 `DIRECTOR_ONLY` 组，在稀疏 FTS 结果之外保住真实匹配项，且导演视角同样不自动触发 `MANUAL_ONLY` 词条。
     */
    @Test fun filtersManualSecretsAndKeepsMatchesOutsideASparseFtsPage() {
        val others = (1..40).map {
            entry.copy(id = "e$it", title = "题名$it", groupId = "first", content = if (it == 1) "pine" else "trees")
        }
        val match = entry.copy(id = "match", groupId = "second", content = "pine forest valley")
        val manual = match.copy(id = "manual", activationMode = LoreActivationMode.MANUAL_ONLY, groupId = "manual")
        val secret = match.copy(id = "secret", visibilityScope = LoreVisibilityScope.DIRECTOR_ONLY, groupId = "hidden")
        val result = KnowledgeRetrieval.retrieveKnowledge("pine forest valley", forCharacter = card,
            groupEntries = others + listOf(match, manual, secret)) { _, projects, _ ->
            assertEquals(setOf("first", "second"), projects)
            setOf("e1", "manual", "secret") to emptySet()
        }
        assertEquals("match", result.ftsRecalledLore.first().id)
        assertTrue(result.ftsRecalledLore.none { it.id in setOf("secret", "manual") })
        val director = KnowledgeRetrieval.retrieveKnowledge("pine forest valley", groupEntries = listOf(manual))
        assertTrue(director.ftsRecalledLore.isEmpty() && director.triggeredLore.isEmpty())
    }
}
