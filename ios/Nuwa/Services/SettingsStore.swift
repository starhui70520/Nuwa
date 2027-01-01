import Foundation
import SwiftUI
import UIKit

/// 模块职责：集中管理 iOS 客户端全局偏好设置、三通道鉴权状态（RankChord/RankAI 免费通道、DeepSeek 网页账号、自定义 API Key）、凭据代数隔离、余额刷新调度及自适应视效/字号缩放。
/// 调用链与依赖：作为核心 `@EnvironmentObject` / `@ObservedObject` 注入全应用视图树（`ChatView`、`SettingsView`、`OnboardingView` 等）及网络/语音/记忆服务；下游依赖 `CredentialVault`、`RankChordRefreshCoordinator`、`ProviderRouting`、`AIClient` 与 `UserDefaults`。
/// 核心约束：
/// 1. 主线程单源真值（`@MainActor`）：所有 `@Published` 状态变更均在主 actor 串行执行，敏感 Token / API Key 持久化于 `CredentialVault`（Keychain），普通开关持久化于 `UserDefaults`。
/// 2. 凭据与账号代数隔离：切换/登出服务商通道必递增 `providerGeneration` 并自动重置外部代付压缩与自动角色记忆授权开关；切换/登出 RankChord 账号必递增 `rankChordGeneration` 并联动 `refreshCoordinator.invalidate()`，阻断在途异步请求跨账号写回。
/// 3. 自适应性能降级：`effectiveVisualTier` 在 `.auto` 模式下综合设备内存约束（`ChatMemoryBudget.isConstrainedDevice`）、系统低电量模式与辅助功能“降低透明度”动态切换至 `.smooth` 流畅渲染档位。

/// 当前激活的模型鉴权通道模式。
enum AuthMode: String, Codable {
    case unselected
    case deepseekAccount = "deepseek-account"
    case rankaiFree = "rankai-free"
    case apiKey = "api-key"
}

/// 应用界面与提示词语言环境枚举。
enum AppLocale: String, Codable, CaseIterable, Identifiable {
    case zhCN = "zh-CN"
    case enUS = "en-US"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .zhCN: "简体中文"
        case .enUS: "English"
        }
    }
}

/// 语音朗读（TTS）音色偏好选项。
enum TtsVoiceOption: String, Codable, CaseIterable, Identifiable {
    case stella
    case tide

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .stella: "海星（女声）"
        case .tide: "暗潮（男声）"
        }
    }
}

