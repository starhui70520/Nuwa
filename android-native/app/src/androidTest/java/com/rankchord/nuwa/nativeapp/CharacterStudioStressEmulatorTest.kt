package com.rankchord.nuwa.nativeapp

import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.KnowledgeDatabase
import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import com.rankchord.nuwa.nativeapp.service.CharacterCreationService
import com.rankchord.nuwa.nativeapp.service.MemorySlotPolicy
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/**
 * 角色工坊（Character Studio）真机/模拟器 SQLite v3 压测与正确性验证套件。
 *
 * - **模块职责**：在真实 Android 运行时（SQLite WAL + 无内容 FTS4 倒排索引）上验证双轨记忆系统、`slotKey` 状态槽物理覆写零膨胀、三层混合知识检索及“信息迷雾”（Information Fog）角色可见性隔离，并校验 1v1 流式多气泡切分逻辑。
 * - **调用链与依赖**：由 `AndroidJUnit4` 驱动；下游直接调用生产级 [KnowledgeDatabase] 与 [CharacterCreationService.splitStreamingCharacterBubbles]；使用独立临时库 `nuwa_character_studio_stress_test.db` 构建合成角色卡、记忆槽与 120 条混合可见域世界书夹具。
 * - **核心约束**：
 *   1. 可变状态槽每次以新 UUID 写入同一 `slotKey` 时，底层 SQLite 必须物理清除旧行，冷重启后总行数严格为 `310 固定事件 + 6 活跃状态槽 = 316`。
 *   2. 任意角色视角检索严禁泄露 `DIRECTOR_ONLY` 或未授权的 `SPECIFIC_CHARACTERS` 机密条目，且模拟器上槽位覆写（p50 < 10ms, p95 < 25ms, p99 < 80ms）与混合 FTS4 检索（p95 < 30ms）须满足延迟红线。
 */
@RunWith(AndroidJUnit4::class)
class CharacterStudioStressEmulatorTest {

    private val dbName = "nuwa_character_studio_stress_test.db"
    private lateinit var kb: KnowledgeDatabase

