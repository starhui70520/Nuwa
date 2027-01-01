/// 模块职责：定义聊天子系统核心持久化与传输数据模型，涵盖 AI 协议与渠道预设、RankChord 账户与额度、附件与输入草稿、结构化回复块（思考/文本/联网搜索/网页抓取）、上下文压缩跨度（CompactionSpan）、Token 用量统计、消息树节点（ChatMessage）及支持多分支版本切换的会话聚合根（ChatSession）。
/// 调用链与依赖：1:1 对齐 Web/Android 端 `chat/types.ts` 与 `chat/branches.ts`，由 `ChatHistoryPersistence`、`ChatStore`、`AIClient`、`ContextCompaction`、`DeepSeekZipImporter` / `DeepSeekZipExporter` 共同读写，并驱动聊天界面渲染。
/// 核心约束与不变量：`ChatMessage` 反序列化时必须将遗留的 `.streaming` / `.pending` 状态归一化为 `.stopped` 以防崩溃重启后出现永久旋转假死；`FileAttachment.serverId` 必须与 `serverIdScope` 绑定校验以防跨服务商串发 `file_id`；`MessageTokenUsage.measuredInput` 在合并多轮调用账单时只能取单次请求的真实上下文窗口输入量而不能用累加计费值触发误压缩。

import Foundation
import SwiftUI
import UIKit

/// 上游大模型 API 通信协议族。
enum ApiProtocol: String, Codable, CaseIterable, Identifiable {
    case openai
    case anthropic
    case gemini

    var id: String { rawValue }

    func displayName(locale: AppLocale, compact: Bool = false) -> String {
        switch self {
        case .openai: locale == .enUS ? (compact ? "OpenAI" : "OpenAI compatible") : "OpenAI 兼容"
        case .anthropic: locale == .enUS ? (compact ? "Anthropic" : "Anthropic compatible") : "Anthropic 兼容"
        case .gemini: "Google Gemini"
        }
    }
}

/// 语音识别与朗读引擎选择策略。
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

/// 应用全局明暗外观偏好设置。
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

/// 用户可配置的视觉特效模式（自动按内存/低电量分流、强制流畅或强制高视效）。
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

/// 运行时实际生效的渲染档位（`.smooth` 禁用离屏毛玻璃，`.visual` 启用完整材质/Liquid Glass）。
enum NuwaVisualTier: Equatable {
    case smooth
    case visual
}

/// RankChord 账户单笔赠送额度批次明细（含剩余额度、过期时间与适用渠道范围）。
struct GrantedCreditLot: Codable, Equatable, Identifiable {
    let id: String
    let remainingBalance: String
    let expiresAt: String?
    let channelScope: String
}

/// RankChord 账户余额快照（汇总总余额、赠送余额、充值余额及日配额/无限额状态）。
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

/// RankChord 官方平台登录用户资料模型。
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

/// 内置模型服务商连接预设（协议类型、默认 Base URL 与推荐模型名）。
struct ProviderPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let englishName: String
    let apiProtocol: ApiProtocol
    let baseUrl: String
    let defaultModel: String

    static let presets: [ProviderPreset] = [
        ProviderPreset(
            id: "deepseek",
            name: "DeepSeek 官方 (Anthropic)",
            englishName: "DeepSeek (Anthropic)",
            apiProtocol: .anthropic,
            baseUrl: "https://api.deepseek.com",
            defaultModel: "deepseek-flash"
        ),
        ProviderPreset(
            id: "deepseek-openai",
            name: "DeepSeek (OpenAI 兼容)",
            englishName: "DeepSeek (OpenAI compatible)",
            apiProtocol: .openai,
            baseUrl: "https://api.deepseek.com",
            defaultModel: "deepseek-chat"
        ),
        ProviderPreset(
            id: "openai",
            name: "OpenAI 兼容中转",
            englishName: "OpenAI compatible",
            apiProtocol: .openai,
            baseUrl: "https://api.openai.com/v1",
            defaultModel: "gpt-4o-mini"
        ),
        ProviderPreset(
            id: "anthropic",
            name: "Anthropic 官方",
            englishName: "Anthropic",
            apiProtocol: .anthropic,
            baseUrl: "https://api.anthropic.com",
            defaultModel: "claude-sonnet-4-20250514"
        ),
        ProviderPreset(
            id: "gemini",
            name: "Google Gemini 官方",
            englishName: "Google Gemini",
            apiProtocol: .gemini,
            baseUrl: "https://generativelanguage.googleapis.com",
            defaultModel: "gemini-flash-latest"
        ),
    ]
}

