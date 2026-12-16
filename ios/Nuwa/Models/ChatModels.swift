import Foundation
import SwiftUI
import UIKit

enum ApiProtocol: String, Codable, CaseIterable, Identifiable {
    case openai
    case anthropic
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openai: "OpenAI 兼容"
        case .anthropic: "Anthropic 兼容"
        case .gemini: "Google Gemini"
        }
    }
}

enum SpeechEngineOption: String, Codable, CaseIterable, Identifiable {
    case auto
    case native
    case cloud

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: "自动"
        case .native: "设备原生"
        case .cloud: "云端"
        }
    }
}

enum ThemePreference: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var uiInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }
}

enum VisualEffectMode: String, Codable, CaseIterable, Identifiable {
    case auto
    case smooth
    case visual

    var id: String { rawValue }

    func displayName(locale: AppLocale = .zhCN) -> String {
        switch self {
        case .auto: return L10n.t("visualModeAuto", locale: locale)
        case .smooth: return L10n.t("visualModeSmooth", locale: locale)
        case .visual: return L10n.t("visualModeVisual", locale: locale)
        }
    }
}

enum NuwaVisualTier: Equatable {
    case smooth
    case visual
}

struct GrantedCreditLot: Codable, Equatable, Identifiable {
    let id: String
    let remainingBalance: String
    let expiresAt: String?
    let channelScope: String
}

struct AccountBalance: Codable, Equatable {
    let currency: String
    let totalBalance: String
    let formatted: String
    let isAvailable: Bool
    var grantedBalance: String? = nil
    var toppedUpBalance: String? = nil
    var grantedLots: [GrantedCreditLot]? = nil
    var dailyQuotaMode: String? = nil
    var unlimited: Bool? = nil
}

struct RankChordAccountUser: Codable, Equatable {
    let id: String
    var username: String
    var canChangeUsername: Bool?
    var nickname: String
    var avatarUrl: String?
    var primaryEmail: String
    var gender: String?
    var genderCustom: String?
    var birthday: String?
    var hasPassword: Bool?
    var mfaEnabled: Bool?
    var mfaEmailEnabled: Bool?
    var totpEnabled: Bool?
    var status: String?
    var createdAt: String?

    var displayName: String {
        let trimmedNick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNick.isEmpty { return trimmedNick }
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty { return trimmedUser }
        return primaryEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case username
        case canChangeUsername = "can_change_username"
        case nickname
        case avatarUrl = "avatar_url"
        case primaryEmail = "primary_email"
        case gender
        case genderCustom = "gender_custom"
        case birthday
        case hasPassword = "has_password"
        case mfaEnabled = "mfa_enabled"
        case mfaEmailEnabled = "mfa_email_enabled"
        case totpEnabled = "totp_enabled"
        case status
        case createdAt = "created_at"
    }
}

struct ProviderPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let apiProtocol: ApiProtocol
    let baseUrl: String
    let defaultModel: String

    static let presets: [ProviderPreset] = [
        ProviderPreset(
            id: "deepseek",
            name: "DeepSeek 官方 (Anthropic)",
            apiProtocol: .anthropic,
            baseUrl: "https://api.deepseek.com",
            defaultModel: "deepseek-flash"
        ),
        ProviderPreset(
            id: "deepseek-openai",
            name: "DeepSeek (OpenAI 兼容)",
            apiProtocol: .openai,
            baseUrl: "https://api.deepseek.com",
            defaultModel: "deepseek-chat"
        ),
        ProviderPreset(
            id: "openai",
            name: "OpenAI 兼容中转",
            apiProtocol: .openai,
            baseUrl: "https://api.openai.com/v1",
            defaultModel: "gpt-4o-mini"
        ),
        ProviderPreset(
            id: "anthropic",
            name: "Anthropic 官方",
            apiProtocol: .anthropic,
            baseUrl: "https://api.anthropic.com",
            defaultModel: "claude-sonnet-4-20250514"
        ),
        ProviderPreset(
            id: "gemini",
            name: "Google Gemini 官方",
            apiProtocol: .gemini,
            baseUrl: "https://generativelanguage.googleapis.com",
            defaultModel: "gemini-flash-latest"
        ),
    ]
}

// MARK: - Attachments