    /** 初始化隔离的压测知识库实例，确保每次测试从干净的 SQLite 文件开始。 */
    @Before
    fun setUp() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        ctx.deleteDatabase(dbName)
        kb = KnowledgeDatabase(ctx, dbName)
    }

    /** 关闭并物理删除临时压测知识库，防止残留 WAL/SHM 文件污染设备环境。 */
    @After
    fun tearDown() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        runCatching { kb.close() }
        ctx.deleteDatabase(dbName)
    }

    /**
     * 从已升序排列的纳秒耗时样本中计算指定分位数的毫秒值。
     *
     * @param sortedNanos 已排序的单次操作纳秒耗时列表
     * @param p 分位比例（0.0 ~ 1.0，如 0.95 表示 P95）
     */
    private fun percentileMs(sortedNanos: List<Long>, p: Double): Double {
        if (sortedNanos.isEmpty()) return 0.0
        val idx = ((sortedNanos.size - 1) * p).toInt().coerceIn(0, sortedNanos.lastIndex)
        return sortedNanos[idx] / 1_000_000.0
    }

    /**
     * 压测双轨记忆存储：验证 310 条不可变事件/偏好记忆完整保留，同时对 6 个可变状态槽执行 180 轮新 UUID 覆写后，
     * 冷重开数据库实现零行数膨胀且各槽位保持最新轮次内容与低尾延迟。
     */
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
            // The database persists canonical slot keys, so aliases such as `伪装身份`
            // must be matched through the same normalization policy as production writes.
            val row = activeSlots.first { MemorySlotPolicy.matches(it.slotKey, slot) }
            val roundVer = Regex("""版本v(\d+)\b""").find(row.content)?.groupValues?.get(1)?.toIntOrNull() ?: -1
            assertTrue("Slot $slot must hold latest round in 175..180 (got ${row.content})", roundVer in 175..180)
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

    /**
     * 压测 120 条多可见域世界书在 300 次混合 FTS4 查询（甲角色 / 乙角色 / 导演视角轮询）下的检索延迟与信息迷雾安全性，
     * 并附带验证流式角色回复按换行拆分为已提交气泡与输入指示器的状态机行为。
     */
    @Test
    fun stress_hybridFts4RetrievalAndInformationFog_120LoreAnd300Queries() {
        val groupId = "grp_stress_fts"
        val charAlphaId = "char_stress_alpha"
        val charBetaId = "char_stress_beta"
        val group = CreationGroup(
            id = groupId,
            name = "FTS4 压测项目",
            description = "用于信息迷雾与 FTS4 混合检索压测的纯合成项目",
            characterIds = listOf(charAlphaId, charBetaId),
        )
        kb.upsertCreationGroup(group)
        kb.upsertCharacter(CharacterCard(id = charAlphaId, name = "甲号角色", persona = "冷静沉着。"))
        kb.upsertCharacter(CharacterCard(id = charBetaId, name = "乙号角色", persona = "谨慎机敏。"))
        kb.upsertWorldbookEntry(
            WorldbookEntry(
                id = "synth_secret_beta",
                groupId = groupId,
                title = "乙号专属机密",
                category = "角色机密",
                content = "旧港通道与背叛者调查记录，仅乙号知晓。",
                keywords = listOf("旧港通道", "背叛者"),
                activationMode = LoreActivationMode.KEYWORD,
                visibilityScope = LoreVisibilityScope.SPECIFIC_CHARACTERS,
                allowedCharacterIds = listOf(charBetaId),
                priority = 90,
            )
        )
        kb.upsertWorldbookEntry(
            WorldbookEntry(
                id = "synth_secret_director",
                groupId = groupId,
                title = "导演全局真相",
                category = "剧透底牌",
                content = "幕后真相与导演底牌测试记录，任何角色均不可知晓。",
                keywords = listOf("幕后真相", "导演底牌"),
                activationMode = LoreActivationMode.ALWAYS,
                visibilityScope = LoreVisibilityScope.DIRECTOR_ONLY,
                priority = 95,
            )
        )

        // Add 118 extra synthetic worldbook entries (total = 120 entries) mixing ALL / SPECIFIC / DIRECTOR_ONLY
        for (i in 1..118) {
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
                    content = "编号$i：旧港分区$i、校验码、星历记录与角色行动约束说明（条目$i）。",
                    keywords = if (i <= 12) listOf("档案$i", "旧港通道", "星历$i") else listOf("档案$i", "分区$i", "星历$i"),
                    activationMode = if (i <= 4) LoreActivationMode.ALWAYS else LoreActivationMode.KEYWORD,
                    visibilityScope = scope,
                    allowedCharacterIds = if (scope == LoreVisibilityScope.SPECIFIC_CHARACTERS) listOf(charBetaId) else emptyList(),
                    priority = 40 + (i % 50),
                    enabled = true,
                )
            )
        }

        val allEntries = kb.loadAllWorldbookEntriesByGroup()[group.id].orEmpty()
        assertEquals(120, allEntries.size)
        val alpha = kb.loadAllCharacters().first { it.id == charAlphaId }
        val beta = kb.loadAllCharacters().first { it.id == charBetaId }

        val queries = listOf(
            "甲号角色在公园遇到背叛者与旧港通道，想知道幕后真相和档案5",
            "乙号角色在委员会商讨调查计划，提及档案10与旧港通道",
            "星历记录、分区线索与世界线档案15",
            "把黄铜钥匙和蓝白格子挂绳藏进书包，同时触发旧港通道",
            "档案20与导演底牌测试",
        )

        // Warm up FTS4 page cache
        kb.retrieveKnowledge(queries[0], groupEntries = allEntries, forCharacter = alpha)

        val queryNanos = ArrayList<Long>(300)
        var blockedHits = 0
        var totalRecalledItems = 0
        for (i in 0 until 300) {
            val q = queries[i % queries.size]
            val targetChar = when (i % 3) {
                0 -> alpha
                1 -> beta
                else -> null // Director perspective
            }
            val t0 = System.nanoTime()
            val res = kb.retrieveKnowledge(
                queryText = q,
                recentContextText = "上一轮提到旧港通道与校验码。",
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
                assertFalse("DIRECTOR_ONLY secret must NEVER reach character ${targetChar.name}", allVisibleLore.any { it.id == "synth_secret_director" })
                if (targetChar.id == charAlphaId) {
                    assertFalse("Beta's secret must NEVER leak to Alpha", allVisibleLore.any { it.id == "synth_secret_beta" })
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
