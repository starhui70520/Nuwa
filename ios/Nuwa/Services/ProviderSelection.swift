import Foundation

/// 模块职责：管理服务商表单 API Key 草稿与端点的严格绑定隔离、旧版本单通道认证模式兼容恢复，以及已保存的多通道快捷切换逻辑。
/// 调用链与依赖：上游由 `SettingsStore`、`SettingsView` 及 `OnboardingView` 调用；依赖 `ProviderRouting`、`ApiProtocol` 与 `AuthMode`。
/// 核心约束：
/// 1. 凭据防串台：`ProviderKeyDraft` 将草稿密钥绑定到单一 `(api, normalizedBaseURL, providerGeneration)` 三元组，用户粘贴新 URL、切换模板或切换账号时绝不把旧端点密钥带入新端点。
/// 2. 确定性迁移恢复：`AuthMode.restored` 仅在无显式持久化值、状态无歧义且恰好只有一个历史通道存在凭据时自动恢复该通道，否则安全回退至 `.unselected`。

/// 绑定到单一完整服务商端点与凭据代数的表单 API Key 草稿值对象。
struct ProviderKeyDraft {
    private let api: ApiProtocol
    private let base: String
    private let generation: UUID
    private let key: String

    /// 使用指定协议、基础 URL 与凭据代数封装密钥草稿。
    init(_ value: String, api: ApiProtocol, baseURL: String, generation: UUID) {
        key = value
        self.api = api
        base = ProviderRouting.baseURL(baseURL, api: api)
        self.generation = generation
    }

    /// 从 `SettingsStore` 当前已持久化的自定义 API Key 配置初始化草稿。
    @MainActor
    init(saved settings: SettingsStore) {
        self.init(settings.apiKey, api: settings.apiProtocol, baseURL: settings.apiBaseUrl,
                  generation: settings.providerGeneration)
    }

    /// 仅当协议、归一化基础 URL 与凭据代数完全一致时返回草稿密钥，否则返回空串防止密钥跨端点泄漏。
    func text(api: ApiProtocol, baseURL: String, generation: UUID) -> String {
        guard self.api == api, self.generation == generation,
              base == ProviderRouting.baseURL(baseURL, api: api) else { return "" }
        return key
    }
}

extension AuthMode {
    /// 恢复用户认证通道模式：优先采用已持久化的 `raw` 值；旧版升级未保存模式且仅存在唯一明确凭据时自动继承该通道，多凭据并存或不确定时回退 `.unselected`。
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

/// `SettingsStore` 已保存备选通道的枚举、切换与双语标签格式化扩展。
extension SettingsStore {
    /// 当前未激活但本地仍持有有效凭据、可供用户一键切换的备选通道列表。
    var savedChannels: [AuthMode] {
        [.rankaiFree, .deepseekAccount, .apiKey].filter { $0 != authMode && canSelect($0) }
    }

    /// 检查指定认证通道在本地是否已具备非空凭据。
    private func canSelect(_ mode: AuthMode) -> Bool {
        switch mode {
        case .unselected: return false
        case .rankaiFree: return isRankChordSignedIn
        case .deepseekAccount: return !dshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .apiKey: return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// 切换至已保存的指定认证通道并触发完成鉴权状态更新。
    @discardableResult
    func selectSavedChannel(_ mode: AuthMode) -> Bool {
        guard canSelect(mode) else { return false }
        setAutoUseOtherQuotas(false)
        authMode = mode
        completeAuthentication()
        return true
    }

    /// 生成指定备选通道在引导页/设置页中的中英双语展示文案（自定义 API Key 附带端点域名）。
    func savedChannelLabel(_ mode: AuthMode) -> String {
        let english = locale == .enUS
        switch mode {
        case .unselected: return ""
        case .rankaiFree: return english ? "Use saved RankChord account" : "使用已登录的 RankChord 账号"
        case .deepseekAccount: return english ? "Use saved DeepSeek account" : "使用已登录的 DeepSeek 账号"
        case .apiKey:
            if ProviderRouting.isDeepSeek(apiBaseUrl) {
                return english ? "Use saved DeepSeek API key" : "使用已保存的 DeepSeek API Key"
            }
            let host = URLComponents(string: apiBaseUrl)?.host ?? ""
            let label = english ? "Use saved API key" : "使用已保存的自定义 API Key"
            return host.isEmpty ? label : "\(label) · \(host)"
        }
    }
}
