package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.CharacterAvatarPreset
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.CharacterMemoryEntry
import com.rankchord.nuwa.nativeapp.model.CreationGroup
import com.rankchord.nuwa.nativeapp.model.LoreActivationMode
import com.rankchord.nuwa.nativeapp.model.LoreVisibilityScope
import com.rankchord.nuwa.nativeapp.model.StudioPackagePayload
import com.rankchord.nuwa.nativeapp.model.WorldbookEntry
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * 模块职责：Nuwa Studio 创作数据包（全量多项目备份、单项目包）与 SillyTavern 世界书（World Info / Lorebook）及单张角色卡 JSON 的双向序列化与多格式自适应解析器。
 * 调用链与依赖：导出由工作坊备份/分享功能调用；导入由 Studio 导入入口调用并产出 [StudioPackagePayload] 交由 [StudioImportPlan.build] 规划落库，兜底单卡解析委托 [CharacterCardImageCodec.parseCharacterCardJson]。
 * 核心约束与容错边界：
 * 1. 隐私边界：导出 JSON 仅序列化 `avatarPreset` 预设键与纯文本设定/记忆/世界书，绝不导出本机私有 `avatarUri` 绝对路径或会话 ID。
 * 2. 确定性无 ID 补齐：对缺失 `id` 的外部酒馆世界书或手写词条数组，基于包全文哈希 `packageId`、条目序号与标题正文计算 `UUID.nameUUIDFromBytes` 稳定 ID，确保同一外部文件重复导入能被 [StudioImportPlan] 识别幂等跳过。
 */
object StudioPackageCodec {

    const val FORMAT_NUWA_V1 = "nuwa_studio_package_v1"
    const val FORMAT_NUWA_FULL_BACKUP_V1 = "nuwa_studio_full_backup_v1"

    /** 将工作坊内全部创作项目、角色卡（含长期记忆）及按项目分组的世界书序列化为全量备份 JSON（`nuwa_studio_full_backup_v1`）。 */
    fun exportAllStudioDataJson(
        groups: List<CreationGroup>,
        characters: List<CharacterCard>,
        worldbookByGroupId: Map<String, List<WorldbookEntry>>,
    ): String {
        val root = JSONObject()
        root.put("format", FORMAT_NUWA_FULL_BACKUP_V1)
        root.put("exportedAt", System.currentTimeMillis())

        val groupsArr = JSONArray()
        for (g in groups) {
            groupsArr.put(
                JSONObject().apply {
                    put("id", g.id)
                    put("name", g.name)
                    put("description", g.description)
                    put("characterIds", JSONArray(g.characterIds))
                }
            )
        }
        root.put("groups", groupsArr)

        val charArr = JSONArray()
        for (c in characters) {
            val memArr = JSONArray()
            for (m in c.memories) {
                memArr.put(
                    JSONObject().apply {
                        put("id", m.id)
                        put("category", m.category)
                        if (m.slotKey.isNotBlank()) put("slotKey", m.slotKey)
                        put("content", m.content)
                        put("keywords", JSONArray(m.keywords))
                        put("isPinned", m.isPinned)
                    }
                )
            }
            charArr.put(
                JSONObject().apply {
                    put("id", c.id)
                    put("name", c.name)
                    put("aliases", JSONArray(c.aliases))
                    put("avatarPreset", c.avatarPreset.key)
                    put("personality", c.personality)
                    put("persona", c.persona)
                    put("openingGreeting", c.openingGreeting)
                    put("memories", memArr)
                }
            )
        }
        root.put("characters", charArr)

        val loreArr = JSONArray()
        for ((gid, entries) in worldbookByGroupId) {
            for (w in entries) {
                loreArr.put(
                    JSONObject().apply {
                        put("id", w.id)
                        put("groupId", w.groupId.ifBlank { gid })
                        put("title", w.title)
                        put("category", w.category)
                        put("content", w.content)
                        put("keywords", JSONArray(w.keywords))
                        put("activationMode", w.activationMode.key)
                        put("visibilityScope", w.visibilityScope.key)
                        put("allowedCharacterIds", JSONArray(w.allowedCharacterIds))
                        put("priority", w.priority)
                        put("enabled", w.enabled)
                    }
                )
            }
        }
        root.put("worldbook", loreArr)
        return root.toString(2)
    }

