/// 模块职责：定义角色创作工坊（Character Studio）全链路领域数据模型，涵盖预设头像、角色记忆条目、角色卡、世界书（Lorebook）激活与可见性作用域、创作剧组、会话角色绑定、导演回合调用审计记录及外部角色卡导入草稿。
/// 调用链与依赖：由 `CharacterStudioStore`、`CharacterCreationService`、`DirectorTurn`、`CharacterCardImporter` 及 `ChatHistoryPersistence` 持久化读写与编排，供角色工坊与群像剧场 UI 绑定渲染。
/// 核心约束与不变量：所有跨 Actor 传递的模型均满足 `Sendable`；世界书条目必须通过 `WorldbookEntry.isVisibleToCharacter(_:)` 强制执行角色级机密隔离（`.directorOnly` 与未授权 `.specificCharacters` 严禁注入角色子调用 Prompt，防止角色串戏泄密）。

import Foundation
import SwiftUI

/// 内置古风/现代/奇幻角色预设渐变头像枚举，用于在未上传自定义头像图片时渲染单字徽章与双色渐变背景。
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

    /// 预设头像中心展示的中文单字徽标。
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

    /// 渐变起始色 24-bit RGB 十六进制值。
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

    /// 渐变结束色 24-bit RGB 十六进制值。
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

    /// 由起始色与结束色组成的 SwiftUI 渐变色数组。
    var gradientColors: [Color] {
        [Color(hexRGB: startColorHex), Color(hexRGB: endColorHex)]
    }

    /// 从持久化键值解析预设枚举，空值或未知键值安全回退为 `.inkSword`。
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

/// 角色单条长期记忆记录，支持固定常驻（`isPinned`）、关键词/FTS 检索召回以及基于 `slotKey` 的可变状态覆写。
struct CharacterMemoryEntry: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var characterId: String
    var content: String
    var keywords: [String]
    var category: String
    /// 状态槽位键：非空时表示同一槽位的新状态记忆应就地覆盖旧状态而非无限累加。
    var slotKey: String
    var isPinned: Bool
    var sourceSessionId: String?
    var createdAt: Int64
    var updatedAt: Int64

    static let defaultCategory = "事件"
    static let categories: [String] = ["事件", "关系", "状态", "秘密", "偏好"]
    static let mutableCategories: Set<String> = ["状态", "关系", "秘密"]

    /// 判断该记忆是否属于随剧情演进的可变状态类目（`状态` / `关系` / `秘密` 或显式指定了 `slotKey`）。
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

/// 角色卡核心实体，承载角色名称、别名、头像、性格摘要、详细人设（Persona）、开场白及专属记忆列表。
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

    /// 当前置顶常驻记忆条目数量。
    var pinnedMemoryCount: Int {
        memories.filter { $0.isPinned }.count
    }

    /// 将非空的 `personality` 与 `persona` 以双换行拼接为完整角色人设提示词。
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

/// 世界书（Lorebook）设定条目的触发注入策略。
enum LoreActivationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 始终作为底层世界法则固定注入前缀（利于提高 KV Cache 命中率）。
    case always = "always"
    /// 命中触发关键词或本地全文检索（FTS）时按需动态注入。
    case keyword = "keyword"
    /// 仅在创作主会话（导演视角）显式调取时使用，不自动注入单角色对话。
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

/// 世界书设定条目的知情权与可见性隔离范围。
enum LoreVisibilityScope: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 剧组内所有角色及主控导演会话均可见。
    case allCharacters = "all"
    /// 仅白名单 `allowedCharacterIds` 内的指定角色及主控导演可见，防止无关角色“开天眼”串戏。
    case specificCharacters = "specific"
    /// 仅主控导演会话可见的幕后伏笔或全局机密，任何单角色子调用均不可见。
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

/// 世界书（Worldbook / Lorebook）单条设定记录，隶属于某一创作剧组（`groupId`）。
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

    /// 校验指定角色 ID 是否拥有该世界书设定的知情权（强制拦截 `.directorOnly` 及未授权角色）。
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

/// 创作剧组（世界观分组），聚合同一故事宇宙下的登场角色 ID 列表与专属世界书。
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

/// 聊天会话关联的角色扮演运行模式。
enum SessionRoleMode: String, Codable, Equatable, Sendable {
    /// 1v1 沉浸式单角色直接对话模式。
    case characterChat = "character_chat"
    /// 多角色群像创作/导演编排主会话模式（支持 `[CALL_CHARACTER:...]` 调度子角色）。
    case creationSession = "creation_session"

    static func fromKey(_ key: String?) -> SessionRoleMode {
        guard let k = key?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty else {
            return .creationSession
        }
        return SessionRoleMode(rawValue: k) ?? .creationSession
    }
}

/// 聊天会话与角色工坊实体（单角色或创作剧组）的持久化绑定关系。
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

/// 导演会话中单次子角色演绎调用的执行状态。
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

/// 导演编排回合中触发的子角色调用完整轨迹记录（含注入知识快照、发给角色的指令、角色原始回复、召回统计及耗时），用于 UI 折叠卡片展示与落库回放。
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

/// 单次角色或导演请求构建上下文时的本地知识库与角色记忆检索汇总结果（含因权限隔离被拦截的机密条目名称 `blockedSecretTitles`）。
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

/// 角色工坊导入/导出整包数据载体（支持单剧组或多剧组、角色卡及世界书批量打包与跨端交换）。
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

/// 外部角色卡导入的来源格式分类（SillyTavern PNG V1/V2/V3、CHARX V3 压缩包、JSON 角色卡或 AI 视觉识图提取）。
enum ImportedCharacterSourceKind: String, Sendable {
    case pngCCV3 = "PNG 角色卡 (V3)"
    case pngCharaV2 = "PNG 角色卡 (V2)"
    case pngCharaV1 = "PNG 角色卡 (V1)"
    case charxV3 = "CHARX 角色卡 (V3)"
    case jsonCard = "JSON 角色卡"
    case aiVision = "AI 识图提取"

    var label: String { rawValue }
}

/// 外部角色卡解析后的待确认草稿模型（包含内嵌世界书、备选开场白及原始头像字节）。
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

/// 角色卡导入流程的最终返回结果（成功携带解析草稿与落盘头像路径，失败携带可读错误原因）。
enum CharacterCardImportOutcome: Sendable {
    case success(draft: ImportedCharacterDraft, savedAvatarPath: String?, candidateAvatarPath: String?)
    case failure(String)
}