/// 线程安全持有并在析构时自动注销 `NotificationCenter` 观察者令牌的辅助容器。
private final class SettingsNotificationObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func store(_ newTokens: [NSObjectProtocol]) {
        lock.lock()
        tokens.append(contentsOf: newTokens)
        lock.unlock()
    }

    deinit {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// 全局设置、多通道凭据路由与系统环境自适应状态仓库。
@MainActor
final class SettingsStore: ObservableObject {
    private enum Keys {
        static let apiKeyAccount = "nuwa_api_key"
        static let profile = "nuwa_provider_profile_v2"
        static let account = "nuwa_rc_session_v2"
        static let accountSignedOut = "nuwa.rcSignedOut"
        static let accountRecordStored = "nuwa.rcRecordStored"
        static let providerRecordStored = "nuwa.providerRecordStored"
        static let legacyFreeNoticeHandled = "nuwa.legacyFreeNoticeHandled"
        static let providerSignedOut = "nuwa.providerSignedOut"
        static let deepSeekSignedOut = "nuwa.deepSeekSignedOut"
        static let dshTokenAccount = "nuwa_dsh_token"
        static let rcAccessTokenAccount = "nuwa_rc_access_token"
        static let rcRefreshTokenAccount = "nuwa_rc_refresh_token"
        static let rcRankaiApiKeyAccount = "nuwa_rc_rankai_api_key"
        static let authMode = "nuwa.authMode"
        static let autoUseOtherQuotas = "nuwa.autoUseOtherQuotas"
        static let imageDescriptionConsent = "nuwa.image.description.consent"
        static let ruleExtractionConsent = "nuwa.fixedMemory.ruleConsent"
        static let dshAccountLabel = "nuwa.dshAccountLabel"
        static let dshAccountEmail = "nuwa.dshAccountEmail"
        static let rcAccessExpiresAt = "nuwa.rcAccessExpiresAt"
        static let rcSessionId = "nuwa.rcSessionId"
        static let rcUser = "nuwa.rcUser"
        static let rcRankaiKeyId = "nuwa.rcRankaiKeyId"
        static let rcDailyQuotaMode = "nuwa.rcDailyQuotaMode"
        static let rcDeviceId = "nuwa.rcDeviceId"
        static let apiProtocol = "nuwa.apiProtocol"
        static let apiBaseUrl = "nuwa.apiBaseUrl"
        static let apiModel = "nuwa.apiModel"
        static let migrationPromptHandled = "nuwa.migrationPromptHandled"
        static let oneClickMigrationUsed = "nuwa.oneClickMigrationUsed"
        static let thinkingEnabled = "nuwa.thinkingEnabled"
        static let searchEnabled = "nuwa.searchEnabled"
        static let searchProvider = "nuwa.search.provider"
        static let ttsMuted = "nuwa.ttsMuted"
        static let hapticFeedbackEnabled = "nuwa.hapticFeedbackEnabled"
        static let alwaysExpandThinking = "nuwa.alwaysExpandThinking"
        static let pullUpNewChatEnabled = "nuwa.pullUpNewChatEnabled"
        static let autoGenerateTitle = "nuwa.autoGenerateTitle"
        static let markdownExportIncludeThinking = "nuwa.markdownExportIncludeThinking"
        static let markdownExportIncludeTimestamps = "nuwa.markdownExportIncludeTimestamps"
        static let includeTimeContext = "nuwa.includeTimeContext"
        static let maxOutputTokens = "nuwa.maxOutputTokens"
        static let ttsVoice = "nuwa.ttsVoice"
        static let speechEngine = "nuwa.speechEngine"
        static let icloudAutoBackup = "nuwa.icloudAutoBackup"
        static let autoCompactEnabled = "nuwa.autoCompactEnabled"
        static let allowCompactionImageText = "nuwa.allowCompactionImageText"
        static let allowExternalCompaction = "nuwa.allowExternalCompaction"
        static let allowAutomaticCharacterMemory = "nuwa.allowAutomaticCharacterMemory"
        static let location = "nuwa.location"
        static let locale = "nuwa.locale"
        static let themePreference = "nuwa.themePreference"
        static let visualEffectMode = "nuwa.visualEffectMode"
        static let chatFontSize = "nuwa.chatFontSize"
        static let followSystemFontSize = "nuwa.followSystemFontSize"
        static let systemPrompt = "nuwa.systemPrompt"
        static let cachedBalance = "nuwa.cachedBalance"
    }

    let defaults: UserDefaults
    typealias BalanceLoader = (String, Bool, String, AppLocale) async -> AccountBalance?
    private let balanceLoader: BalanceLoader
    private let clearBrowserSession: @MainActor () -> Void
    private let vault: CredentialVault
    private var balanceRequest = UUID()
    @Published private(set) var rankChordGeneration = UUID()
    @Published private(set) var providerGeneration = UUID()
    let refreshCoordinator = RankChordRefreshCoordinator()

    static let fontSizeOptions: [Double] = [12, 14, 16, 18, 20, 22]

    /// The bundled credential funds sponsored compaction only.
    nonisolated static let rankAIBaseUrl = "https://api.rankai.rankchord.com/v1"
    nonisolated static let rankAIModel = "deepseek-v4.1-flash"
    nonisolated static let rankAITitleModel = "MiniCPM-V-4.7-35B-A3B"
    nonisolated static let rankAIKey = "chd_cm6J1GxDVbfPvFKycJGi74TtbJbsmrpXi_HSpF3p1lc"
    nonisolated static let rankChordAccountOrigin = "https://account.rankchord.com"
    nonisolated static let rankChordClientId = "nuwa-app"

    @Published private(set) var autoUseOtherQuotas: Bool
    @Published private var imageDescriptionConsent: String
    @Published private var ruleExtractionConsent: String

    var automaticRuleExtraction: Bool {
        hasActiveCredential && !ruleExtractionConsent.isEmpty && ruleExtractionConsent == imageDescriptionScope
    }

    func setAutomaticRuleExtraction(_ enabled: Bool) {
        ruleExtractionConsent = enabled && hasActiveCredential ? imageDescriptionScope : ""
        defaults.set(ruleExtractionConsent, forKey: Keys.ruleExtractionConsent)
    }

    var automaticImageDescriptions: Bool {
        hasActiveCredential && !imageDescriptionConsent.isEmpty && imageDescriptionConsent == imageDescriptionScope
    }

    func setAutomaticImageDescriptions(_ enabled: Bool) {
        imageDescriptionConsent = enabled && hasActiveCredential ? imageDescriptionScope : ""
        defaults.set(imageDescriptionConsent, forKey: Keys.imageDescriptionConsent)
    }

    func setAutoUseOtherQuotas(_ enabled: Bool) {
        guard autoUseOtherQuotas != enabled else { return }
        autoUseOtherQuotas = enabled
        defaults.set(enabled, forKey: Keys.autoUseOtherQuotas)
        if enabled { preferAvailableQuota() }
    }

    private func preferAvailableQuota() {
        guard autoUseOtherQuotas else { return }
        let preferred = configuredChannels.first ?? .unselected
        if preferred != authMode { authMode = preferred }
    }

    @Published var authMode: AuthMode {
        didSet {
            defaults.set(authMode.rawValue, forKey: Keys.authMode)
            if oldValue != authMode { invalidateProvider() }
        }
    }

    @Published private(set) var dshToken: String

    @Published var dshAccountLabel: String {
        didSet { defaults.set(dshAccountLabel, forKey: Keys.dshAccountLabel) }
    }

    @Published private(set) var dshAccountEmail: String {
        didSet { defaults.set(dshAccountEmail, forKey: Keys.dshAccountEmail) }
    }

    @Published private(set) var rankChord: RankChordSession
    var rcAccessToken: String { rankChord.access }
    var rcRefreshToken: String { rankChord.refresh }
    var rcAccessExpiresAt: TimeInterval { rankChord.expiresAt }
    var rcUser: RankChordAccountUser? { rankChord.user }
    var rcRankaiApiKey: String { rankChord.managedKey }
    var rcDailyQuotaMode: String { rankChord.quotaMode }
    @Published private(set) var legacyRankAIFreeNotice: Bool = false
    let rcDeviceId: String

    @Published private(set) var providerProfile: ProviderProfile
    var apiKey: String { providerProfile.key }
    var apiProtocol: ApiProtocol { providerProfile.api }
    var apiBaseUrl: String { providerProfile.baseURL }
    var apiModel: String { providerProfile.model }

    @Published var migrationPromptHandled: Bool {
        didSet { defaults.set(migrationPromptHandled, forKey: Keys.migrationPromptHandled) }
    }

    @Published var hasUsedOneClickMigration: Bool {
        didSet { defaults.set(hasUsedOneClickMigration, forKey: Keys.oneClickMigrationUsed) }
    }

    @Published var showMigrationPrompt: Bool = false

    @Published var thinkingEnabled: Bool {
        didSet { defaults.set(thinkingEnabled, forKey: Keys.thinkingEnabled) }
    }

    @Published var searchEnabled: Bool {
        didSet {
            defaults.set(searchEnabled, forKey: Keys.searchEnabled)
            if oldValue != searchEnabled { searchGeneration = UUID() }
        }
    }
    @Published private(set) var searchProvider: WebSearchProvider
    @Published private var scopedSearch: WebSearchScope?
    private(set) var searchGeneration = UUID()

    func savedSearchProfile(_ provider: WebSearchProvider) -> WebSearchProfile? {
        guard provider != .native, !defaults.bool(forKey: provider.account + ".revoked"),
              let saved = vault.restore(WebSearchProfile.self, account: provider.account),
              saved.provider == provider else { return nil }
        return saved
    }

    func saveSearchProfile(_ profile: WebSearchProfile) throws {
        _ = try profile.validatedURL()
        try vault.commit(profile, account: profile.provider.account)
        defaults.removeObject(forKey: profile.provider.account + ".revoked")
        selectSearchProvider(profile.provider)
    }

    func removeSearchProfile(_ provider: WebSearchProvider) throws {
        guard provider != .native else { return }
        guard vault.save("", provider.account) else { throw CredentialVault.Failure.unavailable }
        if provider == searchProvider { selectSearchProvider(.native) }
    }

    func selectSearchProvider(_ provider: WebSearchProvider) {
        // Never carry an enabled toggle (or consent for another endpoint) across a change.
        scopedSearch = nil
        searchEnabled = false
        searchProvider = provider
        defaults.set(provider.rawValue, forKey: Keys.searchProvider)
        searchGeneration = UUID()
    }

    func searchIsOn(in scope: WebSearchScope) -> Bool {
        if searchProvider == .native, scope.binding == nil { return searchEnabled }
        return scopedSearch == scope
    }

    func setSearch(_ enabled: Bool, in scope: WebSearchScope) {
        if searchProvider == .native, scope.binding == nil {
            searchEnabled = enabled
        } else {
            scopedSearch = enabled ? scope : nil
            searchGeneration = UUID()
        }
    }

    func moveSearchScope(from original: WebSearchScope, to next: WebSearchScope) {
        if scopedSearch == original { scopedSearch = next }
    }

    func leaveOtherSearchScopes(_ current: WebSearchScope) {
        guard let scopedSearch, scopedSearch != current else { return }
        self.scopedSearch = nil
        // An attachment may still be preparing when the user leaves and reopens the chat.
        searchGeneration = UUID()
    }

    func turnSearch(in scope: WebSearchScope, text: String) throws -> TurnSearchPlan {
        guard searchIsOn(in: scope) else { return .off }
        guard searchProvider != .native else { return .native }
        guard let profile = savedSearchProfile(searchProvider) else { throw WebSearchError.configuration }
        return try TurnSearchPlan.prepare(profile: profile, text: text)
    }

    @Published var ttsMuted: Bool {
        didSet { defaults.set(ttsMuted, forKey: Keys.ttsMuted) }
    }
    @Published var hapticFeedbackEnabled: Bool {
        didSet { defaults.set(hapticFeedbackEnabled, forKey: Keys.hapticFeedbackEnabled) }
    }

    @Published var alwaysExpandThinking: Bool {
        didSet { defaults.set(alwaysExpandThinking, forKey: Keys.alwaysExpandThinking) }
    }

    @Published var pullUpNewChatEnabled: Bool {
        didSet { defaults.set(pullUpNewChatEnabled, forKey: Keys.pullUpNewChatEnabled) }
    }

    @Published var autoGenerateTitle: Bool? {
        didSet {
            if let value = autoGenerateTitle {
                defaults.set(value, forKey: Keys.autoGenerateTitle)
            } else {
                defaults.removeObject(forKey: Keys.autoGenerateTitle)
            }
        }
    }

    /// Markdown 导出：是否输出「深度思考」折叠块（契约默认 `true`，导出弹窗切换即持久化）。
    @Published var markdownExportIncludeThinking: Bool {
        didSet { defaults.set(markdownExportIncludeThinking, forKey: Keys.markdownExportIncludeThinking) }
    }

    /// Markdown 导出：是否在每轮用户消息后输出发送时间行（契约默认 `false`，导出弹窗切换即持久化）。
    @Published var markdownExportIncludeTimestamps: Bool {
        didSet { defaults.set(markdownExportIncludeTimestamps, forKey: Keys.markdownExportIncludeTimestamps) }
    }

    @Published var includeTimeContext: Bool {
        didSet { defaults.set(includeTimeContext, forKey: Keys.includeTimeContext) }
    }

    @Published var maxOutputTokens: Int? {
        didSet {
            let sanitized = maxOutputTokens.map { min(131_072, max(256, $0)) }
            if sanitized != maxOutputTokens {
                maxOutputTokens = sanitized
                return
            }
            if let value = sanitized {
                defaults.set(value, forKey: Keys.maxOutputTokens)
            } else {
                defaults.removeObject(forKey: Keys.maxOutputTokens)
            }
        }
    }

    @Published var ttsVoice: TtsVoiceOption {
        didSet { defaults.set(ttsVoice.rawValue, forKey: Keys.ttsVoice) }
    }

    @Published var speechEngine: SpeechEngineOption {
        didSet { defaults.set(speechEngine.rawValue, forKey: Keys.speechEngine) }
    }

    @Published var icloudAutoBackup: Bool {
        didSet { defaults.set(icloudAutoBackup, forKey: Keys.icloudAutoBackup) }
    }

    @Published var allowCompactionImageText: Bool {
        didSet { defaults.set(allowCompactionImageText, forKey: Keys.allowCompactionImageText) }
    }

    @Published var allowExternalCompaction: Bool {
        didSet {
            defaults.set(allowExternalCompaction, forKey: Keys.allowExternalCompaction)
            if !allowExternalCompaction { allowCompactionImageText = false }
        }
    }

    @Published var allowAutomaticCharacterMemory: Bool {
        didSet { defaults.set(allowAutomaticCharacterMemory, forKey: Keys.allowAutomaticCharacterMemory) }
    }

    @Published var autoCompactEnabled: Bool {
        didSet { defaults.set(autoCompactEnabled, forKey: Keys.autoCompactEnabled) }
    }

    @Published var location: UserLocation? {
        didSet {
            if let location, let data = try? JSONEncoder().encode(location) {
                defaults.set(data, forKey: Keys.location)
            } else {
                defaults.removeObject(forKey: Keys.location)
            }
        }
    }

    @Published var locale: AppLocale {
        didSet { defaults.set(locale.rawValue, forKey: Keys.locale) }
    }

    @Published var themePreference: ThemePreference {
        didSet { defaults.set(themePreference.rawValue, forKey: Keys.themePreference) }
    }

    @Published var visualEffectMode: VisualEffectMode {
        didSet { defaults.set(visualEffectMode.rawValue, forKey: Keys.visualEffectMode) }
    }

    @Published private(set) var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var isReduceTransparency: Bool = UIAccessibility.isReduceTransparencyEnabled
    @Published private(set) var systemFontScale: Double = SettingsStore.computeSystemFontScale(UIApplication.shared.preferredContentSizeCategory)

    /// 根据系统动态字号类别计算基准 16pt 字体的缩放倍率（钳制在 `0.80...1.45` 安全区间）。
    nonisolated static func computeSystemFontScale(_ category: UIContentSizeCategory) -> Double {
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let scaled = Double(UIFontMetrics.default.scaledValue(for: 16.0, compatibleWith: traits))
        let ratio = scaled / 16.0
        guard ratio.isFinite else { return 1.0 }
        return min(1.45, max(0.80, ratio))
    }

    var effectiveVisualTier: NuwaVisualTier {
        switch visualEffectMode {
        case .smooth:
            return .smooth
        case .visual:
            return .visual
        case .auto:
            if ChatMemoryBudget.isConstrainedDevice || isLowPowerMode || isReduceTransparency {
                return .smooth
            }
            return .visual
        }
    }

    @Published var chatFontSize: Double {
        didSet { defaults.set(chatFontSize, forKey: Keys.chatFontSize) }
    }

    @Published var followSystemFontSize: Bool {
        didSet { defaults.set(followSystemFontSize, forKey: Keys.followSystemFontSize) }
    }

    var effectiveChatFontSize: Double {
        if followSystemFontSize {
            return (16.0 * systemFontScale * 10.0).rounded() / 10.0
        }
        return chatFontSize
    }

    var effectiveFontScale: CGFloat {
        CGFloat(effectiveChatFontSize / 16.0)
    }

    @Published var systemPrompt: String {
        didSet { defaults.set(systemPrompt, forKey: Keys.systemPrompt) }
    }

    @Published var accountBalance: AccountBalance?
    @Published var isLoadingBalance = false

    private var lastBalanceRefreshAt: Date?
    private let notificationBag = SettingsNotificationObserverBag()

    /// 从 `UserDefaults` 与 `CredentialVault` 恢复设置与多通道凭据（兼容旧版独立键值迁移），清理无归属的旧余额缓存并注册系统低电量/透明度/字号通知监听。
    init(defaults: UserDefaults = .standard, vault: CredentialVault = .device,
         clearBrowserSession: @escaping @MainActor () -> Void = { DeepSeekBrowserSession.clear() },
         balanceLoader: @escaping BalanceLoader = AIClient.fetchBalance) {
        self.clearBrowserSession = clearBrowserSession
        self.balanceLoader = balanceLoader
        self.defaults = defaults
        self.vault = vault
        let loadedToken = defaults.bool(forKey: Keys.deepSeekSignedOut) ? "" : (vault.load(Keys.dshTokenAccount) ?? "")
        let providerAPI = ApiProtocol(rawValue: defaults.string(forKey: Keys.apiProtocol) ?? "") ?? .anthropic
        let savedProfile = vault.readRecord(ProviderProfile.self, account: Keys.profile)
        if savedProfile.present { defaults.set(true, forKey: Keys.providerRecordStored) }
        let useLegacyKey = !defaults.bool(forKey: Keys.providerRecordStored)
            && !defaults.bool(forKey: Keys.providerSignedOut)
        var profile = savedProfile.value ?? ProviderProfile(
            api: providerAPI, baseURL: ProviderRouting.baseURL(defaults.string(forKey: Keys.apiBaseUrl) ?? "", api: providerAPI),
            model: defaults.string(forKey: Keys.apiModel) ?? "deepseek-flash",
            key: useLegacyKey ? (vault.load(Keys.apiKeyAccount) ?? "") : ""
        )
        if defaults.bool(forKey: Keys.providerSignedOut) { profile.key = "" }
        providerProfile = profile
        dshToken = loadedToken
        let loadedAccountLabel = defaults.string(forKey: Keys.dshAccountLabel) ?? ""
        dshAccountLabel = loadedAccountLabel
        dshAccountEmail = loadedToken.isEmpty ? "" : defaults.string(forKey: Keys.dshAccountEmail) ?? ""

        var account = RankChordSession()
        if !defaults.bool(forKey: Keys.accountSignedOut) {
            let stored = vault.readRecord(RankChordSession.self, account: Keys.account)
            if stored.present { defaults.set(true, forKey: Keys.accountRecordStored) }
            if let saved = stored.value {
                account = saved
            } else if !defaults.bool(forKey: Keys.accountRecordStored),
                      let data = defaults.data(forKey: Keys.rcUser),
                      let user = try? JSONDecoder().decode(RankChordAccountUser.self, from: data) {
                // Older installations wrote these values separately. Require a fresh
                // exchange rather than reusing a key with unverifiable ownership.
                account.user = user
                account.access = vault.load(Keys.rcAccessTokenAccount) ?? ""
                account.refresh = vault.load(Keys.rcRefreshTokenAccount) ?? ""
                account.expiresAt = 0
                account.sessionId = defaults.string(forKey: Keys.rcSessionId) ?? ""
            }
        }
        rankChord = account.signedIn ? account : RankChordSession()

        if let existingDevId = defaults.string(forKey: Keys.rcDeviceId), !existingDevId.isEmpty {
            rcDeviceId = existingDevId
        } else {
            let created = UUID().uuidString.lowercased()
            defaults.set(created, forKey: Keys.rcDeviceId)
            rcDeviceId = created
        }

        let previous = defaults.string(forKey: Keys.authMode)
        let previouslyPersonal = defaults.bool(forKey: Keys.accountRecordStored)
            || defaults.bool(forKey: Keys.accountSignedOut)
            || defaults.object(forKey: Keys.rcUser) != nil
            || defaults.object(forKey: Keys.rcSessionId) != nil
        let hasToken = !loadedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasKey = !profile.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let identifiableKey = savedProfile.value != nil
            || !(defaults.string(forKey: Keys.apiBaseUrl) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let uncertain = defaults.bool(forKey: Keys.accountSignedOut)
            || defaults.bool(forKey: Keys.providerSignedOut)
            || defaults.bool(forKey: Keys.deepSeekSignedOut)
            || (previouslyPersonal && !account.signedIn)
            || (!hasToken && !loadedAccountLabel.isEmpty)
            || (hasKey && !identifiableKey)
            || (!hasKey && (defaults.bool(forKey: Keys.providerRecordStored)
                || defaults.object(forKey: Keys.apiBaseUrl) != nil))
        let storedAuthMode = AuthMode.restored(raw: previous, rankChord: account.signedIn,
                                               deepSeek: hasToken, apiKey: hasKey, uncertain: uncertain)
        autoUseOtherQuotas = defaults.bool(forKey: Keys.autoUseOtherQuotas)
        imageDescriptionConsent = defaults.string(forKey: Keys.imageDescriptionConsent) ?? ""
        ruleExtractionConsent = defaults.string(forKey: Keys.ruleExtractionConsent) ?? ""
        authMode = storedAuthMode
        if previous == nil && (hasToken || hasKey || account.signedIn) {
            defaults.set(storedAuthMode.rawValue, forKey: Keys.authMode)
        }
        legacyRankAIFreeNotice = storedAuthMode == .rankaiFree && !previouslyPersonal
            && !account.signedIn && !defaults.bool(forKey: Keys.legacyFreeNoticeHandled)
        migrationPromptHandled = defaults.bool(forKey: Keys.migrationPromptHandled)
        hasUsedOneClickMigration = defaults.bool(forKey: Keys.oneClickMigrationUsed)
        thinkingEnabled = defaults.object(forKey: Keys.thinkingEnabled) as? Bool ?? false
        searchEnabled = defaults.object(forKey: Keys.searchEnabled) as? Bool ?? false
        searchProvider = defaults.string(forKey: Keys.searchProvider).flatMap(WebSearchProvider.init(rawValue:)) ?? .native
        ttsMuted = defaults.object(forKey: Keys.ttsMuted) as? Bool ?? true
        hapticFeedbackEnabled = defaults.bool(forKey: Keys.hapticFeedbackEnabled)
        alwaysExpandThinking = defaults.bool(forKey: Keys.alwaysExpandThinking)
        pullUpNewChatEnabled = defaults.object(forKey: Keys.pullUpNewChatEnabled) as? Bool ?? true
        autoGenerateTitle = defaults.object(forKey: Keys.autoGenerateTitle) as? Bool
        markdownExportIncludeThinking = defaults.object(forKey: Keys.markdownExportIncludeThinking) as? Bool ?? true
        markdownExportIncludeTimestamps = defaults.object(forKey: Keys.markdownExportIncludeTimestamps) as? Bool ?? false
        includeTimeContext = defaults.object(forKey: Keys.includeTimeContext) as? Bool ?? true
        let storedMaxOutputTokens = defaults.integer(forKey: Keys.maxOutputTokens)
        maxOutputTokens = (256...131_072).contains(storedMaxOutputTokens) ? storedMaxOutputTokens : nil
        ttsVoice = TtsVoiceOption(rawValue: defaults.string(forKey: Keys.ttsVoice) ?? "") ?? .stella
        speechEngine = SpeechEngineOption(rawValue: defaults.string(forKey: Keys.speechEngine) ?? "") ?? .auto
        icloudAutoBackup = CloudBackupPolicy.configuredContainer != nil && defaults.bool(forKey: Keys.icloudAutoBackup)
        if CloudBackupPolicy.configuredContainer == nil { defaults.removeObject(forKey: Keys.icloudAutoBackup) }
        autoCompactEnabled = defaults.bool(forKey: Keys.autoCompactEnabled)
        allowCompactionImageText = defaults.bool(forKey: Keys.allowCompactionImageText)
        allowExternalCompaction = defaults.bool(forKey: Keys.allowExternalCompaction)
        allowAutomaticCharacterMemory = defaults.bool(forKey: Keys.allowAutomaticCharacterMemory)
        if let locData = defaults.data(forKey: Keys.location),
           let decodedLoc = try? JSONDecoder().decode(UserLocation.self, from: locData) {
            location = decodedLoc
        } else {
            location = nil
        }
        locale = AppLocale(rawValue: defaults.string(forKey: Keys.locale) ?? "") ?? .zhCN
        themePreference = ThemePreference(rawValue: defaults.string(forKey: Keys.themePreference) ?? "") ?? .system
        visualEffectMode = VisualEffectMode(rawValue: defaults.string(forKey: Keys.visualEffectMode) ?? "") ?? .auto
        let storedSize = defaults.double(forKey: Keys.chatFontSize)
        chatFontSize = storedSize >= 12 && storedSize <= 22 ? storedSize : 16
        followSystemFontSize = defaults.bool(forKey: Keys.followSystemFontSize)
        systemPrompt = defaults.string(forKey: Keys.systemPrompt) ?? ""

        preferAvailableQuota()
        if !imageDescriptionConsent.isEmpty && !automaticImageDescriptions { setAutomaticImageDescriptions(false) }
        if !ruleExtractionConsent.isEmpty && !automaticRuleExtraction { setAutomaticRuleExtraction(false) }

        // The old cache had no owner identifier. Never display it after a restart.
        defaults.removeObject(forKey: Keys.cachedBalance)

        if !NuwaUITestMode.isStressTestEnabled && hasActiveCredential && !migrationPromptHandled {
            showMigrationPrompt = true
        }

        let powerToken = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            Task { @MainActor [weak self] in
                if self?.isLowPowerMode != lowPower {
                    self?.isLowPowerMode = lowPower
                }
            }
        }
        let reduceToken = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let reduced = UIAccessibility.isReduceTransparencyEnabled
            Task { @MainActor [weak self] in
                if self?.isReduceTransparency != reduced {
                    self?.isReduceTransparency = reduced
                }
            }
        }
        let contentSizeToken = NotificationCenter.default.addObserver(
            forName: UIContentSizeCategory.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let nextScale = SettingsStore.computeSystemFontScale(UIApplication.shared.preferredContentSizeCategory)
                if abs(self.systemFontScale - nextScale) >= 0.001 {
                    self.systemFontScale = nextScale
                }
            }
        }
        notificationBag.store([powerToken, reduceToken, contentSizeToken])
    }

    var deepSeekBalanceText: String? { accountBalance?.formatted }

    /// 侧边栏与设置入口可见的余额文案：限时免费期隐藏 RankAI 赠金数值
    var visibleBalanceText: String? {
        if isUsingRankAIFree && !shouldShowRankAIGiftUi {
            return nil
        }
        return accountBalance?.formatted
    }

    var isBalanceLow: Bool {
        guard let bal = accountBalance else { return false }
        return !bal.isAvailable || (Double(bal.totalBalance) ?? 0) <= 0
    }

    var isRankChordSignedIn: Bool {
        rankChord.signedIn
    }

    var hasPersonalRankAIKey: Bool {
        isRankChordSignedIn && !rcRankaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated static func isDailyGrantMode(_ mode: String) -> Bool {
        mode == "daily_grant" || mode == "daily_random"
    }

    /// 赠金/余额数字展示严格由服务端 app_daily_quota_mode 控制；限时免费期（unlimited）对外隐藏
    var shouldShowRankAIGiftUi: Bool {
        hasPersonalRankAIKey && (
            rcDailyQuotaMode == "daily_grant"
                || rcDailyQuotaMode == "strict_billing"
                || rcDailyQuotaMode == "daily_random"
        )
    }

    var isUsingDeepSeekAccount: Bool {
        authMode == .deepseekAccount && !dshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var effectiveAutoGenerateTitle: Bool {
        ChatTitleGenerator.effectiveAutoGenerateTitle(
            preference: autoGenerateTitle,
            isUsingDeepSeekAccount: isUsingDeepSeekAccount
        )
    }

    /// Markdown 导出选项快照：供各导出入口在用户触发导出时读取并透传给 `DeepSeekZipExporter`（仅影响 `.md`，`.zip` 备份不受影响）。
    var markdownExportOptions: MarkdownExportOptions {
        MarkdownExportOptions(
            includeThinking: markdownExportIncludeThinking,
            includeTimestamps: markdownExportIncludeTimestamps
        )
    }

    var isUsingRankAIFree: Bool {
        authMode == .rankaiFree && isRankChordSignedIn
    }

    var activeSecret: String {
        switch authMode {
        case .unselected: return ""
        case .deepseekAccount: return dshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        case .rankaiFree: return hasPersonalRankAIKey ? rcRankaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        case .apiKey: return apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var speechRoute: SpeechRoute? {
        SpeechRoute(engine: speechEngine, usesAPIKey: authMode == .apiKey, api: apiProtocol,
                    baseURL: apiBaseUrl, secret: activeSecret)
    }

    var hasActiveCredential: Bool {
        if NuwaUITestMode.isStressTestEnabled { return true }
        return !activeSecret.isEmpty && !effectiveBaseUrl.isEmpty
    }

    var isConfigured: Bool { hasActiveCredential }

    var effectiveBaseUrl: String {
        switch authMode {
        case .unselected: return ""
        case .deepseekAccount: return AIClient.deepSeekOrigin
        case .rankaiFree: return Self.rankAIBaseUrl
        case .apiKey: return ProviderRouting.baseURL(apiBaseUrl, api: apiProtocol)
        }
    }

    var effectiveProtocol: ApiProtocol {
        switch authMode {
        case .unselected, .rankaiFree: return .openai
        case .deepseekAccount: return .anthropic
        case .apiKey: return apiProtocol
        }
    }

    var isDeepSeekOfficial: Bool {
        ProviderRouting.isDeepSeek(effectiveBaseUrl)
    }

    /// 当前激活通道是否属于 RankAI 钱包计费/免费体系（用于充值路由至应用内 RankAI 余额页）。
    var isRankAIChannelActive: Bool {
        isUsingRankAIFree || (authMode == .apiKey && AIClient.isRankAIHost(effectiveBaseUrl))
    }

    /// 当前激活通道是否属于 DeepSeek 官方平台体系（用于充值路由至 `platform.deepseek.com/top_up`）。
    var isDeepSeekChannelActive: Bool {
        isUsingDeepSeekAccount || (authMode == .apiKey && AIClient.isDeepSeekHost(effectiveBaseUrl))
    }

    var effectiveModel: String {
        effectiveModel(thinkingEnabled: thinkingEnabled)
    }

    func effectiveModel(thinkingEnabled isThinking: Bool) -> String {
        switch authMode {
        case .unselected: return ""
        case .deepseekAccount: return "deepseek-flash"
        case .rankaiFree: return Self.rankAIModel
        case .apiKey:
            return ProviderRouting.model(apiModel, api: apiProtocol, baseURL: effectiveBaseUrl, thinking: isThinking)
        }
    }

    var profileDisplayName: String {
        guard hasActiveCredential else { return locale == .enUS ? "Select a provider" : "请选择渠道" }
        if isUsingDeepSeekAccount {
            return dshAccountLabel.isEmpty ? "DeepSeek API 账号" : dshAccountLabel
        }
        if isUsingRankAIFree {
            let name = rcUser?.displayName ?? ""
            return name.isEmpty ? L10n.t("rcAccountLabel", locale: locale) : name
        }
        let trimmed = apiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "API Key" : trimmed
    }

    func dismissLegacyRankAIFreeNotice() {
        defaults.set(true, forKey: Keys.legacyFreeNoticeHandled)
        legacyRankAIFreeNotice = false
    }

    func completeAuthentication() {
        dismissLegacyRankAIFreeNotice()
        if !migrationPromptHandled { showMigrationPrompt = true }
        guard hasActiveCredential else { return }
        let expected = providerGeneration
        Task { [weak self] in
            guard let self, self.providerGeneration == expected else { return }
            await self.refreshBalance(force: true)
        }
    }

    /// 保存 DeepSeek 账号登录凭据并切换当前激活通道为 `.deepseekAccount`。
    @discardableResult
    func signInDeepSeekAccount(token: String, label: String?, email: String? = nil, expected: UUID? = nil) -> Bool {
        guard expected == nil || expected == providerGeneration else { return false }
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, vault.save(value, Keys.dshTokenAccount) else { return false }
        defaults.removeObject(forKey: Keys.deepSeekSignedOut)
        invalidateProvider(resetPermissions: authMode == .deepseekAccount)
        dshToken = value
        dshAccountLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "DeepSeek API 账号"
        dshAccountEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if autoUseOtherQuotas { preferAvailableQuota() } else { authMode = .deepseekAccount }
        completeAuthentication()
        return true
    }

    /// 清理 WebView 会话 Cookie、从凭据库抹除 DeepSeek Token 并使当前服务商代数失效。
    func signOutDeepSeekAccount() {
        clearBrowserSession()
        defaults.set(true, forKey: Keys.deepSeekSignedOut)
        _ = vault.save("", Keys.dshTokenAccount)
        invalidateProvider(resetPermissions: authMode == .deepseekAccount)
        dshToken = ""
        dshAccountLabel = ""
        dshAccountEmail = ""
        preferAvailableQuota()
        accountBalance = nil
        defaults.removeObject(forKey: Keys.cachedBalance)
    }

    /// Rotate request generation even for a backup credential. Revoke permissions only
    /// if the primary provider changes. Priority changes also pass through authMode.
    private func invalidateProvider(resetPermissions: Bool = true) {
        providerGeneration = UUID()
        if resetPermissions {
            setAutomaticImageDescriptions(false)
            setAutomaticRuleExtraction(false)
            allowExternalCompaction = false
            allowCompactionImageText = false
            allowAutomaticCharacterMemory = false
        }
        balanceRequest = UUID()
        postReplyBalanceTask?.cancel()
        postReplyBalanceTask = nil
        accountBalance = nil
        isLoadingBalance = false
        lastBalanceRefreshAt = nil
    }

    private func invalidateAccount() {
        rankChordGeneration = UUID()
        refreshCoordinator.invalidate()
        if authMode == .rankaiFree { invalidateProvider() }
    }

    private func discardLegacyAccount() {
        for key in [Keys.rcAccessTokenAccount, Keys.rcRefreshTokenAccount, Keys.rcRankaiApiKeyAccount] {
            _ = vault.save("", key)
        }
        for key in [Keys.rcUser, Keys.rcSessionId, Keys.rcRankaiKeyId, Keys.rcAccessExpiresAt, Keys.rcDailyQuotaMode] {
            defaults.removeObject(forKey: key)
        }
    }

    private func commitAccount(_ account: RankChordSession) throws {
        try vault.commit(account, account: Keys.account)
        defaults.set(true, forKey: Keys.accountRecordStored)
    }

    /// 校验指定 RankChord 账号代数仍有效、处于已登录态且当前任务未取消，否则抛出 `CancellationError`。
    func requireAccount(_ generation: UUID) throws {
        guard rankChordGeneration == generation, isRankChordSignedIn, !Task.isCancelled else { throw CancellationError() }
    }

    /// 原子提交新登录的 RankChord 会话凭据，清理遗留单键存储并按 `activate` 参数决定是否立即切至 `.rankaiFree` 通道。
    func applyRankChordAuth(_ result: RankChordAuthOutcome, activate: Bool, expected: UUID) throws {
        guard !Task.isCancelled, expected == rankChordGeneration else { throw CancellationError() }
        let next = RankChordSession(
            access: result.accessToken, refresh: result.refreshToken,
            expiresAt: Date().timeIntervalSince1970 + Double(max(60, result.expiresIn)),
            sessionId: result.sessionId ?? "", user: result.user
        )
        guard next.signedIn else { throw AIClientError.missingConfiguration }
        try commitAccount(next)
        defaults.removeObject(forKey: Keys.accountSignedOut)
        discardLegacyAccount()
        invalidateAccount()
        rankChord = next
        dismissLegacyRankAIFreeNotice()
        if autoUseOtherQuotas { preferAvailableQuota() }
        if activate {
            authMode = .rankaiFree
            completeAuthentication()
        }
    }

    /// 在校验账号代数与原 `refreshToken` / 用户 ID 一致的前提下原子更新刷新后的双 Token。
    func updateRankChordTokens(_ result: RankChordAuthOutcome, expected: UUID, refreshToken: String) throws {
        try requireAccount(expected)
        guard rcRefreshToken == refreshToken, rcUser?.id == result.user.id else { throw CancellationError() }
        var next = rankChord
        next.access = result.accessToken
        next.refresh = result.refreshToken
        next.expiresAt = Date().timeIntervalSince1970 + Double(max(60, result.expiresIn))
        if let session = result.sessionId, !session.isEmpty { next.sessionId = session }
        next.user = result.user
        try commitAccount(next)
        rankChord = next
        if defaults.object(forKey: Keys.rcUser) != nil { discardLegacyAccount() }
    }

    func updateRankChordUser(_ user: RankChordAccountUser, expected: UUID) throws {
        try requireAccount(expected)
        guard user.id == rcUser?.id else { throw CancellationError() }
        var next = rankChord
        next.user = user
        try commitAccount(next)
        rankChord = next
    }

    /// 写入当前设备交换得到的托管 RankAI API Key 与配额模式；若当前激活免费通道且密钥发生变更则推进 `providerGeneration`。
    func setRankChordRankAIKey(apiKey: String, keyId: String?, dailyQuotaMode: String?, expected: UUID) throws {
        try requireAccount(expected)
        var next = rankChord
        next.managedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        next.managedKeyId = keyId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let mode = dailyQuotaMode?.trimmingCharacters(in: .whitespacesAndNewlines), !mode.isEmpty { next.quotaMode = mode }
        try commitAccount(next)
        if isUsingRankAIFree, next.managedKey != rcRankaiApiKey { invalidateProvider() }
        rankChord = next
    }

    func updateRankChordDailyQuotaMode(_ mode: String) {
        let clean = mode.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = clean.isEmpty ? "unlimited" : clean
        guard target != rcDailyQuotaMode, isRankChordSignedIn else { return }
        var next = rankChord
        next.quotaMode = target
        guard (try? commitAccount(next)) != nil else { return }
        rankChord = next
    }

    /// 清除本地 RankChord 账号会话与凭据库记录，并使账号代数失效。
    func clearRankChordAuthLocal() {
        invalidateAccount()
        defaults.set(true, forKey: Keys.accountSignedOut)
        discardLegacyAccount()
        _ = vault.save("", Keys.account)
        rankChord = RankChordSession()
        preferAvailableQuota()
        dismissLegacyRankAIFreeNotice()
    }

    @discardableResult
    func enableRankAIFree() -> Bool {
        guard hasPersonalRankAIKey else { return false }
        return selectSavedChannel(.rankaiFree)
    }

    /// 移除已保存的 API 凭据，自动模式下继续使用其他已配置的渠道。
    func removeAPIKey() {
        defaults.set(true, forKey: Keys.providerSignedOut)
        _ = vault.save("", Keys.apiKeyAccount)
        _ = vault.save("", Keys.profile)
        providerProfile.key = ""
        invalidateProvider(resetPermissions: authMode == .apiKey)
        preferAvailableQuota()
    }

    func signOutAll() {
        selectSearchProvider(.native)
        for provider in WebSearchProvider.allCases where provider != .native {
            defaults.set(true, forKey: provider.account + ".revoked")
            _ = vault.save("", provider.account)
        }
        setAutoUseOtherQuotas(false)
        RankChordAccountService.logout(settings: self)
        signOutDeepSeekAccount()
        defaults.set(true, forKey: Keys.providerSignedOut)
        _ = vault.save("", Keys.apiKeyAccount)
        _ = vault.save("", Keys.profile)
        providerProfile.key = ""
        authMode = .unselected
    }

    func dismissMigrationPrompt() {
        migrationPromptHandled = true
        showMigrationPrompt = false
    }

    /// 将验证通过的自定义服务商配置与 API Key 原子写入凭据库并切换至 `.apiKey` 通道。
    func installAPIKey(_ key: String, api: ApiProtocol, baseURL: String, model: String) throws {
        let profile = ProviderProfile(api: api, baseURL: ProviderRouting.baseURL(baseURL, api: api), model: model, key: key)
        try vault.commit(profile, account: Keys.profile)
        defaults.set(true, forKey: Keys.providerRecordStored)
        defaults.removeObject(forKey: Keys.providerSignedOut)
        _ = vault.save("", Keys.apiKeyAccount)
        invalidateProvider(resetPermissions: authMode == .apiKey)
        providerProfile = profile
        if autoUseOtherQuotas { preferAvailableQuota() } else { authMode = .apiKey }
        dismissLegacyRankAIFreeNotice()
    }

    /// 按当前激活通道拉取最新账户余额（非强制刷新具有 15 秒节流，且通过 `balanceRequest` UUID 丢弃过期并发响应）。
    func refreshBalance(force: Bool = false) async {
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        guard hasActiveCredential else {
            accountBalance = nil
            return
        }
        if isUsingRankAIFree && !hasPersonalRankAIKey {
            accountBalance = nil
            return
        }
        if authMode == .apiKey && (apiProtocol == .gemini || ProviderRouting.isAnthropic(effectiveBaseUrl)) {
            accountBalance = nil
            return
        }
        if !force, let last = lastBalanceRefreshAt, Date().timeIntervalSince(last) < 15 {
            return
        }
        let request = UUID()
        balanceRequest = request
        isLoadingBalance = true
        defer { if balanceRequest == request { isLoadingBalance = false } }
        lastBalanceRefreshAt = Date()
        let result = await balanceLoader(activeSecret, isUsingDeepSeekAccount, effectiveBaseUrl, locale)
        guard balanceRequest == request, !Task.isCancelled else { return }
        if let mode = result?.dailyQuotaMode, !mode.isEmpty, isUsingRankAIFree {
            updateRankChordDailyQuotaMode(mode)
        }
        accountBalance = result
    }

    // A swipe reads the selected account without changing the chat provider or its balance.
    func balanceForCard(_ mode: AuthMode) async -> AccountBalance? {
        guard !NuwaUITestMode.isStressTestEnabled, configuredChannels.contains(mode) else { return nil }
        if mode == authMode {
            await refreshBalance()
            return authMode == mode ? accountBalance : nil
        }
        let route = ChatQuotaRoute(settings: self, mode: mode)
        guard !route.secret.isEmpty, route.context.apiProtocol != .gemini,
              !ProviderRouting.isAnthropic(route.context.baseURL) else { return nil }
        let result = await balanceLoader(route.secret, route.context.useAccount, route.context.baseURL, locale)
        guard route.current(self) else { return nil }
        return result
    }

    private var postReplyBalanceTask: Task<Void, Never>?

    /// 在一轮对话回复完成后调度延迟双次余额刷新（2.5s 首刷 + 12s 二次补刷），覆盖服务端异步结算延迟。
    func schedulePostReplyBalanceRefresh() {
        postReplyBalanceTask?.cancel()
        postReplyBalanceTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            await refreshBalance(force: true)
            // DeepSeek 官方余额常有 5~15 秒延迟入账，二次补刷避免下次打开 App 余额突降
            try? await Task.sleep(nanoseconds: 9_500_000_000)
            guard !Task.isCancelled else { return }
            await refreshBalance(force: true)
        }
    }
}