struct FileAttachment: Identifiable, Codable, Equatable {
    let id: String
    var serverId: String?
    /// 归属渠道作用域（协议 + 归一化域名 + 凭据指纹），防止切换服务商/账号后误把 A 平台的 file_id 发给 B 平台。
    var serverIdScope: String?
    let name: String
    let size: Int
    let isImage: Bool
    var mimeType: String
    var localFileName: String?
    /// Absent on older backups. Current-turn delivery is independent of history consent.
    var excludeFromMemory: Bool?

    init(
        id: String = UUID().uuidString,
        serverId: String? = nil,
        serverIdScope: String? = nil,
        name: String,
        size: Int,
        isImage: Bool,
        mimeType: String = "",
        localFileName: String? = nil,
        excludeFromMemory: Bool? = nil
    ) {
        self.id = id
        self.serverId = serverId
        self.serverIdScope = serverIdScope
        self.name = name
        self.size = size
        self.isImage = isImage
        self.mimeType = mimeType
        self.localFileName = localFileName
        self.excludeFromMemory = excludeFromMemory
    }
}

enum DraftUploadStatus: Equatable {
    case uploading
    case done
    case failed(String)
}

struct DraftAttachment: Identifiable, Equatable {
    let id: String
    var file: FileAttachment
    var status: DraftUploadStatus
    var sourcePhotoAssetId: String? = nil
}

struct DraftEntry: Equatable {
    var text: String = ""
    var attachments: [DraftAttachment] = []
}

// MARK: - Structured Reply Blocks (1:1 chat-demo/src/services/chat/types.ts)

struct TextCitation: Identifiable, Codable, Equatable {
    var id: String { "\(url)-\(title ?? "")" }
    let url: String
    let title: String?
    let citedText: String?
}

struct WebSearchResultItem: Identifiable, Codable, Equatable {
    var id: String { url }
    let url: String
    let title: String
    let snippet: String?
    let siteName: String?
    let siteIcon: String?
    let pageAge: String?
}

struct WebFetchResultInfo: Codable, Equatable {
    let url: String?
    let title: String?
    let publishedAt: String?
    let errorCode: String?
    var documentText: String? = nil
}

struct ServerToolUseInfo: Codable, Equatable {
    let id: String
    let name: String
    let kind: String // search, deep_search, read_link, image_search
    let action: String // search, open_page, read_link, find_in_page
    let queries: [String]
    let url: String?
    let pattern: String?
}

enum ReplyBlock: Identifiable, Codable, Equatable {
    case thinking(id: UUID, text: String, signature: String?, startedAt: Date?, endedAt: Date?, elapsedSeconds: Double?)
    case text(id: UUID, text: String, citations: [TextCitation], isTemplate: Bool)
    case serverToolUse(id: UUID, info: ServerToolUseInfo)
    case webSearchResult(id: UUID, toolUseId: String, kind: String, items: [WebSearchResultItem], errorCode: String?)
    case webFetchResult(id: UUID, toolUseId: String, kind: String, result: WebFetchResultInfo, signature: String?)

    var id: UUID {
        switch self {
        case .thinking(let id, _, _, _, _, _),
             .text(let id, _, _, _),
             .serverToolUse(let id, _),
             .webSearchResult(let id, _, _, _, _),
             .webFetchResult(let id, _, _, _, _):
            return id
        }
    }
}

enum CompactionSource: String, Codable, Equatable {
    case auto
    case manual
}

struct CompactionSpan: Identifiable, Codable, Equatable {
    let id: UUID
    let startMessageId: UUID
    let endMessageId: UUID
    var title: String
    var summary: String
    var keywords: [String]?
    var editedByUser: Bool?
    var disabled: Bool? = nil
    let source: CompactionSource
    let coveredRounds: Int
    let originalTokensEstimate: Int
    var summaryTokensEstimate: Int
    let model: String?
    let createdAt: Date
    var updatedAt: Date
    var archiveID: String? = nil
    var archiveCreatedAtMS: Int64? = nil
}

struct RecalledMemory: Codable, Equatable {
    let roundNumbers: [Int]
    let spanTitles: [String]
    let blockText: String?
}

struct MessageTokenUsage: Codable, Equatable {
    var inputTokens: Int?
    var outputTokens: Int?
    var cachedInputTokens: Int? = nil
    /// Billing may add several calls. Window usage must come from one response.
    var lastRequestInputTokens: Int? = nil
    var containsMultipleCalls: Bool? = nil
    var compactionVersion: Int64? = nil

