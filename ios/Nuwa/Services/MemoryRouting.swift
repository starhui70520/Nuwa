import Foundation

/// 模块职责：管控平台代付（Sponsored）上下文记忆压缩与角色记忆自动提炼的授权凭证路由、单次手动授权生命周期及请求参数构造。
/// 调用链与依赖：上游由 `SponsoredCompactionWorker`、`ChatStore` 及 `ContextStatusView` 调用；下游依赖 `SettingsStore` 凭据代数（`providerGeneration`）与 `AIClient.StreamParams`。
/// 核心约束：
/// 1. 单次手动授权（`manualApproval`）严格绑定当时的 `providerGeneration`，仅覆盖当前批次及其重试，绝不自动开启持久化的自动压缩开关。
/// 2. 请求发往 RankAI 平台代付端点前必须通过 `isAllowed` 二次校验凭据代数未变更、当前仍具备有效凭据且图片 OCR 文本摘录权限未被撤销。

/// 绑定特定凭据代数与隐私授权快照的平台代付上下文压缩授权令牌。
struct SponsoredCompaction: Sendable {
    let generation: UUID
    let includeImageText: Bool
    private let approvedOnce: Bool

    /// 在主线程捕获当前 `SettingsStore` 的凭据代数与图片文字权限；若当前不满足代付压缩授权条件则返回 `nil`。
    @MainActor
    init?(settings: SettingsStore, source: CompactionSource, manualApproval: UUID? = nil) {
        generation = settings.providerGeneration
        includeImageText = settings.allowCompactionImageText
        approvedOnce = source == .manual && manualApproval == generation
        guard isAllowed(settings) else { return nil }
    }

    /// 校验在发起或重试压缩请求瞬间，凭据代数、活跃凭据状态及外部代付/图片文字授权是否仍然有效。
    @MainActor
    func isAllowed(_ settings: SettingsStore) -> Bool {
        generation == settings.providerGeneration && settings.hasActiveCredential
            && (approvedOnce || settings.mayUseSponsoredCompaction)
            && (!includeImageText || settings.allowCompactionImageText)
    }

    /// 构造唯一允许使用平台代付凭据（RankAI OpenAI 协议端点）的摘要压缩流式请求参数。
    func request(
        prompt: String, system: String, limit: CompactionRequestLimit = CompactionRequestLimit()
    ) -> AIClient.StreamParams {
        AIClient.StreamParams(
            history: [], compactions: nil, question: ChatMessage(role: .user, content: prompt),
            prefixReply: nil, useAccount: false, apiProtocol: .openai,
            baseUrl: SettingsStore.rankAIBaseUrl, secret: SettingsStore.rankAIKey, model: SettingsStore.rankAIModel,
            customSystemPrompt: system, thinkingEnabled: false, searchEnabled: false, wantsTitle: false,
            latestReminder: nil, omitExtendedFor1M: true, rejectedFileIds: [], imageCap: 0,
            openAIIncludeThinking: true, requiresSummaryFinish: true, compactionLimit: limit
        )
    }
}

/// `SettingsStore` 关于平台代付上下文压缩与角色记忆自动提炼的路由许可计算扩展。
extension SettingsStore {
    /// 当前是否允许将历史上下文发送至平台代付压缩通道（使用 RankAI 免费额度或用户显式允许外部代付压缩）。
    var mayUseSponsoredCompaction: Bool {
        hasActiveCredential && (isUsingRankAIFree || allowExternalCompaction)
    }

    /// 当前是否允许在对话结束后自动提炼角色记忆（使用 RankAI 免费额度或用户显式允许自动角色记忆提炼）。
    var mayExtractMemoryAutomatically: Bool {
        hasActiveCredential && (isUsingRankAIFree || allowAutomaticCharacterMemory)
    }

    /// 判断指定会话在发送消息前是否应自动触发上下文压缩（单角色会话固定开启，所有会话均需代付路由许可）。
    func shouldAutoCompact(_ session: ChatSession?, character: Bool = false) -> Bool {
        mayUseSponsoredCompaction && (character || (autoCompactEnabled && session?.autoCompact == true))
    }
}
