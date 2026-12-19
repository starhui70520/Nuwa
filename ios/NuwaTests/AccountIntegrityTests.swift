//
//  AccountIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证账户凭据原子持久化、RankChord / DeepSeek 登录代际隔离（Generation Isolation）、
//           Provider 切换时余额与后台任务（赞助压缩 / 角色记忆提取）授权边界的完整性。
//  调用链与依赖：AccountIntegrityTests -> SettingsStore / CredentialVault / RankChordAccountService /
//              RankAIBalanceService / SponsoredCompaction / CharacterLLMConfig / AuthPresentation。
//  核心约束：
//  1. Keychain（CredentialVault）写入失败时，内存态与 UserDefaults 必须保持旧账户或旧 Provider 配置不变；
//  2. 跨登出或切号期间在途的 Token 刷新、Managed Key 置换、钱包查询与兑换请求不得污染新账户（通过 generation 校验）；
//  3. 外部赞助压缩（SponsoredCompaction）与自动角色记忆提取需独立授权，且在切换 API Key 时自动失效重置。
//

import Foundation
import XCTest
@testable import Nuwa

/// 账户凭据原子性、异步请求代际隔离与跨渠道隐私授权边界单元测试套件。
final class AccountIntegrityTests: XCTestCase {
    /// 内存态凭据保险库桩件，支持通过 `fail` 开关模拟 Keychain 保存失败以验证原子回滚不变量。
    private final class FakeVault {
        var values: [String: String] = [:]
        var fail = false
        var vault: CredentialVault {
            CredentialVault(load: { self.values[$0] }, save: { value, account in
                if self.fail { return false }
                self.values[account] = value.isEmpty ? nil : value
                return true
            })
        }
    }

