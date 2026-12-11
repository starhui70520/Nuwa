import Foundation
import SwiftUI
import UIKit

enum AuthMode: String, Codable {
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

enum UiStyle: String, Codable, CaseIterable, Identifiable {
    case modern
    case classic

    var id: String { rawValue }

    func displayName(locale: AppLocale) -> String {
        switch self {
        case .modern:
            return locale == .enUS ? "Modern" : "现代新版"
        case .classic:
            return locale == .enUS ? "Classic (v0.1)" : "经典旧版 (v0.1)"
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
        static let ttsVoice = "nuwa.ttsVoice"
        static let speechEngine = "nuwa.speechEngine"
        static let icloudAutoBackup = "nuwa.icloudAutoBackup"
        static let autoCompactEnabled = "nuwa.autoCompactEnabled"
        static let location = "nuwa.location"
        static let locale = "nuwa.locale"
        static let themePreference = "nuwa.themePreference"
        static let uiStyle = "nuwa.uiStyle"
        static let visualEffectMode = "nuwa.visualEffectMode"
        static let chatFontSize = "nuwa.chatFontSize"
        static let followSystemFontSize = "nuwa.followSystemFontSize"
        static let systemPrompt = "nuwa.systemPrompt"
        static let cachedBalance = "nuwa.cachedBalance"
    }

    static let fontSizeOptions: [Double] = [12, 14, 16, 18, 20, 22]

    /// 内置 RankAI 接口配置（免费上下文压缩 + 限时免费 DeepSeek 额度）
    nonisolated static let rankAIBaseUrl = "https://api.rankai.rankchord.com/v1"
    nonisolated static let rankAIModel = "deepseek-v4.1-flash"
    nonisolated static let rankAIKey = "chd_cm6J1GxDVbfPvFKycJGi74TtbJbsmrpXi_HSpF3p1lc"
    nonisolated static let rankChordAccountOrigin = "https://account.rankchord.com"
    nonisolated static let rankChordClientId = "nuwa-app"

    @Published var authMode: AuthMode {
        didSet { UserDefaults.standard.set(authMode.rawValue, forKey: Keys.authMode) }
    }

    @Published var dshToken: String {
        didSet { KeychainStore.save(dshToken.trimmingCharacters(in: .whitespacesAndNewlines), account: Keys.dshTokenAccount) }
    }

    @Published var dshAccountLabel: String {
        didSet { UserDefaults.standard.set(dshAccountLabel, forKey: Keys.dshAccountLabel) }
    }

    @Published var rcAccessToken: String {
        didSet { KeychainStore.save(rcAccessToken.trimmingCharacters(in: .whitespacesAndNewlines), account: Keys.rcAccessTokenAccount) }
    }

    @Published var rcRefreshToken: String {
        didSet { KeychainStore.save(rcRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines), account: Keys.rcRefreshTokenAccount) }
    }

    @Published var rcAccessExpiresAt: TimeInterval {
        didSet { UserDefaults.standard.set(rcAccessExpiresAt, forKey: Keys.rcAccessExpiresAt) }
    }

    @Published var rcSessionId: String {
        didSet { UserDefaults.standard.set(rcSessionId, forKey: Keys.rcSessionId) }
    }

    @Published var rcUser: RankChordAccountUser? {
        didSet {
            if let rcUser, let data = try? JSONEncoder().encode(rcUser) {
                UserDefaults.standard.set(data, forKey: Keys.rcUser)
            } else {
                UserDefaults.standard.removeObject(forKey: Keys.rcUser)
            }
        }
    }

    @Published var rcRankaiApiKey: String {
        didSet { KeychainStore.save(rcRankaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: Keys.rcRankaiApiKeyAccount) }
    }

    @Published var rcRankaiKeyId: String {
        didSet { UserDefaults.standard.set(rcRankaiKeyId, forKey: Keys.rcRankaiKeyId) }
    }

    @Published var legacyRankAIFreeNotice: Bool = false

    @Published var rcDailyQuotaMode: String {
        didSet { UserDefaults.standard.set(rcDailyQuotaMode, forKey: Keys.rcDailyQuotaMode) }
    }

    let rcDeviceId: String

    @Published var apiKey: String {
        didSet { KeychainStore.save(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), account: Keys.apiKeyAccount) }
    }

    @Published var apiProtocol: ApiProtocol {
        didSet { UserDefaults.standard.set(apiProtocol.rawValue, forKey: Keys.apiProtocol) }
    }

