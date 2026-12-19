package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.KnowledgeRetrievalResult
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 导演系统提示词与当轮召回块的 `SPECIFIC_CHARACTERS` 授权名单渲染（FL-02）纯 JVM 回归测试。
 *
 * - 模块职责：验证导演视角下指定角色知情词条必须列出当前项目出场阵容里的真实角色名；授权名单均不在场或为空时显式标注全员不知情。
 * - 核心约束：绝不再输出笼统的「仅部分指定角色知情」/「仅特定角色知情」；群像续写降级分支虽不提供可调用角色清单，仍须正确解析名单。
 */
class DirectorLoreScopeTest {
    private val group = CreationGroup(id = "g", name = "群像企划")
    private val alpha = CharacterCard(id = "c-a", name = "甲", persona = "甲设定")
    private val beta = CharacterCard(id = "c-b", name = "乙", persona = "乙设定")
    private val gamma = CharacterCard(id = "c-g", name = "丙", persona = "丙设定")
    private val roster = listOf(alpha, beta, gamma)

    private fun specific(
        id: String,
        title: String,
        allowed: List<String>,
        mode: LoreActivationMode = LoreActivationMode.ALWAYS,
    ) = WorldbookEntry(
        id = id, groupId = group.id, title = title, content = "只有获授权者知晓的暗门线索",
        activationMode = mode, visibilityScope = LoreVisibilityScope.SPECIFIC_CHARACTERS, allowedCharacterIds = allowed,
    )

    private val directorOnly = WorldbookEntry(
        id = "l-secret", groupId = group.id, title = "幕后真相", content = "丙其实是卧底",
        activationMode = LoreActivationMode.ALWAYS, visibilityScope = LoreVisibilityScope.DIRECTOR_ONLY,
    )

    /** 系统提示词将指定角色词条解析为真实姓名并保留严格的「严禁向其余角色透露」警示，导演机密标注保持不变。 */
    @Test fun directorSystemPromptNamesAuthorizedCastForSpecificLore() {
        val lore = specific("l-ab", "密约", listOf(alpha.id, beta.id))
        val prompt = CharacterCreationService.buildCreationDirectorSystemPrompt(
            baseSystemPrompt = "基础系统提示",
            group = group,
            cast = roster,
            pinnedDirectorLore = listOf(lore, directorOnly),
        )
        assertTrue(prompt.contains("《密约》（仅限角色：甲、乙知情；严禁向其余角色透露）："))
        assertTrue(prompt.contains("《幕后真相》（仅导演主会话机密，角色不知情）："))
        assertFalse(prompt.contains("仅部分指定角色知情"))
        // 不得把授权名单之外的在场角色写进知情名单
        assertFalse(prompt.contains("甲、乙、丙知情"))
    }

    /** 授权名单与当前出场阵容无交集或为空时，必须显式标注「当前出场阵容均不知情」；仅部分在场时只列在场知情者。 */
    @Test fun directorSystemPromptMarksWholeCastUnknowingWhenNoAuthorizedCharacterOnStage() {
        val outsider = specific("l-x", "隔墙密语", listOf("c-offstage"))
        val emptyAllowed = specific("l-empty", "无名密约", emptyList())
        val partial = specific("l-partial", "半知密约", listOf(alpha.id, "c-offstage"))
        val prompt = CharacterCreationService.buildCreationDirectorSystemPrompt(
            baseSystemPrompt = "",
            group = group,
            cast = roster,
            pinnedDirectorLore = listOf(outsider, emptyAllowed, partial),
        )
        assertTrue(prompt.contains("《隔墙密语》（当前出场阵容均不知情；严禁向任何出场角色透露）："))
        assertTrue(prompt.contains("《无名密约》（当前出场阵容均不知情；严禁向任何出场角色透露）："))
        assertTrue(prompt.contains("《半知密约》（仅限角色：甲知情；严禁向其余角色透露）："))
        assertFalse(prompt.contains("仅部分指定角色知情"))
    }

    /** 群像续写降级分支（不暴露可调用角色接口清单）仍通过独立名单参数正确渲染知情角色姓名。 */
    @Test fun continuationFallbackKeepsRoleNamesWithoutExposingCallableRoster() {
        val lore = specific("l-ab", "密约", listOf(alpha.id, beta.id))
        val prompt = CharacterCreationService.buildCreationDirectorSystemPrompt(
            baseSystemPrompt = "",
            group = group,
            cast = emptyList(),
            pinnedDirectorLore = listOf(lore),
            rosterForNames = roster,
        )
        assertTrue(prompt.contains("《密约》（仅限角色：甲、乙知情；严禁向其余角色透露）："))
        assertFalse(prompt.contains("角色对话接口调用协议"))
        assertFalse(prompt.contains("仅部分指定角色知情"))
    }

    /** 当轮 `<worldbook_recalled_context>` 召回块同样按授权名单渲染角色名，并覆盖空名单/全员不在场与缺省名单场景。 */
    @Test fun dynamicRecallPrefixNamesAuthorizedCastAndNeverUsesVagueSpecificTag() {
        val lore = specific("l-ab", "密约", listOf(alpha.id, beta.id), mode = LoreActivationMode.KEYWORD)
        val retrieval = KnowledgeRetrievalResult(triggeredLore = listOf(lore, directorOnly))

        val named = CharacterCreationService.buildDirectorTurnKnowledgePrefix(retrieval, rosterForNames = roster)
        assertTrue(named.contains("《密约》 [仅限角色：甲、乙知情；严禁向其余角色透露]："))
        assertTrue(named.contains("《幕后真相》 [导演隐藏机密·勿直接透传给不知情角色]："))
        assertFalse(named.contains("[仅特定角色知情]"))

        val unknowing = CharacterCreationService.buildDirectorTurnKnowledgePrefix(retrieval, rosterForNames = listOf(gamma))
        assertTrue(unknowing.contains("《密约》 [当前出场阵容均不知情；严禁向任何出场角色透露]："))

        // 旧调用点未传名单时也绝不能退回笼统的「仅特定角色知情」表述
        val noRoster = CharacterCreationService.buildDirectorTurnKnowledgePrefix(retrieval)
        assertTrue(noRoster.contains("《密约》 [当前出场阵容均不知情；严禁向任何出场角色透露]："))
        assertFalse(noRoster.contains("[仅特定角色知情]"))
    }
}
