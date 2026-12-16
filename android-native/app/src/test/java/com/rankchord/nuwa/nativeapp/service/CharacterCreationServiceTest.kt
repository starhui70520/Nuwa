package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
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

    @Test
    fun extractedUpdatesRequireConsistentOwnerSlotAndUnchangedSnapshot() {
        val state = CharacterMemoryEntry(id = "one", characterId = "c", category = "状态", slotKey = "专属称呼", content = "旧的称呼")
        val preference = CharacterMemoryEntry(id = "two", characterId = "c", category = "偏好", content = "喜欢蓝色")
        val memories = listOf(state, preference)
        val card = com.rankchord.nuwa.nativeapp.model.CharacterCard(id = "c", name = "test", persona = "", memories = memories)
        fun parse(index: Int, slot: String) = CharacterCreationService.parseMemoryMutationsJson(
            """[{"action":"update","replace_index":$index,"slot_key":"$slot","category":"状态","content":"新的称呼"}]""",
            card.id, memories, "chat",
        )
        assertTrue(parse(2, "专属称呼").isEmpty())
        assertTrue(parse(2, "新槽位").isEmpty())
        assertTrue(parse(1, "当前联络暗号").isEmpty())
        val valid = parse(1, "昵称")
        assertEquals(state.id, valid.single().id)
        fun accepts(entries: List<CharacterMemoryEntry>, change: CharacterMemoryEntry) =
            CharacterCreationService.canApplyExtractedMemories(card, entries, listOf(change))
        assertTrue(accepts(memories, valid.single()))
        assertFalse(accepts(memories, valid.single().copy(id = preference.id)))
        assertFalse(accepts(memories, valid.single().copy(characterId = "other")))
        assertFalse(accepts(listOf(state.copy(content = "手动修改"), preference), valid.single()))
    }

    @Test
    fun parseMemoryMutationsJson_updatesOutdatedMemoryInPlaceAndCategorizesNewOnes() {
        val existing = listOf(
            CharacterMemoryEntry(
                id = "mem_old_1",
                characterId = "eom_char_hisui",
                category = "关系",
                content = "认为母亲朝绯欺骗了自己，对她冷漠抗拒",
                keywords = listOf("朝绯", "谎言"),
                isPinned = false,
                createdAt = 1000L,
                updatedAt = 1000L,
            ),
        )
        val raw = """
            [
              {"action":"update","replace_index":1,"category":"关系","content":"已与养母朝绯解开心结，得知隐瞒收养是为保护自己","keywords":["朝绯","收养","和解"],"pinned":true},
              {"action":"add","category":"事件","content":"主动交出掌机让高坂忧人击碎以解除使徒权能","keywords":["掌机","神器","忧人"],"pinned":false}
            ]
        """.trimIndent()

        val mutations = CharacterCreationService.parseMemoryMutationsJson(
            raw = raw,
            characterId = "eom_char_hisui",
            existingMemories = existing,
            sourceSessionId = "sess_1",
        )
        assertEquals(2, mutations.size)
        // First item MUST overwrite `mem_old_1` in place while preserving original createdAt
        assertEquals("mem_old_1", mutations[0].id)
        assertEquals(1000L, mutations[0].createdAt)
        assertEquals("关系", mutations[0].category)
        assertTrue(mutations[0].isPinned)
        assertTrue(mutations[0].content.contains("解开心结"))
        // Second item is a fresh categorized entry
        assertEquals("事件", mutations[1].category)
        assertFalse(mutations[1].isPinned)
    }

    @Test
    fun parseMemoryMutationsJson_blocksImmutableEventErosionAndOverwritesMutableSlotKey() {
        val existing = listOf(
            CharacterMemoryEntry(
                id = "mem_event_immutable",
                characterId = "eom_char_sakuya",
                category = "事件",
                slotKey = "",
                content = "把圆香托付的黄铜老式钥匙配蓝白格子挂绳缝进了书包夹层",
                keywords = listOf("黄铜钥匙", "蓝白格子挂绳"),
                isPinned = false,
                createdAt = 1000L,
            ),
            CharacterMemoryEntry(
                id = "mem_slot_cipher",
                characterId = "eom_char_yuto",
                category = "秘密",
                slotKey = "当前联络暗号",
                content = "联络暗号为「霜叶」（旧暗号青鸟已作废）",
                keywords = listOf("暗号", "霜叶"),
                isPinned = false,
                createdAt = 2000L,
            ),
        )
        // Model tries to repeatedly overwrite immutable event #1 (MUST BE REJECTED!) AND updates slotKey #2 by slot name
        val raw = """
            [
              {"action":"update","replace_index":1,"category":"事件","slot_key":"","content":"书包里有黄铜钥匙","keywords":["钥匙"],"pinned":false},
              {"action":"add","category":"秘密","slot_key":"联络暗号","content":"最新唯一生效联络暗号更换为「残钟」，旧暗号「霜叶」永久作废","keywords":["残钟","暗号"],"pinned":true}
            ]
        """.trimIndent()

        val mutations = CharacterCreationService.parseMemoryMutationsJson(
            raw = raw,
            characterId = "eom_char_yuto",
            existingMemories = existing,
            sourceSessionId = "s2",
        )
        // Immutable event overwrite MUST be rejected -> only the slot update survives!
        assertEquals(1, mutations.size)
        assertEquals("mem_slot_cipher", mutations[0].id)
        assertEquals("当前联络暗号", mutations[0].slotKey)
        // Slot-keyed mutable states MUST NEVER be locked as rigid pinned dogma!
        assertFalse(mutations[0].isPinned)
        assertTrue(mutations[0].content.contains("残钟"))

        // Verify mechanical loop-counter slots are dropped while companion slots normalize cleanly
        val companionRaw = """
            [
              {"action":"add","category":"状态","slot_key":"药理学第四章背诵进度","content":"背到第155遍","keywords":["背诵"],"pinned":false},
              {"action":"add","category":"状态","slot_key":"昵称","content":"最新称呼改为「意意」，旧称呼作废","keywords":["意意"],"pinned":true},
              {"action":"add","category":"关系","slot_key":"恋爱阶段","content":"正式进入深度和好信任期","keywords":["和好"],"pinned":true}
            ]
        """.trimIndent()
        val compMuts = CharacterCreationService.parseMemoryMutationsJson(
            raw = companionRaw,
            characterId = "char_companion",
            existingMemories = emptyList(),
            sourceSessionId = "s3",
        )
        assertEquals(2, compMuts.size)
        assertEquals("专属称呼", compMuts[0].slotKey)
        assertFalse(compMuts[0].isPinned)
        assertEquals("当前关系阶段", compMuts[1].slotKey)
        assertFalse(compMuts[1].isPinned)
    }

    @Test
    fun buildCharacterSystemPrompt_defaultsToLiveChatWithAutoYieldAndNovelActingInCreation() {
        val plainCard = CharacterCard(
            id = "c_test",
            name = "陆沉舟",
            persona = "28岁建筑师，外冷内热、克制沉稳。",
        )
        // 1. Plain companion card + casual user message -> WeChat/LINE short live-chat + multi-bubble rules
        val directPrompt = CharacterCreationService.buildCharacterSystemPrompt(
            character = plainCard,
            group = null,
            pinnedLore = emptyList(),
            pinnedMemories = emptyList(),
            isSubAgentInvocation = false,
            latestUserMessage = "今天又被甲方毙稿了，好烦",
        )
        assertTrue(directPrompt.contains("日常活人微信/LINE发消息口吻"))
        assertTrue(directPrompt.contains("自然分气泡发送"))
        assertTrue(directPrompt.contains("禁止 AI 小作文病"))
        assertTrue(directPrompt.contains("最高优先级让路"))
        assertFalse(directPrompt.contains("小说演绎口吻"))

        // 2. Character card with explicit format/length instructions -> silently yields! Zero prompt conflict!
        val customFormatCard = CharacterCard(
            id = "c_custom",
            name = "顾明渊",
            persona = "古风剑修。输出格式要求：每次回复200字以上，用*星号*写动作描写和心理描写。",
        )
        val yieldedCardPrompt = CharacterCreationService.buildCharacterSystemPrompt(
            character = customFormatCard,
            group = null,
            pinnedLore = emptyList(),
            pinnedMemories = emptyList(),
            isSubAgentInvocation = false,
            latestUserMessage = "你好",
        )
        assertTrue(yieldedCardPrompt.contains("完全遵从角色设定与用户的文风/篇幅/描写格式要求"))
        assertFalse(yieldedCardPrompt.contains("15～75 字"))

        // 3. Plain card + user explicitly requests drama/action in message -> also silently yields!
        val yieldedMsgPrompt = CharacterCreationService.buildCharacterSystemPrompt(
            character = plainCard,
            group = null,
            pinnedLore = emptyList(),
            pinnedMemories = emptyList(),
            isSubAgentInvocation = false,
            latestUserMessage = "*递给你一杯热美式* 演一段雨夜重逢的细腻描写吧",
        )
        assertFalse(yieldedMsgPrompt.contains("15～75 字"))

        // 4. Creation project invocation -> Novel acting style
        val creationPrompt = CharacterCreationService.buildCharacterSystemPrompt(
            character = plainCard,
            group = null,
            pinnedLore = emptyList(),
            pinnedMemories = emptyList(),
            isSubAgentInvocation = true,
        )
        assertTrue(creationPrompt.contains("小说演绎口吻"))
        assertTrue(creationPrompt.contains("动作神态"))
        assertFalse(creationPrompt.contains("日常活人微信/LINE发消息口吻"))
    }

    @Test
    fun splitCharacterChatBubbles_andStreamingStaging_workLikeLineMessenger() {
        // Thinking / waiting with empty answer -> shows ONLY typing indicator
        val waiting = CharacterCreationService.splitStreamingCharacterBubbles("", isStreaming = true)
        assertTrue(waiting.committedBubbles.isEmpty())
        assertEquals(null, waiting.activeBubble)
        assertTrue(waiting.showTypingIndicator)

        // Mid-bubble 2 while streaming -> Bubble 1 pops in immediately, Bubble 2 stays behind `...`
        val midBurst = CharacterCreationService.splitStreamingCharacterBubbles(
            "闭嘴，不许瞎想。\n甲方那是眼",
            isStreaming = true,
        )
        assertEquals(listOf("闭嘴，不许瞎想。"), midBurst.committedBubbles)
        assertEquals(null, midBurst.activeBubble)
        assertTrue(midBurst.showTypingIndicator)

        // Finished 3-line conversational reply -> splits into 3 clean bubbles, no typing indicator
        val doneBurst = CharacterCreationService.splitStreamingCharacterBubbles(
            "闭嘴，不许瞎想。\n甲方那是眼瞎，跟你天赋有什么关系？\n先把图发我看看。",
            isStreaming = false,
        )
        assertEquals(
            listOf("闭嘴，不许瞎想。", "甲方那是眼瞎，跟你天赋有什么关系？", "先把图发我看看。"),
            doneBurst.committedBubbles,
        )
        assertFalse(doneBurst.showTypingIndicator)

        // Long streaming paragraph (>85 chars without newline) -> streams live inside activeBubble (no stall)
        val longTail = "a".repeat(96)
        val longStream = CharacterCreationService.splitStreamingCharacterBubbles(longTail, isStreaming = true)
        assertTrue(longStream.committedBubbles.isEmpty())
        assertEquals(longTail, longStream.activeBubble)
        assertFalse(longStream.showTypingIndicator)

        // Fenced code blocks are never split internally across bubbles
        val withCode = "给你写个示例：\n\n```kotlin\nval a = 1\n\nval b = 2\n```\n\n直接跑就行。"
        val codeBubbles = CharacterCreationService.splitCharacterChatBubbles(withCode)
        assertEquals(3, codeBubbles.size)
        assertEquals("给你写个示例：", codeBubbles[0])
        assertTrue(codeBubbles[1].startsWith("```kotlin") && codeBubbles[1].contains("val b = 2"))
        assertEquals("直接跑就行。", codeBubbles[2])
    }

    @Test
    fun studioPackageCodec_roundTripsSyntheticProjectPackageAndImportsSillyTavernLorebook() {
        val groupId = "grp_codec_test"
        val charA = CharacterCard(
            id = "char_a",
            name = "角色甲",
            persona = "冷静敏锐的调查员。",
            openingGreeting = "你好，线索已经整理好了。",
            memories = listOf(
                CharacterMemoryEntry(id = "m1", characterId = "char_a", category = "事件", content = "核心事件", isPinned = true),
                CharacterMemoryEntry(id = "m2", characterId = "char_a", category = "状态", slotKey = "当前位置", content = "在旧城区", isPinned = false),
            ),
        )
        val charB = CharacterCard(id = "char_b", name = "角色乙", persona = "机敏的同伴。", openingGreeting = "走吧。")
        val charC = CharacterCard(id = "char_c", name = "角色丙", persona = "情报官。", openingGreeting = "情报到了。")
        val charD = CharacterCard(id = "char_d", name = "角色丁", persona = "幕后观察者。", openingGreeting = "继续观察。")
        val characters = listOf(charA, charB, charC, charD)
        val group = CreationGroup(id = groupId, name = "合成企划测试", description = "测试导出导入与信息迷雾", characterIds = characters.map { it.id })
        val sharedSecret = WorldbookEntry(
            id = "lore_ab",
            groupId = groupId,
            title = "甲乙共享机密",
            content = "只有甲和乙知道的秘密。",
            visibilityScope = LoreVisibilityScope.SPECIFIC_CHARACTERS,
            allowedCharacterIds = listOf(charA.id, charB.id),
        )
        val cSecret = WorldbookEntry(
            id = "lore_cd",
            groupId = groupId,
            title = "丙丁共享机密",
            content = "只有丙和丁知道的秘密。",
            visibilityScope = LoreVisibilityScope.SPECIFIC_CHARACTERS,
            allowedCharacterIds = listOf(charC.id, charD.id),
        )
        val directorSecret = WorldbookEntry(
            id = "lore_dir",
            groupId = groupId,
            title = "导演底牌",
            content = "全局隐藏真相。",
            visibilityScope = LoreVisibilityScope.DIRECTOR_ONLY,
        )
        val worldbook = listOf(sharedSecret, cSecret, directorSecret)

        // Verify Information Fog rules
        assertTrue(sharedSecret.isVisibleToCharacter(charA.id))
        assertTrue(sharedSecret.isVisibleToCharacter(charB.id))
        assertFalse(sharedSecret.isVisibleToCharacter(charC.id))
        assertFalse(sharedSecret.isVisibleToCharacter(charD.id))

        assertTrue(cSecret.isVisibleToCharacter(charC.id))
        assertTrue(cSecret.isVisibleToCharacter(charD.id))
        assertFalse(cSecret.isVisibleToCharacter(charA.id))

        for (c in characters) {
            assertFalse(directorSecret.isVisibleToCharacter(c.id))
        }

        // Round-trip Nuwa Studio Package JSON
        val exported = StudioPackageCodec.exportProjectPackageJson(group, characters, worldbook)
        val reimported = StudioPackageCodec.importProjectOrWorldbookJson(exported)
        assertNotNull(reimported)
        assertEquals("nuwa", reimported!!.sourceFormat)
        assertEquals(group.name, reimported.group?.name)
        assertEquals(4, reimported.characters.size)
        assertEquals(3, reimported.worldbook.size)
        assertEquals(charA.openingGreeting, reimported.characters[0].openingGreeting)
        assertEquals("状态", reimported.characters[0].memories[1].category)

        // SillyTavern World Info JSON import
        val stJson = """
            {
              "name": "ST 测试世界书",
              "entries": {
                "0": {"comment": "圣战法则", "key": ["圣战", "魔王"], "content": "十使徒讨伐魔王。", "constant": true, "order": 95, "disable": false},
                "1": {"comment": "废弃草案", "key": ["草案"], "content": "暂不启用", "constant": false, "order": 30, "disable": true}
              }
            }
        """.trimIndent()
        val stImported = StudioPackageCodec.importProjectOrWorldbookJson(stJson, targetGroupId = "g_test")
        assertNotNull(stImported)
        assertEquals("sillytavern", stImported!!.sourceFormat)
        assertEquals(2, stImported.worldbook.size)
        val first = stImported.worldbook.first { it.title == "圣战法则" }
        assertEquals(LoreActivationMode.ALWAYS, first.activationMode)
        assertEquals(95, first.priority)
        assertTrue(first.enabled)
        val second = stImported.worldbook.first { it.title == "废弃草案" }
        assertFalse(second.enabled)
    }
}