    var measuredInput: Int? {
        let value = lastRequestInputTokens ?? (containsMultipleCalls == true ? nil : inputTokens)
        return value.flatMap { $0 > 0 ? $0 : nil }
    }

    static func combined(first: Self?, last: Self) -> Self {
        func sum(_ a: Int?, _ b: Int?) -> Int? {
            guard a != nil || b != nil else { return nil }
            return (a ?? 0) + (b ?? 0)
        }
        return Self(
            inputTokens: sum(first?.inputTokens, last.inputTokens),
            outputTokens: sum(first?.outputTokens, last.outputTokens),
            cachedInputTokens: sum(first?.cachedInputTokens, last.cachedInputTokens),
            lastRequestInputTokens: last.measuredInput ?? first?.measuredInput,
            containsMultipleCalls: true,
            compactionVersion: last.compactionVersion ?? first?.compactionVersion
        )
    }
}

enum ReplyStatus: String, Codable {
    case pending
    case streaming
    case done
    case stopped
    case error
}

enum MessageRole: String, Codable {
    case user
    case assistant
    case system
}

struct ChatMessage: Identifiable, Codable, Equatable {
    let id: UUID
    var parentId: UUID?
    var selectedChildId: UUID?
    let role: MessageRole
    var content: String
    var reasoning: String
    var thinkingSeconds: Double?
    var files: [FileAttachment]
    var blocks: [ReplyBlock]
    var status: ReplyStatus
    var stopReason: String?
    var thinkingEnabled: Bool
    var searchEnabled: Bool
    var prefixEnabled: Bool
    var latestReminder: String?
    var recalledMemory: RecalledMemory?
    var usage: MessageTokenUsage?
    var model: String?
    var billingSource: String?
    var createdAt: Date
    var errorMessage: String?
    // Only the first message of a branching v3 ZIP entry carries this hint.
    // Keep it out of the catalog and out of the identity of cloned messages.
    var archiveEntryDigest: Data? = nil

    func reidentified(as newID: UUID) -> ChatMessage {
        ChatMessage(
            id: newID, parentId: parentId, selectedChildId: selectedChildId, role: role,
            content: content, reasoning: reasoning, thinkingSeconds: thinkingSeconds,
            files: files, blocks: blocks, status: status, stopReason: stopReason,
            thinkingEnabled: thinkingEnabled, searchEnabled: searchEnabled, prefixEnabled: prefixEnabled,
            latestReminder: latestReminder, recalledMemory: recalledMemory, usage: usage, model: model,
            billingSource: billingSource, createdAt: createdAt, errorMessage: errorMessage
        )
    }

    var isStreaming: Bool {
        status == .streaming || status == .pending
    }

    var fullTextContent: String {
        if role == .assistant && !blocks.isEmpty {
            let joined = blocks.compactMap { block -> String? in
                if case .text(_, let t, _, _) = block { return t }
                return nil
            }.joined()
            if !joined.isEmpty { return joined }
        }
        return content
    }

    var fullThinkingContent: String {
        if role == .assistant && !blocks.isEmpty {
            let joined = blocks.compactMap { block -> String? in
                if case .thinking(_, let t, _, _, _, _) = block { return t }
                return nil
            }.joined(separator: "\n")
            if !joined.isEmpty { return joined }
        }
        return reasoning
    }

    var allSearchResults: [WebSearchResultItem] {
        var seen = Set<String>()
        var out: [WebSearchResultItem] = []
        for block in blocks {
            if case .webSearchResult(_, _, _, let items, _) = block {
                for item in items where !seen.contains(item.url) {
                    seen.insert(item.url)
                    out.append(item)
                }
            }
        }
        return out
    }

