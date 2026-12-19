import Foundation

/// 模块职责：提供角色工坊单项目包（`nuwa_studio_package_v1`）、工坊全量备份（`nuwa_studio_full_backup_v1`）以及 SillyTavern 世界书 / V1~V3 角色卡 JSON 的双向编解码能力。
/// 调用链与依赖：上游由 `CharacterStudioStore`、`CharacterCreationSheets` 与 `SettingsView` 的导入导出入口调用；下游依赖 `CharacterCardImageCodec` 及各工坊领域模型（`CreationGroup`、`CharacterCard`、`CharacterMemoryEntry`、`WorldbookEntry`）。
/// 核心约束：
/// 1. 跨端协议 100% 兼容：导出的 JSON 字段结构与 Android 及 HarmonyOS 端 `StudioPackageCodec` 严格一致，且不包含设备本地头像路径或会话 ID。
/// 2. 防误判与容错解析：导入时自动剥离 UTF-8 BOM 与外层 Markdown 代码块围栏，显式拒绝包含 `sessions` 但无工坊字段的普通聊天历史备份包，并将所有世界书优先级钳制在 `0...100`。
enum StudioPackageCodec {
    /// 单创作项目导出包格式标识。
    static let formatNuwaV1 = "nuwa_studio_package_v1"
    /// 角色工坊全量备份格式标识。
    static let formatNuwaFullBackupV1 = "nuwa_studio_full_backup_v1"

    /// 将全部创作项目组、角色卡（含双轨记忆）与按组归类的世界书词条序列化为格式化 JSON 备份文本。
    static func exportAllStudioDataJson(
        groups: [CreationGroup],
        characters: [CharacterCard],
        worldbookByGroupId: [String: [WorldbookEntry]]
    ) -> String {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let groupsArr: [[String: Any]] = groups.map { g in
            [
                "id": g.id,
                "name": g.name,
                "description": g.description,
                "characterIds": g.characterIds,
            ]
        }

        let charArr: [[String: Any]] = characters.map { c in
            let memArr: [[String: Any]] = c.memories.map { m in
                var obj: [String: Any] = [
                    "id": m.id,
                    "category": m.category,
                    "content": m.content,
                    "keywords": m.keywords,
                    "isPinned": m.isPinned,
                ]
                if !m.slotKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    obj["slotKey"] = m.slotKey
                }
                return obj
            }
            return [
                "id": c.id,
                "name": c.name,
                "aliases": c.aliases,
                "avatarPreset": c.avatarPreset.rawValue,
                "persona": c.combinedPersona,
                "openingGreeting": c.openingGreeting,
                "memories": memArr,
            ]
        }

        var loreArr: [[String: Any]] = []
        for (gid, entries) in worldbookByGroupId {
            for w in entries {
                loreArr.append([
                    "id": w.id,
                    "groupId": w.groupId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? gid : w.groupId,
                    "title": w.title,
                    "category": w.category,
                    "content": w.content,
                    "keywords": w.keywords,
                    "activationMode": w.activationMode.rawValue,
                    "visibilityScope": w.visibilityScope.rawValue,
                    "allowedCharacterIds": w.allowedCharacterIds,
                    "priority": w.priority,
                    "enabled": w.enabled,
                ])
            }
        }

