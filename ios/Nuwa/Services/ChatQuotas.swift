import Foundation

/// Prepared once per send. No temporary route is written back to the selected channel.
struct ChatQuotaRoute: Equatable {
    let mode: AuthMode
    let context: AttachmentRequestContext
    let secret: String
    let nonThinkingModel: String
    let billingSource: String?
    let primary: AuthMode
    let automatic: Bool
    let rankGeneration: UUID

    @MainActor init(settings: SettingsStore, mode: AuthMode) {
        self.mode = mode
        primary = settings.authMode
        automatic = settings.autoUseOtherQuotas
        rankGeneration = settings.rankChordGeneration
        let api: ApiProtocol
        let base: String
        let model: String
        let key: String
        switch mode {
        case .rankaiFree:
            api = .openai
            base = SettingsStore.rankAIBaseUrl
            model = SettingsStore.rankAIModel
            nonThinkingModel = model
            key = settings.hasPersonalRankAIKey ? settings.rcRankaiApiKey : ""
        case .deepseekAccount:
            api = .anthropic
            base = AIClient.deepSeekOrigin
            model = "deepseek-flash"
            nonThinkingModel = model
            key = settings.dshToken
        case .apiKey:
            api = settings.apiProtocol
            base = ProviderRouting.baseURL(settings.apiBaseUrl, api: api)
            model = ProviderRouting.model(settings.apiModel, api: api, baseURL: base, thinking: settings.thinkingEnabled)
            nonThinkingModel = ProviderRouting.model(settings.apiModel, api: api, baseURL: base, thinking: false)
            key = settings.apiKey
        case .unselected:
            api = .openai
            base = ""
            model = ""
            nonThinkingModel = ""
            key = ""
        }
        secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
        context = AttachmentRequestContext(apiProtocol: api, useAccount: mode == .deepseekAccount,
            baseURL: base, secret: secret, model: model, generation: settings.providerGeneration)
        billingSource = ReplyBilling.source(mode: mode, api: api, baseURL: base, dailyMode: settings.rcDailyQuotaMode)
    }

    @MainActor func current(_ settings: SettingsStore) -> Bool {
        guard primary == settings.authMode,
              automatic == settings.autoUseOtherQuotas, !Task.isCancelled else { return false }
        if mode == .rankaiFree, rankGeneration != settings.rankChordGeneration { return false }
        let fresh = Self(settings: settings, mode: mode)
        return fresh.context == context && fresh.secret == secret
    }

    var characterConfig: CharacterLLMConfig {
        CharacterLLMConfig(hasActiveCredential: !secret.isEmpty, apiProtocol: context.apiProtocol,
            baseUrl: context.baseURL, secret: secret, useAccount: context.useAccount, modelNonThinking: nonThinkingModel)
    }
}

enum QuotaUnavailable: Error { case managedKey, notSent }

struct ChatQuotaAttempt {
    private(set) var committed = false

    mutating func observe(_ event: AIStreamEvent) {
        if case .historyAttachmentsOmitted = event { return }
        committed = true
    }

    mutating func finishStage() { committed = true }

    func canAdvance(_ error: Error, hasNext: Bool) -> Bool {
        guard hasNext, !committed, !(error is CancellationError), !Task.isCancelled else { return false }
        if error is QuotaUnavailable { return true }
        // httpError is produced by non-2xx responses, never by an error frame of an accepted stream.
        guard case AIClientError.httpError(let status, let message) = error else { return false }
        guard (400...599).contains(status), status != 413 else { return false }
        if [401, 402, 404, 408, 429].contains(status) || status >= 500 { return true }
        if ChatTitleGenerator.isModelUnavailableError(error) { return true }
        guard [400, 403, 422].contains(status) else { return false }
        return message.range(of: #"insufficient[_ ](?:quota|balance|funds)|quota[_ ](?:exceeded|exhausted)|余额不足|配额不足|额度已用尽"#,
                             options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func definitelyUnsent(_ code: URLError.Code) -> Bool {
        // A timeout, reset, cancelled task, or connection lost before headers is ambiguous.
        [.cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet].contains(code)
    }
}

extension SettingsStore {
    var configuredChannels: [AuthMode] {
        var result = [AuthMode]()
        if isRankChordSignedIn { result.append(.rankaiFree) }
        if !dshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append(.deepseekAccount) }
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append(.apiKey) }
        return result
    }

    var chatQuotaOrder: [AuthMode] {
        if autoUseOtherQuotas { return configuredChannels }
        return configuredChannels.contains(authMode) ? [authMode] : []
    }

    var quotaOrderLabel: String {
        guard autoUseOtherQuotas else { return "RankChord → DeepSeek → API" }
        let modes = chatQuotaOrder
        guard modes.count >= 2 else { return locale == .enUS ? "No backup configured" : "暂无备用渠道" }
        return modes.map { mode -> String in
            switch mode {
            case .rankaiFree: return "RankChord"
            case .deepseekAccount: return "DeepSeek"
            case .apiKey: return "API"
            case .unselected: return ""
            }
        }.joined(separator: " → ")
    }

    func quotaLabel(_ mode: AuthMode) -> String {
        if mode == .apiKey, !apiKey.isEmpty, ProviderRouting.isDeepSeek(apiBaseUrl) { return "DeepSeek API" }
        if mode == .deepseekAccount { return "DeepSeek Harness" }
        return mode.quotaName(english: locale == .enUS)
    }

    var hasChatCredential: Bool {
        hasActiveCredential || (autoUseOtherQuotas && chatQuotaOrder.count > 1)
    }

    func quotaRoutes() -> [ChatQuotaRoute] {
        chatQuotaOrder.map { ChatQuotaRoute(settings: self, mode: $0) }
    }
}

extension AuthMode {
    func quotaName(english: Bool) -> String {
        switch self {
        case .rankaiFree: return "RankChord"
        case .deepseekAccount: return english ? "DeepSeek account" : "DeepSeek 账号"
        case .apiKey: return english ? "Custom API" : "自定义 API"
        case .unselected: return english ? "Not selected" : "未选择"
        }
    }
}
