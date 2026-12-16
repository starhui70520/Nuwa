import Foundation

enum StudioImportError: LocalizedError {
    case missingTarget, multipleGroups, ambiguousReferences

    var errorDescription: String? {
        switch self {
        case .missingTarget: return "目标项目已不存在，请重新选择项目。"
        case .multipleGroups: return "这个备份包含多个项目，请从设置页整体导入。"
        case .ambiguousReferences: return "项目中的角色、记忆或世界书标识重复或缺失，未写入数据。"
        }
    }
}

struct StudioWriteResult: Sendable {
    let resolved: StudioPackagePayload
    let snapshot: StudioPackagePayload
}

/// Both source resolution and writes use one SQLite snapshot. The external
/// package never acquires the edit privileges of the local character editor.
struct StudioImportPlan {
    let resolved: StudioPackagePayload
    let changes: StudioPackagePayload

    init(_ payload: StudioPackagePayload, target: String?, local: StudioPackagePayload,
         reservedMemoryIDs: Set<String> = []) throws {
        let sourceGroups = payload.uniqueGroups
        guard target == nil || sourceGroups.count <= 1 else { throw StudioImportError.multipleGroups }
        if let group = payload.group, let also = payload.groups.first(where: { $0.id == group.id }), group != also {
            throw StudioImportError.ambiguousReferences
        }
        try Self.validate(payload.groups.map(\.id))
        try Self.validate(sourceGroups.map(\.id))
        try Self.validate(payload.characters.map(\.id))
        try Self.validate(payload.characters.flatMap { $0.memories.map(\.id) })
        try Self.validate(payload.worldbook.map(\.id))

        let localCards = try Self.index(local.characters)
        let localGroups = try Self.index(local.groups)
        let localLore = try Self.index(local.worldbook)
        var memoryIDs = reservedMemoryIDs.union(local.characters.flatMap { $0.memories.map(\.id) })
        var cards = IdentityMap(reserving: payload.characters.map(\.id))
        var groups = IdentityMap(reserving: sourceGroups.map(\.id))
        var lore = IdentityMap(reserving: payload.worldbook.map(\.id))
        var changes = StudioPackagePayload()
        var resolved = StudioPackagePayload(sourceFormat: payload.sourceFormat)

        for var card in payload.characters {
            // Package avatar paths and session IDs belong to the source device.
            card.avatarUri = nil
            var slots: [String] = []
            for index in card.memories.indices {
                let slot = CharacterCreationService.normalizeSlotKey(card.memories[index].slotKey)
                if !slot.isEmpty {
                    guard !slots.contains(where: { CharacterCreationService.slotsMatch($0, slot) }) else {
                        throw StudioImportError.ambiguousReferences
                    }
                    slots.append(slot)
                    card.memories[index].isPinned = false
                }
                card.memories[index].slotKey = slot
                card.memories[index].sourceSessionId = nil
            }
            let id = cards.resolve(card.id, local: localCards) { Self.sameCard($0, card) }
            if let existing = localCards[id] {
                resolved.characters.append(existing)
                continue
            }
            card.id = id
            for index in card.memories.indices {
                var mid = card.memories[index].id
                while !memoryIDs.insert(mid).inserted { mid = UUID().uuidString }
                card.memories[index].id = mid
                card.memories[index].characterId = id
            }
            changes.characters.append(card)
            resolved.characters.append(card)
        }

        if let target {
            guard var group = localGroups[target] else { throw StudioImportError.missingTarget }
            let importedCast = try cards.remap(sourceGroups.first?.characterIds ?? [])
            // Empty is an explicit all-characters roster. Never narrow it by
            // appending one ID. Explicit rosters retain their order and members.
            if !group.characterIds.isEmpty {
                var members = Set(group.characterIds)
                for id in importedCast + resolved.characters.map(\.id) where members.insert(id).inserted {
                    group.characterIds.append(id)
                }
            }
            if group != localGroups[target] { changes.groups.append(group) }
            resolved.groups.append(group)
        } else {
            for var group in sourceGroups {
                group.characterIds = try cards.remap(group.characterIds)
                let id = groups.resolve(group.id, local: localGroups) {
                    $0.name == group.name && $0.description == group.description && $0.characterIds == group.characterIds
                }
                group.id = id
                if localGroups[id] == nil { changes.groups.append(group) }
                resolved.groups.append(localGroups[id] ?? group)
            }
        }
        resolved.group = resolved.groups.first

        for var entry in payload.worldbook {
            if let target {
                entry.groupId = target
            } else if let id = groups.ids[entry.groupId] {
                entry.groupId = id
            } else if entry.groupId.isEmpty, resolved.groups.count == 1, let only = resolved.group {
                entry.groupId = only.id
            } else {
                throw StudioImportError.ambiguousReferences
            }
            // A deleted/foreign character must never gain access through a
            // matching local ID. An empty specificCharacters list stays private.
            entry.allowedCharacterIds = entry.allowedCharacterIds.compactMap { cards.ids[$0] }
            let id = lore.resolve(entry.id, local: localLore) { existing in
                var comparable = entry
                comparable.id = existing.id
                comparable.createdAt = existing.createdAt
                comparable.updatedAt = existing.updatedAt
                return comparable == existing
            }
            entry.id = id
            if localLore[id] == nil { changes.worldbook.append(entry) }
            resolved.worldbook.append(localLore[id] ?? entry)
        }
        self.changes = changes
        self.resolved = resolved
    }