    var canContinueReply: Bool {
        guard role == .assistant, prefixEnabled else { return false }
        if stopReason == "refusal" || stopReason == "tool_use" { return false }
        let hasServerTools = blocks.contains { block in
            switch block {
            case .serverToolUse, .webSearchResult, .webFetchResult: return true
            case .text(_, _, _, let isTemplate): return isTemplate
            default: return false
            }
        }
        if hasServerTools { return false }
        return status == .stopped
            || (status == .done && stopReason == "max_tokens")
            || (status == .error && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    init(
        id: UUID = UUID(),
        parentId: UUID? = nil,
        selectedChildId: UUID? = nil,
        role: MessageRole,
        content: String,
        reasoning: String = "",
        thinkingSeconds: Double? = nil,
        files: [FileAttachment] = [],
        blocks: [ReplyBlock] = [],
        status: ReplyStatus = .done,
        stopReason: String? = nil,
        thinkingEnabled: Bool = false,
        searchEnabled: Bool = false,
        prefixEnabled: Bool = true,
        latestReminder: String? = nil,
        recalledMemory: RecalledMemory? = nil,
        usage: MessageTokenUsage? = nil,
        model: String? = nil,
        billingSource: String? = nil,
        createdAt: Date = Date(),
        isStreaming: Bool = false,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.parentId = parentId
        self.selectedChildId = selectedChildId
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.thinkingSeconds = thinkingSeconds
        self.files = files
        self.blocks = blocks
        self.status = isStreaming ? .streaming : status
        self.stopReason = stopReason
        self.thinkingEnabled = thinkingEnabled
        self.searchEnabled = searchEnabled
        self.prefixEnabled = prefixEnabled
        self.latestReminder = latestReminder
        self.recalledMemory = recalledMemory
        self.usage = usage
        self.model = model
        self.billingSource = billingSource
        self.createdAt = createdAt
        self.errorMessage = errorMessage
    }

    enum CodingKeys: String, CodingKey {
        case id, parentId, selectedChildId, role, content, reasoning, thinkingSeconds
        case files, blocks, status, stopReason, thinkingEnabled, searchEnabled, prefixEnabled
        case latestReminder, recalledMemory, usage, model, billingSource, createdAt, errorMessage, archiveEntryDigest
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        parentId = try c.decodeIfPresent(UUID.self, forKey: .parentId)
        selectedChildId = try c.decodeIfPresent(UUID.self, forKey: .selectedChildId)
        role = try c.decode(MessageRole.self, forKey: .role)
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning) ?? ""
        thinkingSeconds = try c.decodeIfPresent(Double.self, forKey: .thinkingSeconds)
        files = try c.decodeIfPresent([FileAttachment].self, forKey: .files) ?? []
        blocks = try c.decodeIfPresent([ReplyBlock].self, forKey: .blocks) ?? []
        let decodedStatus = try c.decodeIfPresent(ReplyStatus.self, forKey: .status) ?? .done
        status = (decodedStatus == .streaming || decodedStatus == .pending) ? .stopped : decodedStatus
        stopReason = try c.decodeIfPresent(String.self, forKey: .stopReason)
        thinkingEnabled = try c.decodeIfPresent(Bool.self, forKey: .thinkingEnabled) ?? false
        searchEnabled = try c.decodeIfPresent(Bool.self, forKey: .searchEnabled) ?? false
        prefixEnabled = try c.decodeIfPresent(Bool.self, forKey: .prefixEnabled) ?? true
        latestReminder = try c.decodeIfPresent(String.self, forKey: .latestReminder)
        recalledMemory = try c.decodeIfPresent(RecalledMemory.self, forKey: .recalledMemory)
        usage = try c.decodeIfPresent(MessageTokenUsage.self, forKey: .usage)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        billingSource = try c.decodeIfPresent(String.self, forKey: .billingSource)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        if c.contains(.archiveEntryDigest), let digest = try? c.decode(Data.self, forKey: .archiveEntryDigest), digest.count == 32 {
            archiveEntryDigest = digest
        }
    }
}

// MARK: - Branching Session Model (1:1 chat-demo/src/services/chat/branches.ts)

struct MessageVersionInfo: Equatable {
    let ids: [UUID]
    let index: Int
    var count: Int { ids.count }
}

struct ChatSession: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var rootMessageId: UUID?
    var messages: [ChatMessage]
    var compactions: [CompactionSpan]?
    var compactionsUpdatedAt: Date?
    var compactionRetry: CompactionRetryState?
    var autoCompact: Bool?
    // Preserve backup preferences without turning on local automatic processing.
    var archiveAutoCompact: Bool?
    var archiveCompactionsUpdatedAtMS: Int64?
    var createdAt: Date
    var updatedAt: Date
    var isPinned: Bool
    var pinnedAt: Date?
    private(set) var hasLoadedMessages = true

