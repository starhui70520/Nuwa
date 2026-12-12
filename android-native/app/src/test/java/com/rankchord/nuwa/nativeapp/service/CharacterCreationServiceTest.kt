package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CharacterCreationServiceTest {

    @Test
    fun extractCharacterCalls_parsesMultiCharacterDirectivesAndPreText() {
        val raw = """
            夜雨敲打着客栈窗棂，烛火微晃。
            <call_character name="沈清河">
            <knowledge>客栈二楼出现半枚玄铁鱼符，死者无外伤。</knowledge>
            <prompt>苏晚晴把玄铁鱼符推到你面前，问你认不认识此物，你如何回应？</prompt>
            </call_character>
            <call_character name="苏晚晴">
            <knowledge>你刚在暗格里搜出玄铁鱼符，怀疑与不良帅旧部有关。</knowledge>
            <prompt>盯着沈清河的神色变化，追问一句。</prompt>
            </call_character>
        """.trimIndent()

        val (preText, calls) = CharacterCreationService.extractCharacterCalls(raw)
        assertEquals("夜雨敲打着客栈窗棂，烛火微晃。", preText)
        assertEquals(2, calls.size)
        assertEquals("沈清河", calls[0].characterName)
        assertEquals("客栈二楼出现半枚玄铁鱼符，死者无外伤。", calls[0].injectedKnowledge)
        assertTrue(calls[0].promptToCharacter.contains("玄铁鱼符"))
        assertEquals("苏晚晴", calls[1].characterName)
    }

    @Test
    fun visibleDirectorStreamPrefix_hidesPartialAndCompleteCallTagsDuringLiveStreaming() {
        assertEquals("风雪渐急。", CharacterCreationService.visibleDirectorStreamPrefix("风雪渐急。<call_char"))
        assertEquals("风雪渐急。", CharacterCreationService.visibleDirectorStreamPrefix("风雪渐急。<"))
        assertEquals(
            "风雪渐急。",
            CharacterCreationService.visibleDirectorStreamPrefix("风雪渐急。\n<call_character name=\"沈清河\"><prompt>你好</prompt>")
        )
        // Normal comparison expressions that do not prefix `<call_character` remain visible
        assertEquals("战力评估 a < b 成立", CharacterCreationService.visibleDirectorStreamPrefix("战力评估 a < b 成立"))
    }

    @Test
    fun shouldCutoverToCharacterExecution_waitsForSecondCallTagAndCutsHallucinatedProse() {
        val firstClosedStartingSecond = """
            <call_character name="沈清河"><prompt>问话</prompt></call_character>
            <call_char
        """.trimIndent()
        assertFalse(CharacterCreationService.shouldCutoverToCharacterExecution(firstClosedStartingSecond))

        val driftedIntoHallucinatedReply = """
            <call_character name="沈清河"><prompt>问话</prompt></call_character>
            沈清河微微眯起眼，正欲开口替自己辩解几句，忽然听见楼下传来脚步声……
        """.trimIndent()
        assertTrue(CharacterCreationService.shouldCutoverToCharacterExecution(driftedIntoHallucinatedReply))
    }

    @Test
    fun matchCharacterInCast_matchesExactNameAliasAndQuotes() {
        val cast = listOf(
            CharacterCard(
                id = "c1",
                name = "沈清河",
                aliases = listOf("沈少卿", "清河"),
                avatarPreset = CharacterAvatarPreset.INK_SWORD,
                personality = "冷峻克制",
                persona = "前大理寺少卿",
            ),
            CharacterCard(
                id = "c2",
                name = "苏晚晴",
                aliases = listOf("苏捕头"),
                avatarPreset = CharacterAvatarPreset.CRIMSON_CROWN,
                personality = "果决敏锐",
                persona = "不良人统领",
            ),
        )

        assertEquals("c1", CharacterCreationService.matchCharacterInCast("「沈少卿」", cast)?.id)
        assertEquals("c2", CharacterCreationService.matchCharacterInCast("苏晚晴", cast)?.id)
        assertNull(CharacterCreationService.matchCharacterInCast("无名路人", cast))
    }

    @Test
    fun worldbookVisibilityScope_enforcesInformationFogBetweenDirectorAndCharacters() {
        val publicLore = WorldbookEntry(
            id = "w1",
            groupId = "g1",
            title = "长安宵禁令",
            content = "戌时三刻起坊门落锁",
            activationMode = LoreActivationMode.ALWAYS,
            visibilityScope = LoreVisibilityScope.ALL_CHARACTERS,
        )
        val shenSecret = WorldbookEntry(
            id = "w2",
            groupId = "g1",
            title = "玄铁鱼符暗记",
            content = "唯沈清河认得鱼符内侧刻痕",
            activationMode = LoreActivationMode.KEYWORD,
            visibilityScope = LoreVisibilityScope.SPECIFIC_CHARACTERS,
            allowedCharacterIds = listOf("c_shen"),
        )
        val directorOnly = WorldbookEntry(
            id = "w3",
            groupId = "g1",
            title = "幕后真凶底牌",
            content = "掌柜实为前朝暗桩，两主角目前均不知情",
            activationMode = LoreActivationMode.KEYWORD,
            visibilityScope = LoreVisibilityScope.DIRECTOR_ONLY,
        )

        assertTrue(publicLore.isVisibleToCharacter("c_shen"))
        assertTrue(publicLore.isVisibleToCharacter("c_su"))

        assertTrue(shenSecret.isVisibleToCharacter("c_shen"))
        assertFalse(shenSecret.isVisibleToCharacter("c_su"))

        assertFalse(directorOnly.isVisibleToCharacter("c_shen"))
        assertFalse(directorOnly.isVisibleToCharacter("c_su"))
    }

    @Test
    fun parseExtractedMemoriesJson_parsesFencedJsonAndDeduplicates() {
        val rawJson = """
            ```json
            [
              {"content": "与苏晚晴约定三日后在怀远坊暗桩汇合", "keywords": ["怀远坊", "苏晚晴"], "pinned": true},
              {"content": "已知旧记忆条目", "keywords": ["旧记忆"], "pinned": false}
            ]
            ```
        """.trimIndent()

        val parsed = CharacterCreationService.parseExtractedMemoriesJson(
            raw = rawJson,
            characterId = "c_shen",
            existingContents = setOf("已知旧记忆条目"),
            sourceSessionId = "s_123",
        )
        assertEquals(1, parsed.size)
        assertEquals("与苏晚晴约定三日后在怀远坊暗桩汇合", parsed[0].content)
        assertEquals(listOf("怀远坊", "苏晚晴"), parsed[0].keywords)
        assertTrue(parsed[0].isPinned)
        assertEquals("s_123", parsed[0].sourceSessionId)
    }
}