    /// An explicit local edit may update its own card, never replace another
    /// project's roster with a stale copy captured when the form opened.
    static func localEdit(_ payload: StudioPackagePayload, target: String?, local: StudioPackagePayload) throws -> StudioPackagePayload {
        guard payload.characters.count == 1, let card = payload.characters.first else {
            throw StudioImportError.ambiguousReferences
        }
        var changes = StudioPackagePayload(characters: [card])
        if let target {
            guard var group = local.groups.first(where: { $0.id == target }) else { throw StudioImportError.missingTarget }
            if !group.characterIds.isEmpty && !group.characterIds.contains(card.id) {
                group.characterIds.append(card.id)
                group.updatedAt = max(group.updatedAt, card.updatedAt)
                changes.groups.append(group)
            }
        } else {
            for group in payload.groups {
                guard !local.groups.contains(where: { $0.id == group.id }) else {
                    throw StudioImportError.ambiguousReferences
                }
                changes.groups.append(group)
            }
        }
        var ids = Set(local.worldbook.map(\.id))
        for var entry in payload.worldbook {
            guard entry.groupId == target || changes.groups.contains(where: { $0.id == entry.groupId }) else {
                throw StudioImportError.missingTarget
            }
            while !ids.insert(entry.id).inserted { entry.id = UUID().uuidString }
            changes.worldbook.append(entry)
        }
        return changes
    }

    private static func validate(_ ids: [String]) throws {
        guard ids.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }), Set(ids).count == ids.count else {
            throw StudioImportError.ambiguousReferences
        }
    }

    private static func index<T: Identifiable>(_ items: [T]) throws -> [String: T] where T.ID == String {
        try validate(items.map(\.id))
        return Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
    }

    private static func sameCard(_ lhs: CharacterCard, _ rhs: CharacterCard) -> Bool {
        guard lhs.name == rhs.name, lhs.aliases == rhs.aliases, lhs.avatarPreset == rhs.avatarPreset,
              lhs.combinedPersona == rhs.combinedPersona, lhs.openingGreeting == rhs.openingGreeting,
              lhs.memories.count == rhs.memories.count else { return false }
        var unmatched = lhs.memories
        for memory in rhs.memories {
            guard let offset = unmatched.firstIndex(where: {
                $0.content == memory.content && $0.keywords == memory.keywords && $0.category == memory.category &&
                $0.slotKey == memory.slotKey && $0.isPinned == memory.isPinned
            }) else { return false }
            unmatched.remove(at: offset)
        }
        return true
    }

    private struct IdentityMap {
        private let reserved: Set<String>
        private var used = Set<String>()
        private(set) var ids: [String: String] = [:]

        init(reserving ids: [String]) { reserved = Set(ids) }

        mutating func resolve<T>(_ original: String, local: [String: T], matches: (T) -> Bool) -> String {
            // Deterministic collision names allow a retry after an interrupted
            // presentation to reuse the committed row even if dates changed.
            var candidate = original
            var suffix = 0
            while used.contains(candidate) || (candidate != original && reserved.contains(candidate))
                    || local[candidate].map({ !matches($0) }) == true {
                suffix += 1
                candidate = "\(original)-import-\(suffix)"
            }
            used.insert(candidate)
            ids[original] = candidate
            return candidate
        }

        func remap(_ sources: [String]) throws -> [String] {
            var result: [String] = [], seen = Set<String>()
            for source in sources {
                guard let id = ids[source] else { throw StudioImportError.ambiguousReferences }
                if seen.insert(id).inserted { result.append(id) }
            }
            return result
        }
    }
}
