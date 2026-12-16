import Foundation
import XCTest
@testable import Nuwa

final class AccountIntegrityTests: XCTestCase {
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

    private actor PausedResponse {
        var calls = 0
        private var waiters = [CheckedContinuation<Void, Never>]()
        private var reply: CheckedContinuation<(Int, Data), Never>?

        func request() async -> (Int, Data) {
            calls += 1
            if calls > 1 { return (503, Data()) }
            return await withCheckedContinuation { continuation in
                reply = continuation
                for waiter in waiters { waiter.resume() }
                waiters.removeAll()
            }
        }

        func waitForRequest() async {
            if calls > 0 { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func resume(_ code: Int, data: Data = Data()) {
            reply?.resume(returning: (code, data))
            reply = nil
        }
    }

    private func preferences() throws -> UserDefaults {
        let name = "nuwa-account-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    @MainActor
    private func store(_ vault: FakeVault, _ defaults: UserDefaults) -> SettingsStore {
        SettingsStore(defaults: defaults, vault: vault.vault, balanceLoader: { _, _, _, _ in nil })
    }

    private func outcome(_ id: String) -> RankChordAuthOutcome {
        RankChordAuthOutcome(
            accessToken: UUID().uuidString, refreshToken: UUID().uuidString, expiresIn: 3600,
            sessionId: UUID().uuidString, isNewUser: false,
            user: RankChordAccountUser(id: id, username: id, nickname: id, primaryEmail: "")
        )
    }

    @MainActor
    private func login(_ id: String, settings: SettingsStore, withKey: Bool = true) throws {
        try settings.applyRankChordAuth(outcome(id), activate: false, expected: settings.rankChordGeneration)
        if withKey {
            try settings.setRankChordRankAIKey(apiKey: UUID().uuidString, keyId: nil, dailyQuotaMode: nil,
                                              expected: settings.rankChordGeneration)
        }
    }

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