    /// 可挂起网络响应协调器 Actor，用于在首个请求发出后暂停传输层，以便在途并发注入登出或切号操作。
    private actor PausedResponse {
        var calls = 0
        private var waiters = [CheckedContinuation<Void, Never>]()
        private var reply: CheckedContinuation<(Int, Data), Never>?

        /// 拦截首次传输请求并挂起等待外部 `resume`；若发生二次重试调用则直接返回 HTTP 503。
        func request() async -> (Int, Data) {
            calls += 1
            if calls > 1 { return (503, Data()) }
            return await withCheckedContinuation { continuation in
                reply = continuation
                for waiter in waiters { waiter.resume() }
                waiters.removeAll()
            }
        }

        /// 等待被测任务实际进入网络请求点，消除并发竞态时序不确定性。
        func waitForRequest() async {
            if calls > 0 { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        /// 恢复挂起的首个请求并返回预设 HTTP 状态码与响应体。
        func resume(_ code: Int, data: Data = Data()) {
            reply?.resume(returning: (code, data))
            reply = nil
        }
    }

    /// 创建每个用例隔离的临时 `UserDefaults` 域并在 teardown 时自动清理。
    private func preferences() throws -> UserDefaults {
        let name = "nuwa-account-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    /// 构建绑定指定内存保险库与偏好存储的 `SettingsStore` 实例（默认禁用真实余额加载）。
    @MainActor
    private func store(_ vault: FakeVault, _ defaults: UserDefaults) -> SettingsStore {
        SettingsStore(defaults: defaults, vault: vault.vault, balanceLoader: { _, _, _, _ in nil })
    }

    /// 构造指定用户 ID 的合成 RankChord 登录认证结果。
    private func outcome(_ id: String) -> RankChordAuthOutcome {
        RankChordAuthOutcome(
            accessToken: UUID().uuidString, refreshToken: UUID().uuidString, expiresIn: 3600,
            sessionId: UUID().uuidString, isNewUser: false,
            user: RankChordAccountUser(id: id, username: id, nickname: id, primaryEmail: "")
        )
    }

    /// 在当前代际上应用指定 RankChord 账户登录态，并按需写入托管 RankAI API Key。
    @MainActor
    private func login(_ id: String, settings: SettingsStore, withKey: Bool = true) throws {
        try settings.applyRankChordAuth(outcome(id), activate: false, expected: settings.rankChordGeneration)
        if withKey {
            try settings.setRankChordRankAIKey(apiKey: UUID().uuidString, keyId: nil, dailyQuotaMode: nil,
                                              expected: settings.rankChordGeneration)
        }
    }

    /// 验证 Keychain 写入失败不会破坏既有账户状态，且本地登出状态在重新实例化 `SettingsStore` 后依然保持。
    @MainActor
    func testAtomicAccountWriteFailureAndLogoutSurviveRestart() async throws {
        let vault = FakeVault()
        let prefs = try preferences()
        let settings = store(vault, prefs)
        try login("A", settings: settings)
        let previous = settings.rankChord
        vault.fail = true
        XCTAssertThrowsError(try login("B", settings: settings))
        XCTAssertTrue(settings.rankChord == previous)
        XCTAssertTrue(store(vault, prefs).rankChord == previous)
        settings.clearRankChordAuthLocal()
        XCTAssertFalse(settings.isRankChordSignedIn)
        XCTAssertFalse(store(vault, prefs).isRankChordSignedIn)
    }

    /// 验证在途旧代际 Token 刷新请求返回 200（登出后）或 401（切换至新账户 B 后）时，均不能复活已登出账户或误清账户 B。
    @MainActor
    func testAStaleRefreshCannotRestoreLogoutOrClearAnotherAccount() async throws {
        for status in [200, 401] {
            let vault = FakeVault()
            let prefs = try preferences()
            let settings = store(vault, prefs)
            try login("A", settings: settings)
            let paused = PausedResponse()
            let generation = settings.rankChordGeneration
            let task = Task {
                await RankChordAccountService.$testTransport.withValue({ _ in await paused.request() }) {
                    await settings.refreshCoordinator.refresh(settings: settings, force: true, expected: generation)
                }
            }
            await paused.waitForRequest()
            settings.clearRankChordAuthLocal()
            if status == 401 { try login("B", settings: settings) }
            let next = outcome("A")
            let user = try JSONSerialization.jsonObject(with: JSONEncoder().encode(next.user))
            let data = try JSONSerialization.data(withJSONObject: [
                "access_token": next.accessToken, "refresh_token": next.refreshToken, "user": user
            ])
            await paused.resume(status, data: data)
            let result = await task.value
            XCTAssertNil(result)
            XCTAssertEqual(settings.rcUser?.id, status == 401 ? "B" : nil)
            XCTAssertEqual(store(vault, prefs).rcUser?.id, settings.rcUser?.id)
        }
    }

    /// 验证旧账户发起的托管 RankAI Key 置换或钱包余额抓取在切号后返回 200 时，绝不会写入新账户状态。
    @MainActor
    func testStaleManagedExchangeAndWalletNeverCommitToReplacementAccount() async throws {
        for wallet in [false, true] {
            let settings = store(FakeVault(), try preferences())
            try login("A", settings: settings)
            let paused = PausedResponse()
            let task = Task {
                await RankChordAccountService.$testTransport.withValue({ _ in await paused.request() }) {
                    if wallet { return (try? await RankAIBalanceService.fetchWallet(settings: settings)) != nil }
                    return await RankChordAccountService.exchangeManagedRankAIKey(settings: settings, force: true)
                }
            }
            await paused.waitForRequest()
            try login("B", settings: settings)
            let expected = settings.rankChord
            let data = try JSONSerialization.data(withJSONObject: [
                "api_key": UUID().uuidString, "billing_mode": "strict_billing", "app_daily_quota_mode": "daily_random"
            ])
            await paused.resume(200, data: data)
            let accepted = await task.value
            XCTAssertFalse(accepted)
            XCTAssertTrue(settings.rankChord == expected)
        }
    }

    /// 验证订阅兑换请求在等待期间发生切号后若收到 HTTP 401，不会在新账户凭据下自动发起二次重试。
    @MainActor
    func testRedeemDoesNotRetryA401UnderAnotherAccount() async throws {
        let settings = store(FakeVault(), try preferences())
        try login("A", settings: settings)
        let paused = PausedResponse()
        let task = Task {
            await RankChordAccountService.$testTransport.withValue({ _ in await paused.request() }) {
                try? await RankAIBalanceService.redeemSubscription(code: "fixture", settings: settings)
            }
        }
        await paused.waitForRequest()
        try login("B", settings: settings)
        await paused.resume(401)
        let result = await task.value
        let count = await paused.calls
        XCTAssertNil(result)
        XCTAssertEqual(count, 1)
    }

    /// 验证 `rankaiFree` 模式下托管 Key 置换失败时严格失败关闭（Fail-Closed），不会静默回退到用户自备的第三方 API Key。
    @MainActor
    func testManagedKeyFailureNeverFallsBackToAnotherChannel() async throws {
        let settings = store(FakeVault(), try preferences())
        try settings.installAPIKey(UUID().uuidString, api: .openai, baseURL: "http://localhost:3100", model: "local")
        try login("A", settings: settings, withKey: false)
        settings.authMode = .rankaiFree
        let paths = LockedState { [String]() }
        await RankChordAccountService.$testTransport.withValue({ request in
            paths.withLock { $0.append(request.url?.path ?? "") }
            return (503, Data())
        }) {
            let result = try? await RankAIBalanceService.redeemSubscription(code: "fixture", settings: settings)
            XCTAssertNil(result)
        }
        XCTAssertTrue(settings.activeSecret.isEmpty)
        XCTAssertFalse(settings.hasActiveCredential)
        XCTAssertEqual(paths.withLock { $0 }, ["/v1/app/auth/exchange"])
    }

    /// 验证自定义 Provider 写入失败时保持旧配置原子一致，且成功切换 Provider 后在途旧余额查询结果被丢弃。
    @MainActor
    func testProviderIdentityAndBalanceStayTogetherAcrossReconfiguration() async throws {
        let vault = FakeVault()
        let prefs = try preferences()
        let paused = PausedResponse()
        let settings = SettingsStore(defaults: prefs, vault: vault.vault, balanceLoader: { _, _, _, _ in
            _ = await paused.request()
            return AccountBalance(currency: "CNY", totalBalance: "7", formatted: "old", isAvailable: true)
        })
        try settings.installAPIKey(UUID().uuidString, api: .openai, baseURL: "http://localhost:3100", model: "local")
        let previous = settings.providerProfile
        vault.fail = true
        XCTAssertThrowsError(try settings.installAPIKey(UUID().uuidString, api: .gemini, baseURL: "", model: "gemini"))
        XCTAssertTrue(store(vault, prefs).providerProfile == previous)
        vault.fail = false
        let task = Task { await settings.refreshBalance(force: true) }
        await paused.waitForRequest()
        try settings.installAPIKey(UUID().uuidString, api: .gemini, baseURL: "", model: "gemini")
        await paused.resume(200)
        await task.value
        XCTAssertNil(settings.accountBalance)
        XCTAssertFalse(settings.isLoadingBalance)
        XCTAssertEqual(store(vault, prefs).effectiveBaseUrl, AIClient.defaultGeminiBaseUrl)
    }

    /// 验证外部赞助压缩、图片文字送检与角色记忆自动提取需要各自独立授权，并在重装 API Key 时按代际全部重置，而在 RankAI 官方免费模式下自动放行。
    @MainActor
    func testExternalCompactionAndMemoryNeedSeparateApprovalAndResetOnSwitch() async throws {
        let settings = store(FakeVault(), try preferences())
        try settings.installAPIKey(UUID().uuidString, api: .openai, baseURL: "http://localhost:3100", model: "local")
        var session = ChatSession()
        session.autoCompact = true
        settings.autoCompactEnabled = true
        XCTAssertFalse(settings.shouldAutoCompact(session))
        XCTAssertNil(SponsoredCompaction(settings: settings, source: .manual))
        XCTAssertNil(SponsoredCompaction(settings: settings, source: .auto, manualApproval: settings.providerGeneration))
        let once = try XCTUnwrap(SponsoredCompaction(settings: settings, source: .manual,
                                                     manualApproval: settings.providerGeneration))
        XCTAssertFalse(once.includeImageText)
        settings.allowCompactionImageText = true
        XCTAssertFalse(once.includeImageText)
        let withText = try XCTUnwrap(SponsoredCompaction(settings: settings, source: .manual,
                                                         manualApproval: settings.providerGeneration))
        XCTAssertTrue(withText.includeImageText)
        settings.allowCompactionImageText = false
        XCTAssertFalse(withText.isAllowed(settings))
        let request = once.request(prompt: "p", system: "s")
        XCTAssertEqual(request.baseUrl, SettingsStore.rankAIBaseUrl)
        XCTAssertTrue(request.secret != settings.activeSecret)
        XCTAssertTrue(request.requiresSummaryFinish)
        XCTAssertNotNil(request.compactionLimit)
        XCTAssertFalse(settings.shouldAutoCompact(session))
        settings.allowExternalCompaction = true
        XCTAssertTrue(settings.shouldAutoCompact(session))
        XCTAssertFalse(settings.mayExtractMemoryAutomatically)
        settings.allowAutomaticCharacterMemory = true
        XCTAssertTrue(settings.mayExtractMemoryAutomatically)
        let memory = CharacterLLMConfig.from(settings).backgroundRequest(prompt: "p", system: "s")
        XCTAssertEqual(memory.baseUrl, "http://localhost:3100")
        XCTAssertTrue(memory.secret == settings.activeSecret)
        session.autoCompact = false
        XCTAssertFalse(settings.shouldAutoCompact(session))
        try settings.installAPIKey(UUID().uuidString, api: .gemini, baseURL: "", model: "gemini")
        XCTAssertFalse(once.isAllowed(settings))
        XCTAssertFalse(settings.allowCompactionImageText)
        XCTAssertFalse(settings.mayUseSponsoredCompaction)
        XCTAssertFalse(settings.mayExtractMemoryAutomatically)
        try login("A", settings: settings)
        settings.authMode = .rankaiFree
        XCTAssertTrue(settings.mayUseSponsoredCompaction)
        XCTAssertTrue(settings.mayExtractMemoryAutomatically)
        XCTAssertNotNil(SponsoredCompaction(settings: settings, source: .manual))
        XCTAssertTrue(CharacterLLMConfig.from(settings).backgroundRequest(prompt: "p", system: "s").secret == settings.rcRankaiApiKey)
    }

    /// 验证 DeepSeek 网页账号即使在保险库故障下登出仍会清理浏览器会话，并拒绝登出前旧登录弹窗的迟到回调，且重启后不残留登录态。
    @MainActor
    func testDeepSeekLogoutPurgesBrowserAndRejectsAnEarlierPresentationBeforeAndAfterRestart() async throws {
        var cleanups = 0
        let defaults = try preferences(), vault = FakeVault()
        let settings = SettingsStore(defaults: defaults, vault: vault.vault, clearBrowserSession: { cleanups += 1 },
                                     balanceLoader: { _, _, _, _ in nil })
        let shown = settings.providerGeneration
        XCTAssertTrue(settings.signInDeepSeekAccount(token: UUID().uuidString, label: "test", expected: shown))
        XCTAssertTrue(settings.isUsingDeepSeekAccount)
        let old = settings.providerGeneration
        vault.fail = true
        settings.signOutDeepSeekAccount()
        vault.fail = false
        XCTAssertEqual(cleanups, 1)
        XCTAssertFalse(settings.signInDeepSeekAccount(token: UUID().uuidString, label: "old", expected: old))
        XCTAssertFalse(settings.isUsingDeepSeekAccount)
        XCTAssertFalse(store(vault, defaults).isUsingDeepSeekAccount)
    }

    /// 验证认证容器视图曝光（`appeared`）与浏览器就绪（`prepared`）无论先后到达，均仅在双条件同时满足的瞬间触发一次就绪信号。
    func testLoginWaitsForPresentationAndBrowserReadinessInEitherOrder() {
        var first = AuthPresentation()
        XCTAssertFalse(first.ready(appeared: true))
        XCTAssertTrue(first.ready(prepared: true))
        XCTAssertFalse(first.ready(appeared: true))
        var second = AuthPresentation()
        XCTAssertFalse(second.ready(prepared: true))
        XCTAssertTrue(second.ready(appeared: true))
        XCTAssertFalse(second.ready(prepared: true))
    }
}
