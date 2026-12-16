import Foundation
import SwiftUI

enum CharacterAvatarPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case inkSword = "ink_sword"
    case jadeHerb = "jade_herb"
    case crimsonCrown = "crimson_crown"
    case moonScholar = "moon_scholar"
    case cyberNeon = "cyber_neon"
    case amberDetective = "amber_detective"
    case sakuraMuse = "sakura_muse"
    case starOracle = "star_oracle"

    var id: String { rawValue }

    var badgeGlyph: String {
        switch self {
        case .inkSword: return "侠"
        case .jadeHerb: return "药"
        case .crimsonCrown: return "焰"
        case .moonScholar: return "月"
        case .cyberNeon: return "电"
        case .amberDetective: return "探"
        case .sakuraMuse: return "樱"
        case .starOracle: return "星"
        }
    }

    var startColorHex: UInt32 {
        switch self {
        case .inkSword: return 0x1E293B
        case .jadeHerb: return 0x0F766E
        case .crimsonCrown: return 0x991B1B
        case .moonScholar: return 0x312E81
        case .cyberNeon: return 0x1D4ED8
        case .amberDetective: return 0x92400E
        case .sakuraMuse: return 0x9D174D
        case .starOracle: return 0x4C1D95
        }
    }

    var endColorHex: UInt32 {
        switch self {
        case .inkSword: return 0x334155
        case .jadeHerb: return 0x14B8A6
        case .crimsonCrown: return 0xDC2626
        case .moonScholar: return 0x6366F1
        case .cyberNeon: return 0x06B6D4
        case .amberDetective: return 0xD97706
        case .sakuraMuse: return 0xEC4899
        case .starOracle: return 0x8B5CF6
        }
    }

    var gradientColors: [Color] {
        [Color(hexRGB: startColorHex), Color(hexRGB: endColorHex)]
    }

    static func fromKey(_ key: String?) -> CharacterAvatarPreset {
        guard let k = key?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else {
            return .inkSword
        }
        return CharacterAvatarPreset(rawValue: k) ?? .inkSword
    }
}