    /** 将单个创作项目 [group]、其关联角色卡及项目世界书序列化为独立分享包 JSON（`nuwa_studio_package_v1`）。 */
    fun exportProjectPackageJson(
        group: CreationGroup,
        characters: List<CharacterCard>,
        worldbook: List<WorldbookEntry>,
    ): String {
        val root = JSONObject()
        root.put("format", FORMAT_NUWA_V1)
        root.put("exportedAt", System.currentTimeMillis())

        val groupObj = JSONObject().apply {
            put("id", group.id)
            put("name", group.name)
            put("description", group.description)
            put("characterIds", JSONArray(group.characterIds))
        }
        root.put("group", groupObj)

        val charArr = JSONArray()
        for (c in characters) {
            val memArr = JSONArray()
            for (m in c.memories) {
                memArr.put(
                    JSONObject().apply {
                        put("id", m.id)
                        put("category", m.category)
                        if (m.slotKey.isNotBlank()) put("slotKey", m.slotKey)
                        put("content", m.content)
                        put("keywords", JSONArray(m.keywords))
                        put("isPinned", m.isPinned)
                    }
                )
            }
            charArr.put(
                JSONObject().apply {
                    put("id", c.id)
                    put("name", c.name)
                    put("aliases", JSONArray(c.aliases))
                    put("avatarPreset", c.avatarPreset.key)
                    put("personality", c.personality)
                    put("persona", c.persona)
                    put("openingGreeting", c.openingGreeting)
                    put("memories", memArr)
                }
            )
        }
        root.put("characters", charArr)

        val loreArr = JSONArray()
        for (w in worldbook) {
            loreArr.put(
                JSONObject().apply {
                    put("id", w.id)
                    put("title", w.title)
                    put("category", w.category)
                    put("content", w.content)
                    put("keywords", JSONArray(w.keywords))
                    put("activationMode", w.activationMode.key)
                    put("visibilityScope", w.visibilityScope.key)
                    put("allowedCharacterIds", JSONArray(w.allowedCharacterIds))
                    put("priority", w.priority)
                    put("enabled", w.enabled)
                }
            )
        }
        root.put("worldbook", loreArr)
        return root.toString(2)
    }

    /**
     * Parses either a Nuwa Studio Package JSON or a SillyTavern World Info / Lorebook JSON.
     * Returns `null` if the input is not valid JSON or contains neither characters nor worldbook entries.
     */
    fun importProjectOrWorldbookJson(
        rawJson: String,
        targetGroupId: String? = null,
    ): StudioPackagePayload? = parse(rawJson, targetGroupId)?.copy(targetGroupId = targetGroupId)

    private fun stableId(seed: String) = UUID.nameUUIDFromBytes(seed.toByteArray()).toString()