        let root: [String: Any] = [
            "format": formatNuwaFullBackupV1,
            "exportedAt": nowMs,
            "groups": groupsArr,
            "characters": charArr,
            "worldbook": loreArr,
        ]
        return serializePrettyJson(root)
    }

    /// 将单个创作项目组及其关联角色卡与世界书序列化为 `nuwa_studio_package_v1` JSON 字符串。
    static func exportProjectPackageJson(
        group: CreationGroup,
        characters: [CharacterCard],
        worldbook: [WorldbookEntry]
    ) -> String {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let groupObj: [String: Any] = [
            "id": group.id,
            "name": group.name,
            "description": group.description,
            "characterIds": group.characterIds,
        ]
        let charArr: [[String: Any]] = characters.map { c in
            let memArr: [[String: Any]] = c.memories.map { m in
                var obj: [String: Any] = [
                    "id": m.id,
                    "category": m.category,
                    "content": m.content,
                    "keywords": m.keywords,
                    "isPinned": m.isPinned,
                ]
                if !m.slotKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    obj["slotKey"] = m.slotKey
                }
                return obj
            }
            return [
                "id": c.id,
                "name": c.name,
                "aliases": c.aliases,
                "avatarPreset": c.avatarPreset.rawValue,
                "persona": c.combinedPersona,
                "openingGreeting": c.openingGreeting,
                "memories": memArr,
            ]
        }
        let loreArr: [[String: Any]] = worldbook.map { w in
            [
                "id": w.id,
                "title": w.title,
                "category": w.category,
                "content": w.content,
                "keywords": w.keywords,
                "activationMode": w.activationMode.rawValue,
                "visibilityScope": w.visibilityScope.rawValue,
                "allowedCharacterIds": w.allowedCharacterIds,
                "priority": w.priority,
                "enabled": w.enabled,
            ]
        }
        let root: [String: Any] = [
            "format": formatNuwaV1,
            "exportedAt": nowMs,
            "group": groupObj,
            "characters": charArr,
            "worldbook": loreArr,
        ]
        return serializePrettyJson(root)
    }

    /// 自动识别并解析裸词条数组、SillyTavern World Info、Nuwa 工坊单项目包/全量备份或单张 SillyTavern 角色卡 JSON；格式不匹配或为空时返回 `nil`。
    static func importProjectOrWorldbookJson(
        _ rawJson: String,
        targetGroupId: String? = nil
    ) -> StudioPackagePayload? {
        var cleaned = rawJson.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("\u{FEFF}") { cleaned.removeFirst() }
        if cleaned.hasPrefix("```") {
            if let first = cleaned.firstIndex(where: { $0 == "{" || $0 == "[" }),
               let last = cleaned.lastIndex(where: { $0 == "}" || $0 == "]" }),
               last > first {
                cleaned = String(cleaned[first...last])
            }
        }
        guard !cleaned.isEmpty, let data = cleaned.data(using: .utf8),
              let parsedAny = try? JSONSerialization.jsonObject(with: data)
        else { return nil }

        let now = Int64(Date().timeIntervalSince1970 * 1000)

        if let arr = parsedAny as? [Any] {
            let gid = targetGroupId ?? UUID().uuidString
            let entries = parseFlexibleLoreArray(arr, groupId: gid, now: now)
            guard !entries.isEmpty else { return nil }
            let group = targetGroupId == nil ? CreationGroup(id: gid, name: "导入的世界书项目") : nil
            return StudioPackagePayload(group: group, worldbook: entries, sourceFormat: "lore_array")
        }

        guard let root = parsedAny as? [String: Any] else { return nil }

        // Avoid misidentifying chat backup archives as Studio packages
        if root["sessions"] != nil && root["characters"] == nil && root["worldbook"] == nil && root["groups"] == nil {
            return nil
        }

        // 1. SillyTavern World Info JSON (`{"entries": {...}}` or `{"entries": [...]}`)
        if let rawEntries = root["entries"], root["worldbook"] == nil, root["characters"] == nil {
            let gid = targetGroupId ?? UUID().uuidString
            let entries = parseSillyTavernEntries(rawEntries, groupId: gid, now: now)
            guard !entries.isEmpty else { return nil }
            let importedGroup: CreationGroup? = targetGroupId == nil
                ? CreationGroup(
                    id: gid,
                    name: trimmed(root["name"]).isEmpty ? "导入的世界书项目" : trimmed(root["name"]),
                    description: trimmed(root["description"]),
                    characterIds: [],
                    createdAt: now,
                    updatedAt: now
                )
                : nil
            return StudioPackagePayload(group: importedGroup, characters: [], worldbook: entries, sourceFormat: "sillytavern")
        }

        // 2. Nuwa Studio Package / Full Backup JSON
        let groupObj = root["group"] as? [String: Any]
        let resolvedGroupId = targetGroupId
            ?? (trimmed(groupObj?["id"]).isEmpty ? nil : trimmed(groupObj?["id"]))
            ?? UUID().uuidString

        var parsedChars: [CharacterCard] = []
        if let charArr = root["characters"] as? [Any] {
            for (i, item) in charArr.enumerated() {
                guard let obj = item as? [String: Any] else { continue }
                let name = trimmed(obj["name"])
                if name.isEmpty { continue }
                let cid = trimmed(obj["id"]).isEmpty ? UUID().uuidString : trimmed(obj["id"])
                var mems: [CharacterMemoryEntry] = []
                if let memArr = obj["memories"] as? [Any] {
                    for (j, mItem) in memArr.enumerated() {
                        guard let mo = mItem as? [String: Any] else { continue }
                        let content = trimmed(mo["content"])
                        if content.isEmpty { continue }
                        let cat = trimmed(mo["category"])
                        let slot = trimmed(mo["slotKey"]).isEmpty ? trimmed(mo["slot_key"]) : trimmed(mo["slotKey"])
                        let pinned = (mo["isPinned"] as? Bool) ?? (mo["pinned"] as? Bool) ?? false
                        mems.append(
                            CharacterMemoryEntry(
                                id: trimmed(mo["id"]).isEmpty ? UUID().uuidString : trimmed(mo["id"]),
                                characterId: cid,
                                content: content,
                                keywords: readStringArray(mo["keywords"]),
                                category: cat.isEmpty ? CharacterMemoryEntry.defaultCategory : cat,
                                slotKey: slot,
                                isPinned: pinned,
                                createdAt: now + Int64(j),
                                updatedAt: now + Int64(j)
                            )
                        )
                    }
                }
                parsedChars.append(
                    CharacterCard(
                        id: cid,
                        name: name,
                        aliases: readStringArray(obj["aliases"]),
                        avatarPreset: CharacterAvatarPreset.fromKey(obj["avatarPreset"] as? String),
                        avatarUri: nil,
                        personality: trimmed(obj["personality"]),
                        persona: trimmed(obj["persona"]),
                        openingGreeting: trimmed(obj["openingGreeting"]),
                        memories: mems,
                        createdAt: now + Int64(i),
                        updatedAt: now + Int64(i)
                    )
                )
            }
        }

        var parsedGroups: [CreationGroup] = []
        if let groupsArr = root["groups"] as? [Any] {
            for (i, item) in groupsArr.enumerated() {
                guard let go = item as? [String: Any] else { continue }
                let gid = trimmed(go["id"]).isEmpty ? UUID().uuidString : trimmed(go["id"])
                let gName = trimmed(go["name"])
                parsedGroups.append(
                    CreationGroup(
                        id: gid,
                        name: gName.isEmpty ? "导入的创作项目" : gName,
                        description: trimmed(go["description"]),
                        characterIds: readStringArray(go["characterIds"]),
                        createdAt: now + Int64(i),
                        updatedAt: now + Int64(i)
                    )
                )
            }
        }

        if !parsedGroups.isEmpty || (root["format"] as? String) == formatNuwaFullBackupV1 {
            var loreWithOwnGroup: [WorldbookEntry] = []
            if let arr = root["worldbook"] as? [Any] {
                for (i, item) in arr.enumerated() {
                    guard let obj = item as? [String: Any] else { continue }
                    let rawGid = trimmed(obj["groupId"])
                    let fallbackGid = rawGid.isEmpty ? (parsedGroups.first?.id ?? resolvedGroupId) : rawGid
                    loreWithOwnGroup.append(contentsOf: parseFlexibleLoreArray([obj], groupId: fallbackGid, now: now + Int64(i)))
                }
            }
            if !parsedGroups.isEmpty || !parsedChars.isEmpty || !loreWithOwnGroup.isEmpty {
                return StudioPackagePayload(
                    group: parsedGroups.first,
                    groups: parsedGroups,
                    characters: parsedChars,
                    worldbook: loreWithOwnGroup,
                    sourceFormat: "nuwa_full_backup"
                )
            }
        }

        let parsedLore = (root["worldbook"] as? [Any]).map { parseFlexibleLoreArray($0, groupId: resolvedGroupId, now: now) } ?? []

        let parsedGroup: CreationGroup?
        if let groupObj {
            let explicitIds = readStringArray(groupObj["characterIds"])
            let finalIds = deduplicated(explicitIds + parsedChars.map(\.id))
            let gName = trimmed(groupObj["name"])
            parsedGroup = CreationGroup(
                id: resolvedGroupId,
                name: gName.isEmpty ? "导入的创作项目" : gName,
                description: trimmed(groupObj["description"]),
                characterIds: finalIds,
                createdAt: now,
                updatedAt: now
            )
        } else if targetGroupId == nil && (!parsedChars.isEmpty || !parsedLore.isEmpty) {
            let gName = trimmed(root["name"])
            parsedGroup = CreationGroup(
                id: resolvedGroupId,
                name: gName.isEmpty ? "导入的创作项目" : gName,
                description: trimmed(root["description"]),
                characterIds: parsedChars.map(\.id),
                createdAt: now,
                updatedAt: now
            )
        } else {
            parsedGroup = nil
        }

        if parsedGroup == nil && parsedChars.isEmpty && parsedLore.isEmpty {
            // 3. Fallback: single SillyTavern V1/V2/V3 Character Card JSON
            if let singleCard = CharacterCardImageCodec.parseCharacterCardJson(cleaned) {
                let cid = UUID().uuidString
                let card = CharacterCard(
                    id: cid,
                    name: singleCard.name,
                    aliases: singleCard.aliases,
                    avatarPreset: .inkSword,
                    avatarUri: nil,
                    personality: "",
                    persona: singleCard.persona,
                    openingGreeting: singleCard.openingGreeting,
                    memories: [],
                    createdAt: now,
                    updatedAt: now
                )
                let loreWithGroup = singleCard.embeddedWorldbook.map { entry -> WorldbookEntry in
                    var e = entry
                    e.groupId = resolvedGroupId
                    return e
                }
                let groupForCard: CreationGroup? = (targetGroupId == nil && !loreWithGroup.isEmpty)
                    ? CreationGroup(
                        id: resolvedGroupId,
                        name: singleCard.worldbookName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "\(singleCard.name) · 角色世界书"
                            : singleCard.worldbookName,
                        description: String(singleCard.creatorNotes.prefix(240)),
                        characterIds: [cid],
                        createdAt: now,
                        updatedAt: now
                    )
                    : nil
                return StudioPackagePayload(
                    group: groupForCard,
                    characters: [card],
                    worldbook: loreWithGroup,
                    sourceFormat: "sillytavern_card"
                )
            }
            return nil
        }

        return StudioPackagePayload(
            group: parsedGroup,
            characters: parsedChars,
            worldbook: parsedLore,
            sourceFormat: "nuwa"
        )
    }

    // MARK: - Helpers

    private static func parseFlexibleLoreArray(_ arr: [Any], groupId: String, now: Int64) -> [WorldbookEntry] {
        var out: [WorldbookEntry] = []
        for (i, item) in arr.enumerated() {
            guard let obj = item as? [String: Any] else { continue }
            let content = trimmed(obj["content"])
            if content.isEmpty { continue }
            let title = trimmed(obj["title"]).isEmpty
                ? (trimmed(obj["comment"]).isEmpty ? "设定词条 \(i + 1)" : trimmed(obj["comment"]))
                : trimmed(obj["title"])
            let kws = deduplicated(
                readStringArray(obj["keywords"]) + readStringArray(obj["key"]) + readStringArray(obj["keys"])
            )
            let activation: LoreActivationMode
            if let modeStr = obj["activationMode"] as? String {
                activation = LoreActivationMode.fromKey(modeStr)
            } else if (obj["constant"] as? Bool) == true {
                activation = .always
            } else {
                activation = .keyword
            }
            let visibility = LoreVisibilityScope.fromKey(obj["visibilityScope"] as? String)
            let enabled: Bool
            if let e = obj["enabled"] as? Bool {
                enabled = e
            } else {
                enabled = !((obj["disable"] as? Bool) ?? false)
            }
            let rawPrio = (obj["priority"] as? Int) ?? (obj["order"] as? Int) ?? 60
            let cat = trimmed(obj["category"])
            out.append(
                WorldbookEntry(
                    id: trimmed(obj["id"]).isEmpty ? UUID().uuidString : trimmed(obj["id"]),
                    groupId: groupId,
                    title: title,
                    category: cat.isEmpty ? "设定" : cat,
                    content: content,
                    keywords: kws,
                    activationMode: activation,
                    visibilityScope: visibility,
                    allowedCharacterIds: readStringArray(obj["allowedCharacterIds"]),
                    priority: min(100, max(0, rawPrio)),
                    enabled: enabled,
                    createdAt: now + Int64(i),
                    updatedAt: now + Int64(i)
                )
            )
        }
        return out
    }

    private static func parseSillyTavernEntries(_ raw: Any, groupId: String, now: Int64) -> [WorldbookEntry] {
        var items: [[String: Any]] = []
        if let dict = raw as? [String: Any] {
            for k in dict.keys.sorted() {
                if let obj = dict[k] as? [String: Any] { items.append(obj) }
            }
        } else if let arr = raw as? [Any] {
            items = arr.compactMap { $0 as? [String: Any] }
        }
        var out: [WorldbookEntry] = []
        for (idx, obj) in items.enumerated() {
            let content = trimmed(obj["content"])
            if content.isEmpty { continue }
            let keys = deduplicated(readStringArray(obj["key"]) + readStringArray(obj["keysecondary"]))
            let title = trimmed(obj["comment"]).isEmpty
                ? (trimmed(obj["title"]).isEmpty ? (keys.first ?? "词条 \(idx + 1)") : trimmed(obj["title"]))
                : trimmed(obj["comment"])
            let constant = (obj["constant"] as? Bool) ?? false
            let disabled = (obj["disable"] as? Bool) ?? false
            let order = min(100, max(0, (obj["order"] as? Int) ?? 60))
            out.append(
                WorldbookEntry(
                    id: UUID().uuidString,
                    groupId: groupId,
                    title: title,
                    category: constant ? "常驻法则" : "世界书",
                    content: content,
                    keywords: keys,
                    activationMode: constant ? .always : .keyword,
                    visibilityScope: .allCharacters,
                    priority: order,
                    enabled: !disabled,
                    createdAt: now + Int64(idx),
                    updatedAt: now + Int64(idx)
                )
            )
        }
        return out
    }

    private static func serializePrettyJson(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8)
        else { return "{}" }
        return str
    }

    private static func trimmed(_ any: Any?) -> String {
        (any as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func readStringArray(_ any: Any?) -> [String] {
        guard let arr = any as? [Any] else { return [] }
        return deduplicated(
            arr.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    private static func deduplicated(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }
}
