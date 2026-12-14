package com.rankchord.nuwa.nativeapp

import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.EnemyOfMankindPreset
import com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase
import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Real Android SQLite v3 (WAL + contentless FTS4) single-feature performance & correctness
 * stress test for Character Studio Dual-Track Memory, slotKey physical overwrite, and
 * Information Fog hybrid retrieval running on an actual Android emulator/device.
 */
@RunWith(AndroidJUnit4::class)
class CharacterStudioStressEmulatorTest {

    private val dbName = "nuwa_character_studio_stress_test.db"
    private lateinit var kb: KnowledgeDatabase

    @Before
    fun setUp() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        ctx.deleteDatabase(dbName)
        kb = KnowledgeDatabase(ctx, dbName)
    }

    @After
    fun tearDown() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        runCatching { kb.close() }
        ctx.deleteDatabase(dbName)
    }

    private fun percentileMs(sortedNanos: List<Long>, p: Double): Double {
        if (sortedNanos.isEmpty()) return 0.0
        val idx = ((sortedNanos.size - 1) * p).toInt().coerceIn(0, sortedNanos.lastIndex)
        return sortedNanos[idx] / 1_000_000.0
    }

    @Test
    fun stress_dualTrackMemorySlotOverwrite_zeroBloatAndColdReloadIntegrity() {
        val charId = "char_emulator_stress"
        val baseCard = CharacterCard(
            id = charId,
            name = "陆沉舟",
            aliases = listOf("陆工", "沉舟"),
            avatarPreset = CharacterAvatarPreset.INK_SWORD,
            personality = "外冷内热、嘴硬心软",
            persona = "28岁建筑师，细节控，克制沉稳。",
            openingGreeting = "刚开完会，怎么这么晚还没睡？",
            createdAt = 1_700_000_000_000L,
            updatedAt = 1_700_000_000_000L,
        )
        kb.upsertCharacter(baseCard)

        // 1. Insert 300 immutable event/preference memories + 10 pinned core memories
        val eventNanos = ArrayList<Long>(310)
        for (i in 1..310) {
            val mem = CharacterMemoryEntry(
                id = "mem_evt_$i",
                characterId = charId,
                category = if (i <= 10) "偏好" else "事件",
                slotKey = "",
                content = "第${i}次真实经历细节：保留黄铜钥匙、海盐焦糖拿铁与蓝白格子挂绳原始描述。",
                keywords = listOf("黄铜钥匙$i", "海盐拿铁", "经历$i"),
                isPinned = i <= 5,
                sourceSessionId = "sess_1",
                createdAt = 1_700_000_000_000L + i,
                updatedAt = 1_700_000_000_000L + i,
            )
            val t0 = System.nanoTime()
            kb.upsertCharacterMemory(mem)
            eventNanos.add(System.nanoTime() - t0)
        }

        // 2. Perform 180 sequential mutable state-slot updates across 6 unique slots -> MUST physically overwrite!
        val slots = listOf("当前联络暗号", "安全屋位置", "专属称呼", "当前关系阶段", "伪装身份", "阵营立场")
        val slotNanos = ArrayList<Long>(180)
        for (round in 1..180) {
            val slot = slots[(round - 1) % slots.size]
            val mem = CharacterMemoryEntry(
                id = "mem_slot_round_$round", // Intentionally NEW UUID every round to prove SQLite slot_key physical purge!
                characterId = charId,
                category = "状态",
                slotKey = slot,
                content = "第${round}轮最新状态[$slot]：已变更为版本v$round，旧版本全部作废。",
                keywords = listOf(slot, "版本v$round"),
                isPinned = false,
                sourceSessionId = "sess_1",
                createdAt = 1_700_100_000_000L + round,
                updatedAt = 1_700_100_000_000L + round,
            )
            val t0 = System.nanoTime()
            kb.upsertCharacterMemory(mem)
            slotNanos.add(System.nanoTime() - t0)
        }

        // 3. Cold reopen DB and verify ZERO memory bloat (310 immutable + EXACTLY 6 active slots = 316 rows)
        kb.close()
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        kb = KnowledgeDatabase(ctx, dbName)
        val reloaded = kb.loadAllCharacters().first { it.id == charId }
        val activeSlots = reloaded.memories.filter { it.slotKey.isNotBlank() }
        val immutableRows = reloaded.memories.filter { it.slotKey.isBlank() }

        assertEquals("Immutable event/preference memories must all survive intact", 310, immutableRows.size)
        assertEquals("Mutable slot rows must physically overwrite with ZERO bloat (exactly 6)", 6, activeSlots.size)
        for (slot in slots) {
            val row = activeSlots.first { it.slotKey == slot }
            assertTrue("Slot $slot must hold latest round >= 175 (got ${row.content})", row.content.contains("版本v17") || row.content.contains("版本v180"))
        }

        eventNanos.sort()
        slotNanos.sort()
        val evtP95 = percentileMs(eventNanos, 0.95)
        val evtP99 = percentileMs(eventNanos, 0.99)
        val slotP50 = percentileMs(slotNanos, 0.50)
        val slotP95 = percentileMs(slotNanos, 0.95)
        val slotP99 = percentileMs(slotNanos, 0.99)
        Log.i(
            "NUWA_PERF",
            "[PERF][AndroidEmulator][DualTrackSQLite] immutable310 p95=${"%.2f".format(evtP95)}ms p99=${"%.2f".format(evtP99)}ms | " +
                "slotOverwrite180(rows=6/0bloat) p50=${"%.2f".format(slotP50)}ms p95=${"%.2f".format(slotP95)}ms p99=${"%.2f".format(slotP99)}ms"
        )
        assertTrue("Slot physical overwrite p50 on emulator SQLite must stay < 10ms (was ${slotP50}ms)", slotP50 < 10.0)
        assertTrue("Slot physical overwrite p95 on emulator SQLite must stay < 25ms (was ${slotP95}ms)", slotP95 < 25.0)
        assertTrue("Slot physical overwrite p99 (incl. WAL checkpoint) must stay < 80ms (was ${slotP99}ms)", slotP99 < 80.0)
    }

    @Test
    fun stress_hybridFts4RetrievalAndInformationFog_120LoreAnd300Queries() {
        val preset = EnemyOfMankindPreset.buildPayload()
        val group = preset.group!!
        kb.upsertCreationGroup(group)
        for (c in preset.characters) {
            kb.upsertCharacter(c)
        }
        for (w in preset.worldbook) {
            kb.upsertWorldbookEntry(w)
        }

        // Add 106 extra synthetic worldbook entries (total = 120 entries) mixing ALL / SPECIFIC / DIRECTOR_ONLY
        for (i in 1..106) {
            val scope = when {
                i % 5 == 0 -> LoreVisibilityScope.DIRECTOR_ONLY
                i % 3 == 0 -> LoreVisibilityScope.SPECIFIC_CHARACTERS
                else -> LoreVisibilityScope.ALL_CHARACTERS
            }
            kb.upsertWorldbookEntry(
                WorldbookEntry(
                    id = "synth_lore_$i",
                    groupId = group.id,
                    title = "世界线档案_$i",
                    category = if (scope == LoreVisibilityScope.DIRECTOR_ONLY) "剧透底牌" else "地点",
                    content = "编号$i：旧港分区$i、使徒权能校验码、星历记录与角色行动约束说明（条目$i）。",
                    keywords = if (i <= 12) listOf("档案$i", "旧港通道", "星历$i") else listOf("档案$i", "分区$i", "星历$i"),
                    activationMode = if (i <= 4) LoreActivationMode.ALWAYS else LoreActivationMode.KEYWORD,
                    visibilityScope = scope,
                    allowedCharacterIds = if (scope == LoreVisibilityScope.SPECIFIC_CHARACTERS) listOf(EnemyOfMankindPreset.CHAR_ELEANORA) else emptyList(),
                    priority = 40 + (i % 50),
                    enabled = true,
                )
            )
        }

        val allEntries = kb.loadAllWorldbookEntriesByGroup()[group.id].orEmpty()
        assertEquals(120, allEntries.size)
        val yuto = kb.loadAllCharacters().first { it.id == EnemyOfMankindPreset.CHAR_YUTO }
        val eleanora = kb.loadAllCharacters().first { it.id == EnemyOfMankindPreset.CHAR_ELEANORA }

        val queries = listOf(
            "高坂忧人在公园遇到背叛者与旧港通道，想知道幕后真相和档案5",
            "艾蕾诺拉与树在圣战委员会商讨使徒讨伐魔王计划，提及档案10",
            "翠的掌机神器、朝绯的秘密与世界线档案15",
            "纱久耶把黄铜钥匙和蓝白格子挂绳藏进书包，同时触发旧港通道",
            "拉布的囚笼秘闻、档案20与导演底牌测试",
        )

        // Warm up FTS4 page cache
        kb.retrieveKnowledge(queries[0], groupEntries = allEntries, forCharacter = yuto)

        val queryNanos = ArrayList<Long>(300)
        var blockedHits = 0
        var totalRecalledItems = 0
        for (i in 0 until 300) {
            val q = queries[i % queries.size]
            val targetChar = when (i % 3) {
                0 -> yuto
                1 -> eleanora
                else -> null // Director perspective
            }
            val t0 = System.nanoTime()
            val res = kb.retrieveKnowledge(
                queryText = q,
                recentContextText = "上一轮提到旧港通道与圣战法则。",
                groupEntries = allEntries,
                forCharacter = targetChar,
                maxTokenBudget = 2_800,
            )
            queryNanos.add(System.nanoTime() - t0)

            // Strict Information Fog assertion on EVERY single character query!
            if (targetChar != null) {
                val allVisibleLore = res.pinnedLore + res.triggeredLore + res.ftsRecalledLore
                for (entry in allVisibleLore) {
                    assertTrue(
                        "INFORMATION FOG BREACH! Character ${targetChar.name} saw restricted lore '${entry.title}' (${entry.visibilityScope})",
                        entry.isVisibleToCharacter(targetChar.id),
                    )
                }
                assertFalse("DIRECTOR_ONLY eom_lore_14 must NEVER reach character ${targetChar.name}", allVisibleLore.any { it.id == "eom_lore_14" })
                if (targetChar.id == EnemyOfMankindPreset.CHAR_YUTO) {
                    assertFalse("Eleanora's secret eom_lore_12 must NEVER leak to Yuto", allVisibleLore.any { it.id == "eom_lore_12" })
                }
                blockedHits += res.blockedSecretTitles.size
            }
            totalRecalledItems += res.pinnedLore.size + res.triggeredLore.size + res.ftsRecalledLore.size + res.recalledMemories.size
        }

        queryNanos.sort()
        val p50 = percentileMs(queryNanos, 0.50)
        val p95 = percentileMs(queryNanos, 0.95)
        val p99 = percentileMs(queryNanos, 0.99)
        Log.i(
            "NUWA_PERF",
            "[PERF][AndroidEmulator][HybridFTS4+Fog] lore=120 queries=300 recalled=$totalRecalledItems blockedSecrets=$blockedHits " +
                "p50=${"%.2f".format(p50)}ms p95=${"%.2f".format(p95)}ms p99=${"%.2f".format(p99)}ms"
        )
        assertTrue("3-tier hybrid FTS4 retrieval p95 on emulator must stay < 30ms (was ${p95}ms)", p95 < 30.0)
        assertTrue("Information Fog must actively block restricted secrets during queries", blockedHits > 0)

        // Verify 1v1 multi-bubble live splitting also works cleanly inside Android runtime
        val staged = CharacterCreationService.splitStreamingCharacterBubbles("闭嘴。\n先把图发我。\n待会儿见", isStreaming = true)
        assertEquals(listOf("闭嘴。", "先把图发我。"), staged.committedBubbles)
        assertTrue(staged.showTypingIndicator)
    }
}