    private fun parse(rawJson: String, targetGroupId: String?): StudioPackagePayload? {
        val cleaned = rawJson.trim().removePrefix("\uFEFF").let { s ->
            if (s.startsWith("```")) {
                val firstBrace = s.indexOfFirst { it == '{' || it == '[' }
                val lastBrace = s.indexOfLast { it == '}' || it == ']' }
                if (firstBrace >= 0 && lastBrace > firstBrace) s.substring(firstBrace, lastBrace + 1) else s
            } else s
        }
        if (cleaned.isEmpty()) return null

        val packageId by lazy { stableId(cleaned) }
        return runCatching {
            val now = System.currentTimeMillis()
            if (cleaned.startsWith("[")) {
                val arr = JSONArray(cleaned)
                val gid = targetGroupId ?: packageId
                val entries = parseFlexibleLoreArray(arr, gid, now)
                if (entries.isEmpty()) return null
                return StudioPackagePayload(
                    group = if (targetGroupId == null) CreationGroup(id = gid, name = "导入的世界书项目") else null,
                    characters = emptyList(),
                    worldbook = entries,
                    sourceFormat = "lore_array",
                )
            }

            val root = JSONObject(cleaned)

            // 1. SillyTavern World Info JSON (`{"entries": { "0": {...} }}` or `{"entries": [...]}`)
            if (root.has("entries") && !root.has("worldbook") && !root.has("characters")) {
                val gid = targetGroupId ?: packageId
                val entries = parseSillyTavernEntries(root.get("entries"), gid, now)
                if (entries.isEmpty()) return null
                val importedGroup = if (targetGroupId == null) {
                    val gName = root.textOr("name", "").trim().ifEmpty { "导入的世界书项目" }
                    CreationGroup(
                        id = gid,
                        name = gName,
                        description = root.textOr("description", "").trim(),
                        characterIds = emptyList(),
                        createdAt = now,
                        updatedAt = now,
                    )
                } else null
                return StudioPackagePayload(
                    group = importedGroup,
                    characters = emptyList(),
                    worldbook = entries,
                    sourceFormat = "sillytavern",
                )
            }

            // 2. Nuwa Studio Package JSON
            val groupObj = root.optJSONObject("group")
            val resolvedGroupId = groupObj?.textOr("id", "")?.trim()?.takeIf { it.isNotEmpty() }
                ?: targetGroupId ?: packageId

            val parsedChars = mutableListOf<CharacterCard>()
            val charArr = root.optJSONArray("characters")
            if (charArr != null) {
                for (i in 0 until charArr.length()) {
                    val obj = charArr.optJSONObject(i) ?: continue
                    val name = obj.textOr("name", "").trim()
                    if (name.isEmpty()) continue
                    val cid = obj.textOr("id").trim().ifEmpty { stableId("$packageId/card/$i") }
                    val mems = mutableListOf<CharacterMemoryEntry>()
                    val memArr = obj.optJSONArray("memories")
                    if (memArr != null) {
                        for (j in 0 until memArr.length()) {
                            val mo = memArr.optJSONObject(j) ?: continue
                            val mContent = mo.textOr("content", "").trim()
                            if (mContent.isEmpty()) continue
                            mems.add(
                                CharacterMemoryEntry(
                                    id = mo.textOr("id").trim().ifEmpty { stableId("$cid/memory/$j") },
                                    characterId = cid,
                                    content = mContent,
                                    keywords = readStringArray(mo.optJSONArray("keywords")),
                                    category = mo.textOr("category", CharacterMemoryEntry.DEFAULT_CATEGORY)
                                        .trim().ifEmpty { CharacterMemoryEntry.DEFAULT_CATEGORY },
                                    slotKey = mo.textOr("slotKey", mo.textOr("slot_key", "")).trim(),
                                    isPinned = mo.optBoolean("isPinned", mo.optBoolean("pinned", false)),
                                    createdAt = now + j,
                                    updatedAt = now + j,
                                )
                            )
                        }
                    }
                    parsedChars.add(
                        CharacterCard(
                            id = cid,
                            name = name,
                            aliases = readStringArray(obj.optJSONArray("aliases")),
                            avatarPreset = CharacterAvatarPreset.fromKey(obj.textOr("avatarPreset", "")),
                            avatarUri = null,
                            personality = obj.textOr("personality", "").trim(),
                            persona = obj.textOr("persona", "").trim(),
                            openingGreeting = obj.textOr("openingGreeting", "").trim(),
                            memories = mems,
                            createdAt = now + i,
                            updatedAt = now + i,
                        )
                    )
                }
            }

            val parsedLore by lazy { root.optJSONArray("worldbook")?.let {
                parseFlexibleLoreArray(it, resolvedGroupId, now)
            }.orEmpty() }

            val parsedGroups = mutableListOf<CreationGroup>()
            val groupsArr = root.optJSONArray("groups")
            if (groupsArr != null) {
                for (i in 0 until groupsArr.length()) {
                    val go = groupsArr.optJSONObject(i) ?: continue
                    val gid = go.textOr("id").trim().ifEmpty { stableId("$packageId/group/$i") }
                    parsedGroups.add(
                        CreationGroup(
                            id = gid,
                            name = go.textOr("name", "").trim().ifEmpty { "导入的创作项目" },
                            description = go.textOr("description", "").trim(),
                            characterIds = readStringArray(go.optJSONArray("characterIds")).distinct(),
                            createdAt = now + i,
                            updatedAt = now + i,
                        )
                    )
                }
            }

            if (parsedGroups.isNotEmpty() || root.textOr("format") == FORMAT_NUWA_FULL_BACKUP_V1) {
                // Full Studio backup carrying multiple projects + characters + worldbooks
                val loreWithOwnGroup = root.optJSONArray("worldbook")?.let { arr ->
                    val list = mutableListOf<WorldbookEntry>()
                    for (i in 0 until arr.length()) {
                        val obj = arr.optJSONObject(i) ?: continue
                        val fallbackGid = obj.textOr("groupId", "").trim()
                            .ifEmpty { parsedGroups.firstOrNull()?.id ?: resolvedGroupId }
                        val parsedOne = parseFlexibleLoreArray(JSONArray().put(obj), fallbackGid, now + i)
                        list.addAll(parsedOne)
                    }
                    list
                }.orEmpty()
                if (parsedGroups.isNotEmpty() || parsedChars.isNotEmpty() || loreWithOwnGroup.isNotEmpty()) {
                    return StudioPackagePayload(
                        group = parsedGroups.firstOrNull(),
                        groups = parsedGroups,
                        characters = parsedChars,
                        worldbook = loreWithOwnGroup,
                        sourceFormat = "nuwa_full_backup",
                    )
                }
            }

            val parsedGroup = if (groupObj != null) {
                val explicitCharIds = readStringArray(groupObj.optJSONArray("characterIds"))
                val finalCharIds = (explicitCharIds + parsedChars.map { it.id }).distinct()
                CreationGroup(
                    id = resolvedGroupId,
                    name = groupObj.textOr("name", "").trim().ifEmpty { "导入的创作项目" },
                    description = groupObj.textOr("description", "").trim(),
                    characterIds = finalCharIds,
                    createdAt = now,
                    updatedAt = now,
                )
            } else if (targetGroupId == null && (parsedChars.isNotEmpty() || parsedLore.isNotEmpty())) {
                CreationGroup(
                    id = resolvedGroupId,
                    name = root.textOr("name", "").trim().ifEmpty { "导入的创作项目" },
                    description = root.textOr("description", "").trim(),
                    characterIds = parsedChars.map { it.id },
                    createdAt = now,
                    updatedAt = now,
                )
            } else {
                null
            }

            if (parsedGroup == null && parsedChars.isEmpty() && parsedLore.isEmpty()) {
                // 3. Fallback: single SillyTavern Character Card V1/V2/V3 JSON (e.g. `白棠-卡.json`)
                val singleCard = CharacterCardImageCodec.parseCharacterCardJson(cleaned)
                if (singleCard != null) {
                    val cid = stableId("$packageId/card")
                    val card = CharacterCard(
                        id = cid,
                        name = singleCard.name,
                        aliases = singleCard.aliases,
                        avatarPreset = CharacterAvatarPreset.INK_SWORD,
                        avatarUri = null,
                        personality = "",
                        persona = singleCard.persona,
                        openingGreeting = singleCard.openingGreeting,
                        memories = emptyList(),
                        createdAt = now,
                        updatedAt = now,
                    )
                    val loreWithGroup = singleCard.embeddedWorldbook.mapIndexed { i, entry ->
                        entry.copy(groupId = resolvedGroupId, id = stableId("$cid/entry/$i"))
                    }
                    val groupForCard = if (targetGroupId == null && loreWithGroup.isNotEmpty()) {
                        CreationGroup(
                            id = resolvedGroupId,
                            name = singleCard.worldbookName.ifBlank { "${singleCard.name} · 角色世界书" },
                            description = singleCard.creatorNotes.take(240),
                            characterIds = listOf(cid),
                            createdAt = now,
                            updatedAt = now,
                        )
                    } else null
                    return StudioPackagePayload(
                        group = groupForCard,
                        characters = listOf(card),
                        worldbook = loreWithGroup,
                        sourceFormat = "sillytavern_card",
                    )
                }
                return null
            }
            StudioPackagePayload(
                group = parsedGroup,
                characters = parsedChars,
                worldbook = parsedLore,
                sourceFormat = "nuwa",
            )
        }.getOrNull()
    }