    private enum CodingKeys: String, CodingKey {
        case id, title, rootMessageId, messages, compactions, compactionsUpdatedAt, compactionRetry, autoCompact, archiveAutoCompact, archiveCompactionsUpdatedAtMS, createdAt, updatedAt, isPinned, pinnedAt
    }

    var metadataOnly: ChatSession {
        var result = self
        result.messages = []
        result.compactions = nil
        result.compactionsUpdatedAt = nil
        result.compactionRetry = nil
        result.autoCompact = nil
        result.archiveAutoCompact = nil
        result.archiveCompactionsUpdatedAtMS = nil
        result.hasLoadedMessages = false
        return result
    }

    mutating func applyMetadata(from record: ChatSession) {
        title = record.title
        updatedAt = record.updatedAt
        isPinned = record.isPinned
        pinnedAt = record.pinnedAt
    }

    init(
        id: UUID = UUID(),
        title: String = "",
        rootMessageId: UUID? = nil,
        messages: [ChatMessage] = [],
        compactions: [CompactionSpan]? = nil,
        compactionsUpdatedAt: Date? = nil,
        autoCompact: Bool? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        isPinned: Bool = false,
        pinnedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.rootMessageId = rootMessageId
        self.messages = messages
        self.compactions = compactions
        self.compactionsUpdatedAt = compactionsUpdatedAt
        self.autoCompact = autoCompact
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isPinned = isPinned
        self.pinnedAt = pinnedAt ?? (isPinned ? updatedAt : nil)
    }

    /// Normalizes a legacy linear message list into a linked tree with rootMessageId / parentId / selectedChildId.
    mutating func ensureTreeNormalized() {
        guard !messages.isEmpty else { return }
        if let root = rootMessageId, messages.contains(where: { $0.id == root }) {
            return
        }
        if rootMessageId != nil {
            // Repair an orphaned rootMessageId pointer without discarding existing branch links.
            rootMessageId = messages.first(where: { $0.parentId == nil })?.id ?? messages.first?.id
            return
        }
        rootMessageId = messages.first?.id
        for i in messages.indices {
            messages[i].parentId = i > 0 ? messages[i - 1].id : nil
            messages[i].selectedChildId = i + 1 < messages.count ? messages[i + 1].id : nil
        }
    }

    /// Returns the currently visible linear branch path (1:1 getVisibleMessages).
    func visibleMessages() -> [ChatMessage] {
        guard !messages.isEmpty else { return [] }
        guard let root = rootMessageId else {
            return messages
        }
        var byId = [UUID: Int](minimumCapacity: messages.count)
        for (index, message) in messages.enumerated() {
            if byId[message.id] == nil {
                byId[message.id] = index
            }
        }
        let startId: UUID? = byId[root] != nil
            ? root
            : (messages.first(where: { $0.parentId == nil })?.id ?? messages.first?.id)
        var path: [ChatMessage] = []
        var cursor: UUID? = startId
        while let id = cursor, let index = byId.removeValue(forKey: id) {
            let msg = messages[index]
            path.append(msg)
            cursor = msg.selectedChildId
        }
        return path.isEmpty ? messages : path
    }

    func messageVersions() -> [UUID: MessageVersionInfo] {
        var firstChild = [UUID?: UUID](minimumCapacity: messages.count)
        var siblings: [UUID?: [UUID]] = [:]
        for message in messages {
            let parent = message.parentId
            if let first = firstChild[parent] {
                siblings[parent, default: [first]].append(message.id)
            } else {
                firstChild[parent] = message.id
            }
        }
        var versions: [UUID: MessageVersionInfo] = [:]
        for ids in siblings.values {
            for (index, id) in ids.enumerated() {
                versions[id] = MessageVersionInfo(ids: ids, index: index)
            }
        }
        return versions
    }

    /// Appends a new branch under `parentId` and selects it while preserving old branches (1:1 appendBranch).
    mutating func appendBranch(parentId: UUID?, newMessages: [ChatMessage]) {
        ensureTreeNormalized()
        guard let first = newMessages.first else { return }
        let resolvedParentId: UUID?
        if let parentId, let pIdx = messages.firstIndex(where: { $0.id == parentId }) {
            messages[pIdx].selectedChildId = first.id
            resolvedParentId = parentId
        } else {
            // If parentId is nil or dangling (e.g. from a malformed imported tree), attach as root
            // so the edited/new branch is NEVER silently orphaned out of visibleMessages().
            rootMessageId = first.id
            resolvedParentId = nil
        }
        for (offset, var msg) in newMessages.enumerated() {
            msg.parentId = offset == 0 ? resolvedParentId : newMessages[offset - 1].id
            msg.selectedChildId = offset + 1 < newMessages.count ? newMessages[offset + 1].id : nil
            messages.append(msg)
        }
    }