    @Published var apiBaseUrl: String {
        didSet { UserDefaults.standard.set(apiBaseUrl, forKey: Keys.apiBaseUrl) }
    }

    @Published var apiModel: String {
        didSet { UserDefaults.standard.set(apiModel, forKey: Keys.apiModel) }
    }

    @Published var migrationPromptHandled: Bool {
        didSet { UserDefaults.standard.set(migrationPromptHandled, forKey: Keys.migrationPromptHandled) }
    }

    @Published var hasUsedOneClickMigration: Bool {
        didSet { UserDefaults.standard.set(hasUsedOneClickMigration, forKey: Keys.oneClickMigrationUsed) }
    }

    @Published var showMigrationPrompt: Bool = false

    @Published var thinkingEnabled: Bool {
        didSet { UserDefaults.standard.set(thinkingEnabled, forKey: Keys.thinkingEnabled) }
    }

    @Published var searchEnabled: Bool {
        didSet { UserDefaults.standard.set(searchEnabled, forKey: Keys.searchEnabled) }
    }

    @Published var ttsMuted: Bool {
        didSet { UserDefaults.standard.set(ttsMuted, forKey: Keys.ttsMuted) }
    }
    @Published var hapticFeedbackEnabled: Bool {
        didSet { UserDefaults.standard.set(hapticFeedbackEnabled, forKey: Keys.hapticFeedbackEnabled) }
    }

    @Published var alwaysExpandThinking: Bool {
        didSet { UserDefaults.standard.set(alwaysExpandThinking, forKey: Keys.alwaysExpandThinking) }
    }

    @Published var ttsVoice: TtsVoiceOption {
        didSet { UserDefaults.standard.set(ttsVoice.rawValue, forKey: Keys.ttsVoice) }
    }

    @Published var speechEngine: SpeechEngineOption {
        didSet { UserDefaults.standard.set(speechEngine.rawValue, forKey: Keys.speechEngine) }
    }

    @Published var icloudAutoBackup: Bool {
        didSet { UserDefaults.standard.set(icloudAutoBackup, forKey: Keys.icloudAutoBackup) }
    }