    private fun parseFlexibleLoreArray(arr: JSONArray, groupId: String, now: Long): List<WorldbookEntry> {
        val out = mutableListOf<WorldbookEntry>()
        for (i in 0 until arr.length()) {
            val obj = arr.optJSONObject(i) ?: continue
            val content = obj.textOr("content", "").trim()
            if (content.isEmpty()) continue
            val title = obj.textOr("title", obj.textOr("comment", "")).trim()
                .ifEmpty { "设定词条 ${i + 1}" }
            val kws = (readStringArray(obj.optJSONArray("keywords")) +
                readStringArray(obj.optJSONArray("key")) +
                readStringArray(obj.optJSONArray("keys"))).distinct()
            val activation = when {
                obj.has("activationMode") -> LoreActivationMode.fromKey(obj.textOr("activationMode"))
                obj.optBoolean("constant", false) -> LoreActivationMode.ALWAYS
                else -> LoreActivationMode.KEYWORD
            }
            val visibility = LoreVisibilityScope.fromKey(obj.textOr("visibilityScope", "all"))
            val enabled = if (obj.has("enabled")) obj.optBoolean("enabled", true)
            else !obj.optBoolean("disable", false)
            val priority = obj.optInt("priority", obj.optInt("order", 60)).coerceIn(0, 100)
            out.add(
                WorldbookEntry(
                    id = obj.textOr("id").trim().ifEmpty { stableId("$groupId/lore/$i/$title/$content") },
                    groupId = groupId,
                    title = title,
                    category = obj.textOr("category", "设定").trim().ifEmpty { "设定" },
                    content = content,
                    keywords = kws,
                    activationMode = activation,
                    visibilityScope = visibility,
                    allowedCharacterIds = readStringArray(obj.optJSONArray("allowedCharacterIds")),
                    priority = priority,
                    enabled = enabled,
                    createdAt = now + i,
                    updatedAt = now + i,
                )
            )
        }
        return out
    }