// MARK: - Attachments

/// 消息或草稿关联的单个文件/图片附件元数据。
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

/// 输入栏待发送附件的准备/上传状态。
enum DraftUploadStatus: Equatable {
    case uploading
    case done
    case failed(String)
}

/// 输入草稿中的单个附件项，跟踪本地暂存文件元数据、处理状态及系统相册去重标识。
struct DraftAttachment: Identifiable, Equatable {
    let id: String
    var file: FileAttachment
    var status: DraftUploadStatus
    var sourcePhotoAssetId: String? = nil
}

/// 单个会话对应的未发送输入草稿（文本 + 附件列表）。
struct DraftEntry: Equatable {
    var text: String = ""
    var attachments: [DraftAttachment] = []
}

// MARK: - Structured Reply Blocks (1:1 chat-demo/src/services/chat/types.ts)

/// 文本片段关联的网页角标引用元数据。
struct TextCitation: Identifiable, Codable, Equatable {
    var id: String { "\(url)-\(title ?? "")" }
    let url: String
    let title: String?
    let citedText: String?
}

/// 联网搜索返回的单条网页结果。
struct WebSearchResultItem: Identifiable, Codable, Equatable {
    var id: String { url }
    let url: String
    let title: String
    let snippet: String?
    let siteName: String?
    let siteIcon: String?
    let pageAge: String?
    var searchProvider: WebSearchProvider? = nil
}

/// 网页抓取工具（`web_fetch` / `read_link`）返回的正文与元信息。
struct WebFetchResultInfo: Codable, Equatable {
    let url: String?
    let title: String?
    let publishedAt: String?
    let errorCode: String?
    var documentText: String? = nil
}

/// 服务端内置工具调用描述（联网搜索、深度搜索、打开页面、页内查找等）。
struct ServerToolUseInfo: Codable, Equatable {
    let id: String
    let name: String
    let kind: String // search, deep_search, read_link, image_search
    let action: String // search, open_page, read_link, find_in_page
    let queries: [String]
    let url: String?
    let pattern: String?
}

/// 助手回复的结构化内容块枚举（严格按流式事件到达顺序存储思考链、文本块、服务端工具调用及对应的搜索/抓取结果）。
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

/// 上下文压缩摘要的触发来源（自动阈值压缩或用户手动触发）。
enum CompactionSource: String, Codable, Equatable {
    case auto
    case manual
}

/// 覆盖一段连续历史对话轮次 `[startMessageId, endMessageId]` 的上下文压缩摘要跨度（Compaction Span）。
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
    /// 模型给本段文本文档的角色分类。键为附件 id、去重键或文件名。
    var docTypes: [String: String]? = nil
}

/// 当轮对话从已被压缩的历史原文中按需精准召回（Recall）的轮次编号、摘要标题与拼接文本块记录。
struct RecalledMemory: Codable, Equatable {
    let roundNumbers: [Int]
    let spanTitles: [String]
    let blockText: String?
}

/// 单条助手消息关联的 Token 消耗与上下文窗口测量快照。
struct MessageTokenUsage: Codable, Equatable {
    var inputTokens: Int?
    var outputTokens: Int?
    var cachedInputTokens: Int? = nil
    /// 多轮请求合并计费时（如续写或导演多角色调用），记录最后一次实际请求的输入 Token 数以准确评估当前上下文窗口占用。
    var lastRequestInputTokens: Int? = nil
    var containsMultipleCalls: Bool? = nil
    var compactionVersion: Int64? = nil