    @Published var autoCompactEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCompactEnabled, forKey: Keys.autoCompactEnabled) }
    }

    @Published var location: UserLocation? {
        didSet {
            if let location, let data = try? JSONEncoder().encode(location) {
                UserDefaults.standard.set(data, forKey: Keys.location)
            } else {
                UserDefaults.standard.removeObject(forKey: Keys.location)
            }
        }
    }

    @Published var locale: AppLocale {
        didSet { UserDefaults.standard.set(locale.rawValue, forKey: Keys.locale) }
    }

    @Published var themePreference: ThemePreference {
        didSet { UserDefaults.standard.set(themePreference.rawValue, forKey: Keys.themePreference) }
    }

    @Published var uiStyle: UiStyle {
        didSet { UserDefaults.standard.set(uiStyle.rawValue, forKey: Keys.uiStyle) }
    }

    var isClassicUi: Bool {
        uiStyle == .classic
    }

    @Published var visualEffectMode: VisualEffectMode {
        didSet { UserDefaults.standard.set(visualEffectMode.rawValue, forKey: Keys.visualEffectMode) }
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
        didSet { UserDefaults.standard.set(chatFontSize, forKey: Keys.chatFontSize) }
    }

    @Published var followSystemFontSize: Bool {
        didSet { UserDefaults.standard.set(followSystemFontSize, forKey: Keys.followSystemFontSize) }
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
        didSet { UserDefaults.standard.set(systemPrompt, forKey: Keys.systemPrompt) }
    }

    @Published var accountBalance: AccountBalance?
    @Published var isLoadingBalance = false

    private var lastBalanceRefreshAt: Date?
    private let notificationBag = SettingsNotificationObserverBag()

    init() {
        let defaults = UserDefaults.standard
        let loadedToken = KeychainStore.load(account: Keys.dshTokenAccount) ?? ""
        let loadedKey = KeychainStore.load(account: Keys.apiKeyAccount) ?? ""
        let loadedRcAccess = KeychainStore.load(account: Keys.rcAccessTokenAccount) ?? ""
        let loadedRcRefresh = KeychainStore.load(account: Keys.rcRefreshTokenAccount) ?? ""
        let loadedRcRankaiKey = KeychainStore.load(account: Keys.rcRankaiApiKeyAccount) ?? ""
        let loadedRcUser: RankChordAccountUser?
        if let userData = defaults.data(forKey: Keys.rcUser),
           let decoded = try? JSONDecoder().decode(RankChordAccountUser.self, from: userData),
           !decoded.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            loadedRcUser = decoded
        } else {
            loadedRcUser = nil
        }

        dshToken = loadedToken
        apiKey = loadedKey
        dshAccountLabel = defaults.string(forKey: Keys.dshAccountLabel) ?? ""
        rcAccessToken = loadedRcAccess
        rcRefreshToken = loadedRcRefresh
        rcAccessExpiresAt = defaults.double(forKey: Keys.rcAccessExpiresAt)
        rcSessionId = defaults.string(forKey: Keys.rcSessionId) ?? ""
        rcUser = loadedRcUser
        rcRankaiApiKey = loadedRcRankaiKey
        rcRankaiKeyId = defaults.string(forKey: Keys.rcRankaiKeyId) ?? ""
        let storedQuotaMode = (defaults.string(forKey: Keys.rcDailyQuotaMode) ?? "unlimited")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        rcDailyQuotaMode = storedQuotaMode.isEmpty ? "unlimited" : storedQuotaMode

        if let existingDevId = defaults.string(forKey: Keys.rcDeviceId), !existingDevId.isEmpty {
            rcDeviceId = existingDevId
        } else {
            let created = UUID().uuidString.lowercased()
            defaults.set(created, forKey: Keys.rcDeviceId)
            rcDeviceId = created
        }

        let storedAuthMode = AuthMode(rawValue: defaults.string(forKey: Keys.authMode) ?? "")
        let hasToken = !loadedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasKey = !loadedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasRc = (!loadedRcRefresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !loadedRcAccess.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && loadedRcUser != nil
        legacyRankAIFreeNotice = (storedAuthMode == .rankaiFree && !hasRc)
        if let storedAuthMode {
            if storedAuthMode == .rankaiFree && hasRc {
                authMode = .rankaiFree
            } else if storedAuthMode == .deepseekAccount && hasToken {
                authMode = .deepseekAccount
            } else if storedAuthMode == .apiKey && hasKey {
                authMode = .apiKey
            } else if hasRc {
                authMode = .rankaiFree
            } else if hasToken {
                authMode = .deepseekAccount
            } else {
                authMode = .apiKey
            }
        } else {
            if hasRc {
                authMode = .rankaiFree
            } else {
                authMode = hasToken ? .deepseekAccount : .apiKey
            }
        }
        // Default to DeepSeek Anthropic protocol + deepseek-flash matching Android v0.1.31
        apiProtocol = ApiProtocol(rawValue: defaults.string(forKey: Keys.apiProtocol) ?? "") ?? .anthropic
        apiBaseUrl = defaults.string(forKey: Keys.apiBaseUrl) ?? "https://api.deepseek.com"
        apiModel = defaults.string(forKey: Keys.apiModel) ?? "deepseek-flash"
        migrationPromptHandled = defaults.bool(forKey: Keys.migrationPromptHandled)
        hasUsedOneClickMigration = defaults.bool(forKey: Keys.oneClickMigrationUsed)
        thinkingEnabled = defaults.object(forKey: Keys.thinkingEnabled) as? Bool ?? false
        searchEnabled = defaults.object(forKey: Keys.searchEnabled) as? Bool ?? false
        ttsMuted = defaults.object(forKey: Keys.ttsMuted) as? Bool ?? true
        hapticFeedbackEnabled = defaults.bool(forKey: Keys.hapticFeedbackEnabled)
        alwaysExpandThinking = defaults.bool(forKey: Keys.alwaysExpandThinking)
        ttsVoice = TtsVoiceOption(rawValue: defaults.string(forKey: Keys.ttsVoice) ?? "") ?? .stella
        speechEngine = SpeechEngineOption(rawValue: defaults.string(forKey: Keys.speechEngine) ?? "") ?? .auto
        icloudAutoBackup = defaults.bool(forKey: Keys.icloudAutoBackup)
        autoCompactEnabled = defaults.bool(forKey: Keys.autoCompactEnabled)
        if let locData = defaults.data(forKey: Keys.location),
           let decodedLoc = try? JSONDecoder().decode(UserLocation.self, from: locData) {
            location = decodedLoc
        } else {
            location = nil
        }
        locale = AppLocale(rawValue: defaults.string(forKey: Keys.locale) ?? "") ?? .zhCN
        themePreference = ThemePreference(rawValue: defaults.string(forKey: Keys.themePreference) ?? "") ?? .system
        uiStyle = UiStyle(rawValue: defaults.string(forKey: Keys.uiStyle) ?? "") ?? .modern
        visualEffectMode = VisualEffectMode(rawValue: defaults.string(forKey: Keys.visualEffectMode) ?? "") ?? .auto
        let storedSize = defaults.double(forKey: Keys.chatFontSize)
        chatFontSize = storedSize >= 12 && storedSize <= 22 ? storedSize : 16
        followSystemFontSize = defaults.bool(forKey: Keys.followSystemFontSize)
        systemPrompt = defaults.string(forKey: Keys.systemPrompt) ?? ""

        if let balData = defaults.data(forKey: Keys.cachedBalance),
           let cached = try? JSONDecoder().decode(AccountBalance.self, from: balData) {
            accountBalance = cached
        }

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
        let hasToken = !rcRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !rcAccessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasToken && !(rcUser?.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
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

    var activeRankAISecret: String {
        let personal = rcRankaiApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return personal.isEmpty ? Self.rankAIKey : personal
    }

    var isUsingDeepSeekAccount: Bool {
        authMode == .deepseekAccount && !dshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isUsingRankAIFree: Bool {
        authMode == .rankaiFree && isRankChordSignedIn
    }

    var activeSecret: String {
        if isUsingDeepSeekAccount {
            return dshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if isUsingRankAIFree {
            return activeRankAISecret
        }
        return apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasActiveCredential: Bool {
        if NuwaUITestMode.isStressTestEnabled { return true }
        return !activeSecret.isEmpty && !effectiveBaseUrl.isEmpty
    }

    var isConfigured: Bool { hasActiveCredential }

    var effectiveBaseUrl: String {
        if isUsingDeepSeekAccount {
            return "https://api.deepseek.com"
        }
        if isUsingRankAIFree {
            return Self.rankAIBaseUrl
        }
        return apiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveProtocol: ApiProtocol {
        if isUsingDeepSeekAccount { return .anthropic }
        if isUsingRankAIFree { return .openai }
        return apiProtocol
    }

    var isDeepSeekOfficial: Bool {
        effectiveBaseUrl.lowercased().contains("api.deepseek.com")
    }

    var effectiveModel: String {
        effectiveModel(thinkingEnabled: thinkingEnabled)
    }

    func effectiveModel(thinkingEnabled isThinking: Bool) -> String {
        if isUsingDeepSeekAccount {
            return "deepseek-flash"
        }
        if isUsingRankAIFree {
            return Self.rankAIModel
        }
        let trimmed = apiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if effectiveProtocol == .openai && isThinking && isDeepSeekOfficial && (trimmed.isEmpty || trimmed == "deepseek-chat") {
            return "deepseek-reasoner"
        }
        if !trimmed.isEmpty {
            return trimmed
        }
        switch effectiveProtocol {
        case .anthropic: return "deepseek-flash"
        case .gemini: return AIClient.defaultGeminiModel
        case .openai: return "deepseek-chat"
        }
    }

    /// Model used for context compaction summaries (always routed to built-in RankAI free endpoint).
    var compactionModel: String {
        Self.rankAIModel
    }

    var profileDisplayName: String {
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
        legacyRankAIFreeNotice = false
        if !isRankChordSignedIn && authMode != .rankaiFree {
            UserDefaults.standard.set(authMode.rawValue, forKey: Keys.authMode)
        }
    }

    func completeAuthentication() {
        legacyRankAIFreeNotice = false
        if !migrationPromptHandled {
            showMigrationPrompt = true
        }
        Task { await refreshBalance(force: true) }
    }

    func signInDeepSeekAccount(token: String, label: String?) {
        dshToken = token
        dshAccountLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "DeepSeek API 账号"
        authMode = .deepseekAccount
        completeAuthentication()
    }

    func signOutDeepSeekAccount() {
        dshToken = ""
        dshAccountLabel = ""
        if authMode == .deepseekAccount {
            let hasKey = !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            authMode = (!hasKey && isRankChordSignedIn) ? .rankaiFree : .apiKey
        }
        accountBalance = nil
        UserDefaults.standard.removeObject(forKey: Keys.cachedBalance)
    }

    func applyRankChordAuth(
        accessToken: String,
        refreshToken: String,
        expiresIn: Int,
        sessionId: String?,
        user: RankChordAccountUser,
        activate: Bool = true
    ) {
        let sameUser = rcUser?.id == user.id
        rcAccessToken = accessToken
        rcRefreshToken = refreshToken
        rcAccessExpiresAt = Date().timeIntervalSince1970 + Double(max(60, expiresIn))
        if let sessionId, !sessionId.isEmpty {
            rcSessionId = sessionId
        }
        rcUser = user
        if !sameUser {
            rcRankaiApiKey = ""
            rcRankaiKeyId = ""
            rcDailyQuotaMode = "unlimited"
        }
        if activate {
            authMode = .rankaiFree
            completeAuthentication()
        }
    }

    func updateRankChordTokens(
        accessToken: String,
        refreshToken: String,
        expiresIn: Int,
        sessionId: String?,
        user: RankChordAccountUser?
    ) {
        rcAccessToken = accessToken
        rcRefreshToken = refreshToken
        rcAccessExpiresAt = Date().timeIntervalSince1970 + Double(max(60, expiresIn))
        if let sessionId, !sessionId.isEmpty {
            rcSessionId = sessionId
        }
        if let user {
            rcUser = user
        }
    }

    func setRankChordRankAIKey(apiKey: String, keyId: String?, dailyQuotaMode: String?) {
        rcRankaiApiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        rcRankaiKeyId = keyId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let mode = dailyQuotaMode?.trimmingCharacters(in: .whitespacesAndNewlines), !mode.isEmpty {
            rcDailyQuotaMode = mode
        }
    }

    func updateRankChordDailyQuotaMode(_ mode: String) {
        let clean = mode.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = clean.isEmpty ? "unlimited" : clean
        if rcDailyQuotaMode != target {
            rcDailyQuotaMode = target
        }
    }

    func clearRankChordAuthLocal() {
        rcAccessToken = ""
        rcRefreshToken = ""
        rcAccessExpiresAt = 0
        rcSessionId = ""
        rcUser = nil
        rcRankaiApiKey = ""
        rcRankaiKeyId = ""
        rcDailyQuotaMode = "unlimited"
        if authMode == .rankaiFree {
            let hasToken = !dshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            authMode = hasToken ? .deepseekAccount : .apiKey
        }
        accountBalance = nil
        UserDefaults.standard.removeObject(forKey: Keys.cachedBalance)
    }

    @discardableResult
    func enableRankAIFree() -> Bool {
        guard isRankChordSignedIn else { return false }
        authMode = .rankaiFree
        accountBalance = nil
        UserDefaults.standard.removeObject(forKey: Keys.cachedBalance)
        Task { await refreshBalance(force: true) }
        return true
    }

    func disableRankAIFree() {
        let hasToken = !dshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        authMode = hasToken ? .deepseekAccount : .apiKey
        Task { await refreshBalance(force: true) }
    }

    func signOutAll() {
        Task { await RankChordAccountService.logout(settings: self) }
        dshToken = ""
        dshAccountLabel = ""
        apiKey = ""
        authMode = .apiKey
        accountBalance = nil
        UserDefaults.standard.removeObject(forKey: Keys.cachedBalance)
    }

    func dismissMigrationPrompt() {
        migrationPromptHandled = true
        showMigrationPrompt = false
    }

    func applyPreset(_ preset: ProviderPreset) {
        apiProtocol = preset.apiProtocol
        apiBaseUrl = preset.baseUrl
        apiModel = preset.defaultModel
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
        if authMode == .apiKey && apiProtocol == .gemini {
            accountBalance = nil
            return
        }
        if !force, let last = lastBalanceRefreshAt, Date().timeIntervalSince(last) < 15 {
            return
        }
        isLoadingBalance = true
        defer { isLoadingBalance = false }
        lastBalanceRefreshAt = Date()
        let result = await AIClient.fetchBalance(
            secret: activeSecret,
            useAccount: isUsingDeepSeekAccount,
            baseUrl: effectiveBaseUrl,
            locale: locale
        )
        if let mode = result?.dailyQuotaMode, !mode.isEmpty, isUsingRankAIFree {
            updateRankChordDailyQuotaMode(mode)
        }
        accountBalance = result
        if let result, let data = try? JSONEncoder().encode(result) {
            UserDefaults.standard.set(data, forKey: Keys.cachedBalance)
        }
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
