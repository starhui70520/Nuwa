import Foundation
import SwiftUI
import UIKit

enum AuthMode: String, Codable {
    case unselected
    case deepseekAccount = "deepseek-account"
    case rankaiFree = "rankai-free"
    case apiKey = "api-key"
}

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
        static let dshAccountLabel = "nuwa.dshAccountLabel"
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
        static let ttsMuted = "nuwa.ttsMuted"
        static let hapticFeedbackEnabled = "nuwa.hapticFeedbackEnabled"
        static let alwaysExpandThinking = "nuwa.alwaysExpandThinking"
        static let pullUpNewChatEnabled = "nuwa.pullUpNewChatEnabled"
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

    private let defaults: UserDefaults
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
    nonisolated static let rankAIKey = "chd_cm6J1GxDVbfPvFKycJGi74TtbJbsmrpXi_HSpF3p1lc"
    nonisolated static let rankChordAccountOrigin = "https://account.rankchord.com"
    nonisolated static let rankChordClientId = "nuwa-app"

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
        didSet { defaults.set(searchEnabled, forKey: Keys.searchEnabled) }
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
        ttsMuted = defaults.object(forKey: Keys.ttsMuted) as? Bool ?? true
        hapticFeedbackEnabled = defaults.bool(forKey: Keys.hapticFeedbackEnabled)
        alwaysExpandThinking = defaults.bool(forKey: Keys.alwaysExpandThinking)
        pullUpNewChatEnabled = defaults.object(forKey: Keys.pullUpNewChatEnabled) as? Bool ?? true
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

    @discardableResult
    func signInDeepSeekAccount(token: String, label: String?, expected: UUID? = nil) -> Bool {
        guard expected == nil || expected == providerGeneration else { return false }
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, vault.save(value, Keys.dshTokenAccount) else { return false }
        defaults.removeObject(forKey: Keys.deepSeekSignedOut)
        invalidateProvider()
        dshToken = value
        dshAccountLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "DeepSeek API 账号"
        authMode = .deepseekAccount
        completeAuthentication()
        return true
    }

    func signOutDeepSeekAccount() {
        clearBrowserSession()
        defaults.set(true, forKey: Keys.deepSeekSignedOut)
        _ = vault.save("", Keys.dshTokenAccount)
        invalidateProvider()
        dshToken = ""
        dshAccountLabel = ""
        accountBalance = nil
        defaults.removeObject(forKey: Keys.cachedBalance)
    }

    private func invalidateProvider() {
        providerGeneration = UUID()
        allowExternalCompaction = false
        allowCompactionImageText = false
        allowAutomaticCharacterMemory = false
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

    func requireAccount(_ generation: UUID) throws {
        guard rankChordGeneration == generation, isRankChordSignedIn, !Task.isCancelled else { throw CancellationError() }
    }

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
        if activate {
            authMode = .rankaiFree
            completeAuthentication()
        }
    }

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

    func clearRankChordAuthLocal() {
        invalidateAccount()
        defaults.set(true, forKey: Keys.accountSignedOut)
        discardLegacyAccount()
        _ = vault.save("", Keys.account)
        rankChord = RankChordSession()
        dismissLegacyRankAIFreeNotice()
    }

    @discardableResult
    func enableRankAIFree() -> Bool {
        guard hasPersonalRankAIKey else { return false }
        return selectSavedChannel(.rankaiFree)
    }

    func disableRankAIFree() {
        if authMode == .rankaiFree { authMode = .unselected }
    }

    func signOutAll() {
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

    func installAPIKey(_ key: String, api: ApiProtocol, baseURL: String, model: String) throws {
        let profile = ProviderProfile(api: api, baseURL: ProviderRouting.baseURL(baseURL, api: api), model: model, key: key)
        try vault.commit(profile, account: Keys.profile)
        defaults.set(true, forKey: Keys.providerRecordStored)
        defaults.removeObject(forKey: Keys.providerSignedOut)
        _ = vault.save("", Keys.apiKeyAccount)
        invalidateProvider()
        providerProfile = profile
        authMode = .apiKey
        dismissLegacyRankAIFreeNotice()
    }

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

    private var postReplyBalanceTask: Task<Void, Never>?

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