    /// 用于上下文压缩水位判定的单次真实上下文输入 Token 数（排除多轮累加虚高值）。
    var measuredInput: Int? {
        let value = lastRequestInputTokens ?? (containsMultipleCalls == true ? nil : inputTokens)
        return value.flatMap { $0 > 0 ? $0 : nil }
    }

    /// 合并同一助手气泡内多次子调用（如前缀续写）的计费 Token 总量，同时保留单次窗口测量值 `lastRequestInputTokens`。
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

/// 助手消息生成生命周期状态。
enum ReplyStatus: String, Codable {
    case pending
    case streaming
    case done
    case stopped
    case error
}

/// 对话消息角色类型。
enum MessageRole: String, Codable {
    case user
    case assistant
    case system
}

/// 会话消息树中的单个消息节点，通过 `parentId` 与 `selectedChildId` 支持消息编辑重发与回答重新生成的多分支历史。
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
    var replyEdit: ReplyEdit?
    // Only the first message of a branching v3 ZIP entry carries this hint.
    // Keep it out of the catalog and out of the identity of cloned messages.
    var archiveEntryDigest: Data? = nil

    /// 复制当前消息并赋予全新的 `UUID`（主动剥离仅用于归档去重的 `archiveEntryDigest`）。
    func reidentified(as newID: UUID) -> ChatMessage {
        ChatMessage(
            id: newID, parentId: parentId, selectedChildId: selectedChildId, role: role,
            content: content, reasoning: reasoning, thinkingSeconds: thinkingSeconds,
            files: files, blocks: blocks, status: status, stopReason: stopReason,
            thinkingEnabled: thinkingEnabled, searchEnabled: searchEnabled, prefixEnabled: prefixEnabled,
            latestReminder: latestReminder, recalledMemory: recalledMemory, usage: usage, model: model,
            billingSource: billingSource, createdAt: createdAt, errorMessage: errorMessage, replyEdit: replyEdit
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

    /// 判断该助手消息是否允许发起前缀续写（`prefixEnabled` 开启、未触发拒答或工具调用模板，且处于被手动停止、`max_tokens` 截断或已生成部分正文的报错态）。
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
        if hasServerTools && existingSearchReference == nil { return false }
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
        errorMessage: String? = nil,
        replyEdit: ReplyEdit? = nil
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
        self.replyEdit = replyEdit
    }

    enum CodingKeys: String, CodingKey {
        case id, parentId, selectedChildId, role, content, reasoning, thinkingSeconds
        case files, blocks, status, stopReason, thinkingEnabled, searchEnabled, prefixEnabled
        case latestReminder, recalledMemory, usage, model, billingSource, createdAt, errorMessage, archiveEntryDigest
        case replyEdit = "nuwa_reply_edit"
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
        if role == .assistant { replyEdit = try? c.decode(ReplyEdit.self, forKey: .replyEdit) }
        if c.contains(.archiveEntryDigest), let digest = try? c.decode(Data.self, forKey: .archiveEntryDigest), digest.count == 32 {
            archiveEntryDigest = digest
        }
    }
}

// MARK: - Branching Session Model (1:1 chat-demo/src/services/chat/branches.ts)

/// 同一父节点下兄弟分支版本列表及当前选中索引信息（驱动 `< 1/3 >` 分支切换器）。
struct MessageVersionInfo: Equatable {
    let ids: [UUID]
    let index: Int
    var count: Int { ids.count }
}

/// 单个完整聊天会话聚合根，维护消息有向树、上下文压缩跨度列表、置顶状态及按需懒加载标记 `hasLoadedMessages`。
struct ChatSession: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var rootMessageId: UUID?
    var messages: [ChatMessage]
    var compactions: [CompactionSpan]?
    var compactionsUpdatedAt: Date?
    var compactionRetry: CompactionRetryState?
    var fixedMemories: [FixedMemory]?
    var fixedMemoriesUpdatedAt: Int64?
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
        case fixedMemories, fixedMemoriesUpdatedAt
    }

    /// 生成剥离全部消息体与压缩摘要的轻量级会话目录元数据副本（`hasLoadedMessages = false`），用于低内存列表展示与后台页面卸载。
    var metadataOnly: ChatSession {
        var result = self
        result.messages = []
        result.compactions = nil
        result.compactionsUpdatedAt = nil
        result.compactionRetry = nil
        result.fixedMemories = nil
        result.fixedMemoriesUpdatedAt = nil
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

    /// 将旧版无树指针的线性消息列表规范化为带 `rootMessageId` / `parentId` / `selectedChildId` 的链式树结构，或修复悬空的根指针。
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

    /// 沿 `rootMessageId` 与每个节点的 `selectedChildId` 遍历提取当前激活分支的可见线性消息序列（通过 `byId.removeValue` 天然防御环路死循环）。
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

    /// 计算会话树内所有拥有多个兄弟分支的消息对应的版本切换信息映射表。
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

    /// 在指定 `parentId` 节点下挂载一组新分支消息并自动将其设为当前激活子分支（若 `parentId` 为空或悬空则挂载为新根分支，杜绝产生不可见孤儿节点）。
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

    /// 在同一父节点的兄弟分支间切换激活版本（根节点切换直接更新 `rootMessageId`，子节点更新父消息的 `selectedChildId`）。
    mutating func selectVersion(messageId: UUID) {
        ensureTreeNormalized()
        guard let target = messages.first(where: { $0.id == messageId }) else { return }
        if target.parentId == nil {
            rootMessageId = target.id
        } else if let pIdx = messages.firstIndex(where: { $0.id == target.parentId }) {
            messages[pIdx].selectedChildId = target.id
        }
    }

    /// 递归删除指定兄弟分支及其全部子孙消息，自动切换至相邻保留分支并清理失效压缩跨度。
    /// 仅在同级兄弟版本数 >= 2 时生效；返回仅被已删消息引用的本地附件文件名列表。
    @discardableResult
    mutating func deleteBranch(targetMessageId: UUID) -> [String] {
        ensureTreeNormalized()
        let validIds = Set(messages.map(\.id))
        guard let target = messages.first(where: { $0.id == targetMessageId }) else { return [] }
        let resolvedParent = target.parentId.flatMap { validIds.contains($0) ? $0 : nil }
        let siblings = messages.filter {
            ($0.parentId.flatMap { validIds.contains($0) ? $0 : nil }) == resolvedParent
        }
        guard siblings.count >= 2, let targetIdx = siblings.firstIndex(where: { $0.id == targetMessageId }) else {
            return []
        }
        let fallbackId = targetIdx > 0 ? siblings[targetIdx - 1].id : siblings[targetIdx + 1].id
        return removeSubtrees(rootIdsToRemove: [targetMessageId], resolvedParent: resolvedParent, nextSelectedId: fallbackId)
    }

    /// 仅保留指定兄弟分支（及其后代），批量裁剪同一父节点下所有其余冗余兄弟分支并清理失效压缩跨度。
    /// 返回仅被已删消息引用的本地附件文件名列表。
    @discardableResult
    mutating func pruneOtherBranches(keeping keepMessageId: UUID) -> [String] {
        ensureTreeNormalized()
        let validIds = Set(messages.map(\.id))
        guard let keep = messages.first(where: { $0.id == keepMessageId }) else { return [] }
        let resolvedParent = keep.parentId.flatMap { validIds.contains($0) ? $0 : nil }
        let otherRoots = Set(
            messages
                .filter { ($0.parentId.flatMap { validIds.contains($0) ? $0 : nil }) == resolvedParent && $0.id != keepMessageId }
                .map(\.id)
        )
        guard !otherRoots.isEmpty else { return [] }
        return removeSubtrees(rootIdsToRemove: otherRoots, resolvedParent: resolvedParent, nextSelectedId: keepMessageId)
    }

    private mutating func removeSubtrees(
        rootIdsToRemove: Set<UUID>,
        resolvedParent: UUID?,
        nextSelectedId: UUID
    ) -> [String] {
        var childrenByParent: [UUID: [UUID]] = [:]
        for msg in messages {
            if let pid = msg.parentId {
                childrenByParent[pid, default: []].append(msg.id)
            }
        }
        var removedIds = rootIdsToRemove
        var queue = Array(rootIdsToRemove)
        var head = 0
        while head < queue.count {
            let cur = queue[head]
            head += 1
            for child in childrenByParent[cur] ?? [] {
                if removedIds.insert(child).inserted {
                    queue.append(child)
                }
            }
        }
        var surviving: [ChatMessage] = []
        surviving.reserveCapacity(max(0, messages.count - removedIds.count))
        var removedFiles = Set<String>()
        var survivingFiles = Set<String>()
        for var msg in messages {
            if removedIds.contains(msg.id) {
                for f in msg.files {
                    if let name = f.localFileName, !name.isEmpty { removedFiles.insert(name) }
                }
            } else {
                for f in msg.files {
                    if let name = f.localFileName, !name.isEmpty { survivingFiles.insert(name) }
                }
                if msg.id == resolvedParent {
                    msg.selectedChildId = nextSelectedId
                } else if let sel = msg.selectedChildId, removedIds.contains(sel) {
                    msg.selectedChildId = nil
                }
                surviving.append(msg)
            }
        }
        messages = surviving
        discardFixedMemories(referencing: removedIds)
        if resolvedParent == nil || (rootMessageId.map { removedIds.contains($0) } ?? true) {
            rootMessageId = nextSelectedId
        }
        if let existingCompactions = compactions {
            let filtered = existingCompactions.filter {
                !removedIds.contains($0.startMessageId) && !removedIds.contains($0.endMessageId)
            }
            if filtered.count != existingCompactions.count {
                compactions = filtered.isEmpty ? nil : filtered
                compactionsUpdatedAt = Date()
            }
        }
        return Array(removedFiles.subtracting(survivingFiles))
    }

    /// 基于源会话标题剥离旧分支后缀并生成不与 `existingTitles` 冲突的唯一分支会话标题（如 `标题 · 分支 2`）。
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

    /// 将当前会话深拷贝为独立的新分支会话：重新映射所有消息与压缩跨度锚点 `UUID`、保持树拓扑与本地附件引用，并将未完成流式消息收敛为 `.stopped`。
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
        var spanMap: [String: String] = [:]
        if let compactions, !compactions.isEmpty {
            let remapped: [CompactionSpan] = compactions.compactMap { span in
                guard let newStart = idMap[span.startMessageId],
                      let newEnd = idMap[span.endMessageId]
                else { return nil }
                let newSpanID = UUID()
                spanMap[span.archiveID ?? span.id.uuidString.lowercased()] = newSpanID.uuidString.lowercased()
                return CompactionSpan(
                    id: newSpanID,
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
                    updatedAt: span.updatedAt,
                    docTypes: span.docTypes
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

        var branch = ChatSession(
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
        branch.fixedMemories = fixedMemories?.compactMap { $0.remapped(by: idMap, spans: spanMap) }
        branch.fixedMemoriesUpdatedAt = fixedMemoriesUpdatedAt
        return branch
    }
}

/// Nuwa JSON 全量备份归档顶层结构（v2 格式）。
struct NuwaBackupArchive: Codable {
    var version: Int = 2
    var exportedAt: Date = Date()
    var sessions: [ChatSession]
}