    private fun parseSillyTavernEntries(raw: Any?, groupId: String, now: Long): List<WorldbookEntry> {
        val items = mutableListOf<JSONObject>()
        when (raw) {
            is JSONObject -> {
                val keys = raw.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    raw.optJSONObject(k)?.let { items.add(it) }
                }
            }
            is JSONArray -> {
                for (i in 0 until raw.length()) {
                    raw.optJSONObject(i)?.let { items.add(it) }
                }
            }
        }
        val out = mutableListOf<WorldbookEntry>()
        items.forEachIndexed { idx, obj ->
            val content = obj.textOr("content", "").trim()
            if (content.isEmpty()) return@forEachIndexed
            val keys = (readStringArray(obj.optJSONArray("key")) +
                readStringArray(obj.optJSONArray("keysecondary"))).distinct()
            val title = obj.textOr("comment", "").trim()
                .ifEmpty { obj.textOr("title", "").trim() }
                .ifEmpty { keys.firstOrNull() ?: "词条 ${idx + 1}" }
            val constant = obj.optBoolean("constant", false)
            val disabled = obj.optBoolean("disable", false)
            val order = obj.optInt("order", 60).coerceIn(0, 100)
            out.add(
                WorldbookEntry(
                    id = stableId("$groupId/entry/$idx/$title/$content"),
                    groupId = groupId,
                    title = title,
                    category = if (constant) "常驻法则" else "世界书",
                    content = content,
                    keywords = keys,
                    activationMode = if (constant) LoreActivationMode.ALWAYS else LoreActivationMode.KEYWORD,
                    visibilityScope = LoreVisibilityScope.ALL_CHARACTERS,
                    priority = order,
                    enabled = !disabled,
                    createdAt = now + idx,
                    updatedAt = now + idx,
                )
            )
        }
        return out
    }

    private fun readStringArray(arr: JSONArray?): List<String> {
        if (arr == null) return emptyList()
        val out = mutableListOf<String>()
        for (i in 0 until arr.length()) {
            val s = arr.textOr(i, "").trim()
            if (s.isNotEmpty()) out.add(s)
        }
        return out.distinct()
    }
}