    /// Switches active version among siblings (1:1 selectVersion).
    mutating func selectVersion(messageId: UUID) {
        ensureTreeNormalized()
        guard let target = messages.first(where: { $0.id == messageId }) else { return }
        if target.parentId == nil {
            rootMessageId = target.id
        } else if let pIdx = messages.firstIndex(where: { $0.id == target.parentId }) {
            messages[pIdx].selectedChildId = target.id
        }
    }

    static func makeUniqueBranchTitle(
        sourceTitle: String,
        existingTitles: Set<String>,
        untitledFallback: String,
        branchSuffix: String
    ) -> String {
        let stripped = sourceTitle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(
                of: #"\s*·\s*(?:分支|Branch)(?:\s+\d+)?$"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = stripped.isEmpty ? untitledFallback : stripped
        let first = "\(base) · \(branchSuffix)"
        if !existingTitles.contains(first) {
            return first
        }
        var idx = 2
        while existingTitles.contains("\(first) \(idx)") {
            idx += 1
        }
        return "\(first) \(idx)"
    }

    /// Deep-clones the session as an independent branch with fresh message & compaction span UUIDs.
    /// Preserves tree topology, compacted memory anchors, and shared local attachment references.
    func clonedAsBranch(
        existingTitles: Set<String>,
        untitledFallback: String,
        branchSuffix: String,
        now: Date = Date()
    ) -> ChatSession {
        var idMap = [UUID: UUID](minimumCapacity: messages.count)
        for msg in messages {
            idMap[msg.id] = UUID()
        }

        let clonedMessages: [ChatMessage] = messages.map { msg in
            let newId = idMap[msg.id] ?? UUID()
            let newParent = msg.parentId.map { idMap[$0] ?? $0 }
            let newSelectedChild = msg.selectedChildId.map { idMap[$0] ?? $0 }
            let normalizedStatus: ReplyStatus = (msg.status == .pending || msg.status == .streaming) ? .stopped : msg.status
            var clone = msg.reidentified(as: newId)
            clone.parentId = newParent
            clone.selectedChildId = newSelectedChild
            clone.status = normalizedStatus
            return clone
        }

        var clonedCompactions: [CompactionSpan]? = nil
        if let compactions, !compactions.isEmpty {
            let remapped: [CompactionSpan] = compactions.compactMap { span in
                guard let newStart = idMap[span.startMessageId],
                      let newEnd = idMap[span.endMessageId]
                else { return nil }
                return CompactionSpan(
                    id: UUID(),
                    startMessageId: newStart,
                    endMessageId: newEnd,
                    title: span.title,
                    summary: span.summary,
                    keywords: span.keywords,
                    editedByUser: span.editedByUser,
                    disabled: span.disabled,
                    source: span.source,
                    coveredRounds: span.coveredRounds,
                    originalTokensEstimate: span.originalTokensEstimate,
                    summaryTokensEstimate: span.summaryTokensEstimate,
                    model: span.model,
                    createdAt: span.createdAt,
                    updatedAt: span.updatedAt
                )
            }
            if !remapped.isEmpty {
                clonedCompactions = remapped
            }
        }

        let newRoot = rootMessageId.flatMap { idMap[$0] }
        let newTitle = Self.makeUniqueBranchTitle(
            sourceTitle: title,
            existingTitles: existingTitles,
            untitledFallback: untitledFallback,
            branchSuffix: branchSuffix
        )

        return ChatSession(
            id: UUID(),
            title: newTitle,
            rootMessageId: newRoot,
            messages: clonedMessages,
            compactions: clonedCompactions,
            compactionsUpdatedAt: compactionsUpdatedAt,
            autoCompact: autoCompact,
            createdAt: now,
            updatedAt: now,
            isPinned: false,
            pinnedAt: nil
        )
    }
}

struct NuwaBackupArchive: Codable {
    var version: Int = 2
    var exportedAt: Date = Date()
    var sessions: [ChatSession]
}