private extension Color {
    init(hexRGB: UInt32) {
        let r = Double((hexRGB >> 16) & 0xFF) / 255.0
        let g = Double((hexRGB >> 8) & 0xFF) / 255.0
        let b = Double(hexRGB & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

struct CharacterMemoryEntry: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var characterId: String
    var content: String
    var keywords: [String]
    var category: String
    var slotKey: String
    var isPinned: Bool
    var sourceSessionId: String?
    var createdAt: Int64
    var updatedAt: Int64

    static let defaultCategory = "事件"
    static let categories: [String] = ["事件", "关系", "状态", "秘密", "偏好"]
    static let mutableCategories: Set<String> = ["状态", "关系", "秘密"]

    var isMutableStateCategory: Bool {
        Self.mutableCategories.contains(category) || !slotKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(
        id: String = UUID().uuidString,
        characterId: String,
        content: String,
        keywords: [String] = [],
        category: String = CharacterMemoryEntry.defaultCategory,
        slotKey: String = "",
        isPinned: Bool = false,
        sourceSessionId: String? = nil,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.characterId = characterId
        self.content = content
        self.keywords = keywords
        self.category = category
        self.slotKey = slotKey
        self.isPinned = isPinned
        self.sourceSessionId = sourceSessionId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

struct CharacterCard: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var aliases: [String]
    var avatarPreset: CharacterAvatarPreset
    var avatarUri: String?
    var personality: String
    var persona: String
    var openingGreeting: String
    var memories: [CharacterMemoryEntry]
    var createdAt: Int64
    var updatedAt: Int64

    var pinnedMemoryCount: Int {
        memories.filter { $0.isPinned }.count
    }

    var combinedPersona: String {
        [personality.trimmingCharacters(in: .whitespacesAndNewlines),
         persona.trimmingCharacters(in: .whitespacesAndNewlines)]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        aliases: [String] = [],
        avatarPreset: CharacterAvatarPreset = .inkSword,
        avatarUri: String? = nil,
        personality: String = "",
        persona: String,
        openingGreeting: String = "",
        memories: [CharacterMemoryEntry] = [],
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.avatarPreset = avatarPreset
        self.avatarUri = avatarUri
        self.personality = personality
        self.persona = persona
        self.openingGreeting = openingGreeting
        self.memories = memories
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

enum LoreActivationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case always = "always"
    case keyword = "keyword"
    case manualOnly = "manual"

    var id: String { rawValue }

    var labelZh: String {
        switch self {
        case .always: return "常驻生效"
        case .keyword: return "关键词/检索触发"
        case .manualOnly: return "仅主控按需调取"
        }
    }

    var descZh: String {
        switch self {
        case .always: return "作为底层法则固定注入（高缓存命中）"
        case .keyword: return "命中触发词或本地 FTS4 知识检索时动态载入"
        case .manualOnly: return "不自动触发，仅供创作主会话按需抽取"
        }
    }

    static func fromKey(_ key: String?) -> LoreActivationMode {
        guard let k = key?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else {
            return .keyword
        }
        return LoreActivationMode(rawValue: k) ?? .keyword
    }
}

enum LoreVisibilityScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case allCharacters = "all"
    case specificCharacters = "specific"
    case directorOnly = "director"

    var id: String { rawValue }

    var labelZh: String {
        switch self {
        case .allCharacters: return "全员知晓"
        case .specificCharacters: return "指定角色知晓"
        case .directorOnly: return "仅主会话(导演)机密"
        }
    }

    var descZh: String {
        switch self {
        case .allCharacters: return "主会话与所有登场角色均可见"
        case .specificCharacters: return "仅勾选的知情角色与主会话可见（防其他角色串戏）"
        case .directorOnly: return "隐藏伏笔/幕后真相，角色接口不可直接窥探"
        }
    }

    static func fromKey(_ key: String?) -> LoreVisibilityScope {
        guard let k = key?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else {
            return .allCharacters
        }
        return LoreVisibilityScope(rawValue: k) ?? .allCharacters
    }
}

struct WorldbookEntry: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var groupId: String
    var title: String
    var category: String
    var content: String
    var keywords: [String]
    var activationMode: LoreActivationMode
    var visibilityScope: LoreVisibilityScope
    var allowedCharacterIds: [String]
    var priority: Int
    var enabled: Bool
    var createdAt: Int64
    var updatedAt: Int64

    func isVisibleToCharacter(_ characterId: String) -> Bool {
        switch visibilityScope {
        case .allCharacters: return true
        case .specificCharacters: return allowedCharacterIds.contains(characterId)
        case .directorOnly: return false
        }
    }

    init(
        id: String = UUID().uuidString,
        groupId: String,
        title: String,
        category: String = "设定",
        content: String,
        keywords: [String] = [],
        activationMode: LoreActivationMode = .keyword,
        visibilityScope: LoreVisibilityScope = .allCharacters,
        allowedCharacterIds: [String] = [],
        priority: Int = 50,
        enabled: Bool = true,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.groupId = groupId
        self.title = title
        self.category = category
        self.content = content
        self.keywords = keywords
        self.activationMode = activationMode
        self.visibilityScope = visibilityScope
        self.allowedCharacterIds = allowedCharacterIds
        self.priority = priority
        self.enabled = enabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

struct CreationGroup: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var description: String
    var characterIds: [String]
    var createdAt: Int64
    var updatedAt: Int64

    init(
        id: String = UUID().uuidString,
        name: String,
        description: String = "",
        characterIds: [String] = [],
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.characterIds = characterIds
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

enum SessionRoleMode: String, Codable, Equatable, Sendable {
    case characterChat = "character_chat"
    case creationSession = "creation_session"

    static func fromKey(_ key: String?) -> SessionRoleMode {
        guard let k = key?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else {
            return .creationSession
        }
        return SessionRoleMode(rawValue: k) ?? .creationSession
    }
}

struct SessionCreationBinding: Codable, Equatable, Sendable {
    var sessionId: String
    var mode: SessionRoleMode
    var groupId: String?
    var characterId: String?
    var createdAt: Int64

    init(
        sessionId: String,
        mode: SessionRoleMode,
        groupId: String? = nil,
        characterId: String? = nil,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.sessionId = sessionId
        self.mode = mode
        self.groupId = groupId
        self.characterId = characterId
        self.createdAt = createdAt
    }
}

enum CharacterCallStatus: String, Codable, Equatable, Sendable {
    case streaming = "streaming"
    case done = "done"
    case error = "error"

    static func fromKey(_ key: String?) -> CharacterCallStatus {
        guard let k = key?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else {
            return .done
        }
        return CharacterCallStatus(rawValue: k) ?? .done
    }
}

struct CharacterInvocationRecord: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var sessionId: String
    var assistantMessageId: String
    var characterId: String
    var characterName: String
    var avatarPreset: CharacterAvatarPreset
    var avatarUri: String?
    var injectedKnowledge: String
    var promptToCharacter: String
    var characterReply: String
    var recalledMemoriesUsed: Int
    var triggeredLoreTitles: [String]
    var status: CharacterCallStatus
    var elapsedMs: Int64?
    var seqOrder: Int
    var createdAt: Int64

    init(
        id: String = UUID().uuidString,
        sessionId: String,
        assistantMessageId: String,
        characterId: String,
        characterName: String,
        avatarPreset: CharacterAvatarPreset = .inkSword,
        avatarUri: String? = nil,
        injectedKnowledge: String = "",
        promptToCharacter: String = "",
        characterReply: String = "",
        recalledMemoriesUsed: Int = 0,
        triggeredLoreTitles: [String] = [],
        status: CharacterCallStatus = .streaming,
        elapsedMs: Int64? = nil,
        seqOrder: Int = 0,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.sessionId = sessionId
        self.assistantMessageId = assistantMessageId
        self.characterId = characterId
        self.characterName = characterName
        self.avatarPreset = avatarPreset
        self.avatarUri = avatarUri
        self.injectedKnowledge = injectedKnowledge
        self.promptToCharacter = promptToCharacter
        self.characterReply = characterReply
        self.recalledMemoriesUsed = recalledMemoriesUsed
        self.triggeredLoreTitles = triggeredLoreTitles
        self.status = status
        self.elapsedMs = elapsedMs
        self.seqOrder = seqOrder
        self.createdAt = createdAt
    }
}

struct KnowledgeRetrievalResult: Equatable, Sendable {
    var pinnedLore: [WorldbookEntry] = []
    var triggeredLore: [WorldbookEntry] = []
    var ftsRecalledLore: [WorldbookEntry] = []
    var pinnedMemories: [CharacterMemoryEntry] = []
    var activeStateMemories: [CharacterMemoryEntry] = []
    var recalledMemories: [CharacterMemoryEntry] = []
    var blockedSecretTitles: [String] = []

    var totalHitCount: Int {
        pinnedLore.count + triggeredLore.count + ftsRecalledLore.count
            + pinnedMemories.count + activeStateMemories.count + recalledMemories.count
    }

    var allMatchedLoreTitles: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for entry in pinnedLore + triggeredLore + ftsRecalledLore {
            if seen.insert(entry.title).inserted {
                out.append(entry.title)
            }
        }
        return out
    }
}

struct StudioPackagePayload: Sendable {
    var group: CreationGroup?
    var groups: [CreationGroup]
    var characters: [CharacterCard]
    var worldbook: [WorldbookEntry]
    var sourceFormat: String

    var uniqueGroups: [CreationGroup] {
        var ids = Set<String>()
        return ([group].compactMap { $0 } + groups).filter { ids.insert($0.id).inserted }
    }

    init(
        group: CreationGroup? = nil,
        groups: [CreationGroup] = [],
        characters: [CharacterCard] = [],
        worldbook: [WorldbookEntry] = [],
        sourceFormat: String = "nuwa"
    ) {
        self.group = group
        self.groups = groups
        self.characters = characters
        self.worldbook = worldbook
        self.sourceFormat = sourceFormat
    }
}

enum ImportedCharacterSourceKind: String, Sendable {
    case pngCCV3 = "PNG 角色卡 (V3)"
    case pngCharaV2 = "PNG 角色卡 (V2)"
    case pngCharaV1 = "PNG 角色卡 (V1)"
    case charxV3 = "CHARX 角色卡 (V3)"
    case jsonCard = "JSON 角色卡"
    case aiVision = "AI 识图提取"

    var label: String { rawValue }
}

struct ImportedCharacterDraft: Sendable {
    var name: String
    var aliases: [String]
    var persona: String
    var openingGreeting: String
    var alternateGreetings: [String]
    var embeddedWorldbook: [WorldbookEntry]
    var worldbookName: String
    var creatorNotes: String
    var avatarImageBytes: Data?
    var avatarExt: String
    var sourceKind: ImportedCharacterSourceKind

    init(
        name: String,
        aliases: [String] = [],
        persona: String,
        openingGreeting: String = "",
        alternateGreetings: [String] = [],
        embeddedWorldbook: [WorldbookEntry] = [],
        worldbookName: String = "",
        creatorNotes: String = "",
        avatarImageBytes: Data? = nil,
        avatarExt: String = "png",
        sourceKind: ImportedCharacterSourceKind
    ) {
        self.name = name
        self.aliases = aliases
        self.persona = persona
        self.openingGreeting = openingGreeting
        self.alternateGreetings = alternateGreetings
        self.embeddedWorldbook = embeddedWorldbook
        self.worldbookName = worldbookName
        self.creatorNotes = creatorNotes
        self.avatarImageBytes = avatarImageBytes
        self.avatarExt = avatarExt
        self.sourceKind = sourceKind
    }
}

enum CharacterCardImportOutcome: Sendable {
    case success(draft: ImportedCharacterDraft, savedAvatarPath: String?, candidateAvatarPath: String?)
    case failure(String)
}
