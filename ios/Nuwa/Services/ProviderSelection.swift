import Foundation

/// The key rendered by a provider form belongs to one complete endpoint.
/// Pasting another URL, choosing a template or changing accounts cannot carry it over.
struct ProviderKeyDraft {
    private let api: ApiProtocol
    private let base: String
    private let generation: UUID
    private let key: String

    init(_ value: String, api: ApiProtocol, baseURL: String, generation: UUID) {
        key = value
        self.api = api
        base = ProviderRouting.baseURL(baseURL, api: api)
        self.generation = generation
    }

    @MainActor
    init(saved settings: SettingsStore) {
        self.init(settings.apiKey, api: settings.apiProtocol, baseURL: settings.apiBaseUrl,
                  generation: settings.providerGeneration)
    }

    func text(api: ApiProtocol, baseURL: String, generation: UUID) -> String {
        guard self.api == api, self.generation == generation,
              base == ProviderRouting.baseURL(baseURL, api: api) else { return "" }
        return key
    }
}

extension AuthMode {
    /// Pre-selector builds saved one provider only. Preserve that compatible
    /// route when its origin is known and there is no sign of another selection.
    static func restored(raw: String?, rankChord: Bool, deepSeek: Bool, apiKey: Bool,
                         uncertain: Bool) -> AuthMode {
        if let raw { return AuthMode(rawValue: raw) ?? .unselected }
        guard !uncertain else { return .unselected }
        var candidates: [AuthMode] = []
        if rankChord { candidates.append(.rankaiFree) }
        if deepSeek { candidates.append(.deepseekAccount) }
        if apiKey { candidates.append(.apiKey) }
        return candidates.count == 1 ? candidates[0] : .unselected
    }
}

extension SettingsStore {
    /// A persisted choice stays selected when its credential expires. These are
    /// alternatives the user can explicitly select without deleting or editing them.
    var savedChannels: [AuthMode] {
        [.rankaiFree, .deepseekAccount, .apiKey].filter { $0 != authMode && canSelect($0) }
    }

    private func canSelect(_ mode: AuthMode) -> Bool {
        switch mode {
        case .unselected: return false
        case .rankaiFree: return isRankChordSignedIn
        case .deepseekAccount: return !dshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .apiKey: return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    @discardableResult
    func selectSavedChannel(_ mode: AuthMode) -> Bool {
        guard canSelect(mode) else { return false }
        authMode = mode
        completeAuthentication()
        return true
    }

    func savedChannelLabel(_ mode: AuthMode) -> String {
        let english = locale == .enUS
        switch mode {
        case .unselected: return ""
        case .rankaiFree: return english ? "Use saved RankChord account" : "使用已登录的 RankChord 账号"
        case .deepseekAccount: return english ? "Use saved DeepSeek account" : "使用已登录的 DeepSeek 账号"
        case .apiKey:
            let host = URLComponents(string: apiBaseUrl)?.host ?? ""
            let label = english ? "Use saved API key" : "使用已保存的自定义 API Key"
            return host.isEmpty ? label : "\(label) · \(host)"
        }
    }
}
