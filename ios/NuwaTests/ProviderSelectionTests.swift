import Foundation
import XCTest
@testable import Nuwa

final class ProviderSelectionTests: XCTestCase {
    private final class Fixture {
        let domain = "nuwa-routes-" + UUID().uuidString
        let defaults: UserDefaults
        var values: [String: String] = [:]
        let balances = LockedState { [String]() }
        var denyWrites = false
        let user = UUID().uuidString

        init() { defaults = UserDefaults(suiteName: domain)! }
        deinit { defaults.removePersistentDomain(forName: domain) }

        @MainActor
        func open() -> SettingsStore {
            let vault = CredentialVault(load: { self.values[$0] }, save: { value, key in
                guard !self.denyWrites else { return false }
                self.values[key] = value.isEmpty ? nil : value
                return true
            })
            let log = balances
            return SettingsStore(defaults: defaults, vault: vault, clearBrowserSession: {},
                                 balanceLoader: { _, _, base, _ in
                                     log.withLock { $0.append(base) }
                                     return nil
                                 })
        }

        @MainActor
        func installKey(_ settings: SettingsStore) throws {
            try settings.installAPIKey(UUID().uuidString, api: .openai,
                                       baseURL: "https://custom.test.invalid/v1", model: "fixture")
        }

        @MainActor
        func login(_ settings: SettingsStore) throws {
            let result = RankChordAuthOutcome(
                accessToken: UUID().uuidString, refreshToken: UUID().uuidString,
                expiresIn: 3600, sessionId: UUID().uuidString, isNewUser: false,
                user: RankChordAccountUser(id: user, username: user, nickname: user, primaryEmail: "")
            )
            try settings.applyRankChordAuth(result, activate: false, expected: settings.rankChordGeneration)
            try settings.setRankChordRankAIKey(apiKey: UUID().uuidString, keyId: nil, dailyQuotaMode: nil,
                                               expected: settings.rankChordGeneration)
        }

        @MainActor
        func configureAll() throws -> SettingsStore {
            let settings = open()
            try installKey(settings)
            XCTAssertTrue(settings.signInDeepSeekAccount(token: UUID().uuidString, label: "saved"))
            try login(settings)
            settings.authMode = .rankaiFree
            return settings
        }
    }

    @MainActor
    private func assertInactive(_ settings: SettingsStore, _ mode: AuthMode) {
        XCTAssertEqual(settings.authMode, mode)
        XCTAssertFalse(settings.hasActiveCredential)
        XCTAssertTrue(settings.activeSecret.isEmpty)
        XCTAssertTrue(settings.accountBalance == nil)
        XCTAssertTrue(settings.speechRoute == nil)
        XCTAssertFalse(settings.mayUseSponsoredCompaction)
        XCTAssertFalse(settings.mayExtractMemoryAutomatically)
        XCTAssertFalse(CharacterLLMConfig.from(settings).hasActiveCredential)
    }

    @MainActor
    func testLegacyFreeWithoutAccountWaitsForChoiceAndShowsUpgradeOnlyOnce() async throws {
        let fixture = Fixture()
        let prefs = fixture.defaults
        prefs.set(AuthMode.rankaiFree.rawValue, forKey: "nuwa.authMode")
        prefs.set("https://custom.test.invalid/v1", forKey: "nuwa.apiBaseUrl")
        fixture.values["nuwa_api_key"] = UUID().uuidString
        fixture.values["nuwa_dsh_token"] = UUID().uuidString
        let old = fixture.open()
        assertInactive(old, .rankaiFree)
        XCTAssertTrue(old.legacyRankAIFreeNotice)
        XCTAssertEqual(old.effectiveBaseUrl, SettingsStore.rankAIBaseUrl)
        XCTAssertEqual(old.savedChannels, [.deepseekAccount, .apiKey])
        old.dismissLegacyRankAIFreeNotice()
        let reopened = fixture.open()
        XCTAssertFalse(reopened.legacyRankAIFreeNotice)
        assertInactive(reopened, .rankaiFree)
        await reopened.refreshBalance(force: true)
        XCTAssertTrue(fixture.balances.withLock { $0.isEmpty })
        XCTAssertFalse(reopened.selectSavedChannel(.rankaiFree))
        XCTAssertTrue(reopened.selectSavedChannel(.apiKey))
        XCTAssertEqual(reopened.effectiveBaseUrl, "https://custom.test.invalid/v1")
        XCTAssertTrue(reopened.hasActiveCredential)
        XCTAssertEqual(fixture.open().authMode, .apiKey)
    }

    @MainActor
    func testPersonalLogoutDoesNotSwitchToSavedDeepSeekOrCustomCredentials() throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        fixture.denyWrites = true
        settings.clearRankChordAuthLocal()
        fixture.denyWrites = false
        assertInactive(settings, .rankaiFree)
        let next = fixture.open()
        assertInactive(next, .rankaiFree)
        XCTAssertFalse(next.legacyRankAIFreeNotice)
        XCTAssertEqual(next.savedChannels, [.deepseekAccount, .apiKey])
        XCTAssertTrue(next.selectSavedChannel(.deepseekAccount))
        XCTAssertTrue(next.isUsingDeepSeekAccount)
        XCTAssertEqual(next.effectiveBaseUrl, AIClient.deepSeekOrigin)
    }

    @MainActor
    func testDeepSeekLogoutDoesNotSwitchToSavedPersonalOrCustomCredentials() throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        XCTAssertTrue(settings.selectSavedChannel(.deepseekAccount))
        fixture.denyWrites = true
        settings.signOutDeepSeekAccount()
        fixture.denyWrites = false
        assertInactive(settings, .deepseekAccount)
        let next = fixture.open()
        assertInactive(next, .deepseekAccount)
        XCTAssertEqual(next.effectiveBaseUrl, AIClient.deepSeekOrigin)
        XCTAssertEqual(next.savedChannels, [.rankaiFree, .apiKey])
        XCTAssertTrue(next.selectSavedChannel(.rankaiFree))
        XCTAssertTrue(next.isUsingRankAIFree)
        XCTAssertTrue(next.activeSecret == next.rcRankaiApiKey)
    }

    @MainActor
    func testRefreshRejectionEndsOnlyThePersonalSessionAndTransientFailureDoesNotSwitch() async throws {
        for status in [401, 503] {
            let fixture = Fixture()
            let settings = try fixture.configureAll()
            let generation = settings.rankChordGeneration
            let result = await RankChordAccountService.$testTransport.withValue({ request in
                XCTAssertEqual(request.url?.path, "/api/v1/auth/refresh")
                return (status, Data())
            }) {
                await settings.refreshCoordinator.refresh(settings: settings, force: true, expected: generation)
            }
            XCTAssertTrue(result == nil)
            XCTAssertEqual(settings.authMode, .rankaiFree)
            let next = fixture.open()
            XCTAssertFalse(next.legacyRankAIFreeNotice)
            if status == 401 {
                assertInactive(settings, .rankaiFree)
                assertInactive(next, .rankaiFree)
                XCTAssertFalse(settings.isRankChordSignedIn)
                XCTAssertEqual(next.savedChannels, [.deepseekAccount, .apiKey])
            } else {
                XCTAssertTrue(next.isUsingRankAIFree)
                XCTAssertTrue(next.hasPersonalRankAIKey)
            }
        }
    }

    @MainActor
    func testUnreadableAtomicRecordsCannotResurrectOlderCredentials() throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        settings.authMode = .apiKey
        fixture.values["nuwa_provider_profile_v2"] = "unreadable"
        fixture.values["nuwa_api_key"] = UUID().uuidString
        assertInactive(fixture.open(), .apiKey)
        fixture.values["nuwa_provider_profile_v2"] = nil
        assertInactive(fixture.open(), .apiKey)

        settings.authMode = .rankaiFree
        fixture.values["nuwa_rc_session_v2"] = "unreadable"
        fixture.values["nuwa_rc_access_token"] = UUID().uuidString
        fixture.defaults.set(try JSONEncoder().encode(settings.rcUser), forKey: "nuwa.rcUser")
        let next = fixture.open()
        assertInactive(next, .rankaiFree)
        XCTAssertFalse(next.isRankChordSignedIn)
        XCTAssertFalse(next.legacyRankAIFreeNotice)
    }

    @MainActor
    func testPreSelectorMigrationRequiresOneKnownSourceAndNoLogoutOrConflict() throws {
        let fixture = Fixture()
        let prefs = fixture.defaults
        let key = "nuwa.authMode"
        fixture.values["nuwa_dsh_token"] = UUID().uuidString
        XCTAssertEqual(fixture.open().authMode, .deepseekAccount)
        XCTAssertEqual(prefs.string(forKey: key), AuthMode.deepseekAccount.rawValue)
        prefs.removeObject(forKey: key)
        fixture.values["nuwa_api_key"] = UUID().uuidString
        prefs.set("https://custom.test.invalid", forKey: "nuwa.apiBaseUrl")
        let ambiguous = fixture.open()
        assertInactive(ambiguous, .unselected)
        XCTAssertEqual(ambiguous.savedChannels, [.deepseekAccount, .apiKey])
        fixture.values["nuwa_dsh_token"] = nil
        assertInactive(fixture.open(), .unselected)
        prefs.removeObject(forKey: key)
        XCTAssertEqual(fixture.open().authMode, .apiKey)
        prefs.set("future-route", forKey: key)
        assertInactive(fixture.open(), .unselected)
        prefs.removeObject(forKey: key)
        prefs.set(true, forKey: "nuwa.rcSignedOut")
        assertInactive(fixture.open(), .unselected)
        prefs.removeObject(forKey: key)
        prefs.removeObject(forKey: "nuwa.rcSignedOut")
        prefs.removeObject(forKey: "nuwa.apiBaseUrl")
        assertInactive(fixture.open(), .unselected)
    }

    @MainActor
    func testEditingProviderCannotReuseAKeyOnAnotherProtocolEndpointOrLogin() throws {
        let fixture = Fixture()
        let settings = fixture.open()
        try fixture.installKey(settings)
        let draft = ProviderKeyDraft(saved: settings)
        let original = settings.apiBaseUrl
        let generation = settings.providerGeneration
        XCTAssertFalse(draft.text(api: .openai, baseURL: original, generation: generation).isEmpty)
        for base in [AIClient.deepSeekOrigin, original + "/other", "", "http://localhost:3100"] {
            XCTAssertTrue(draft.text(api: .openai, baseURL: base, generation: generation).isEmpty)
        }
        XCTAssertTrue(draft.text(api: .gemini, baseURL: original, generation: generation).isEmpty)
        try fixture.installKey(settings)
        XCTAssertTrue(draft.text(api: .openai, baseURL: original, generation: settings.providerGeneration).isEmpty)
    }

    @MainActor
    func testPersonalCheckinWhileCustomProviderSelectedNeverRefreshesCustomBalance() async throws {
        let fixture = Fixture()
        let settings = fixture.open()
        try fixture.installKey(settings)
        try fixture.login(settings)
        let before = settings.providerGeneration
        let personal = settings.rcRankaiApiKey
        let paths = LockedState { [String]() }
        defer { UserDefaults.standard.removeObject(forKey: "rankai_checkin_" + fixture.user) }
        await RankChordAccountService.$testTransport.withValue({ request in
            let path = request.url?.path ?? ""
            paths.withLock { $0.append(path) }
            if path == "/v1/user/checkin" {
                XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + personal)
                return (200, Data(#"{"mode":"daily_grant","granted":true,"granted_credits":1}"#.utf8))
            }
            return (503, Data())
        }) {
            await RankChordAccountService.syncOnActive(settings: settings)
        }
        XCTAssertEqual(paths.withLock { $0.filter { $0 == "/v1/user/checkin" }.count }, 1)
        XCTAssertTrue(fixture.balances.withLock { $0.isEmpty })
        settings.clearRankChordAuthLocal()
        XCTAssertEqual(settings.providerGeneration, before)
        XCTAssertEqual(settings.authMode, .apiKey)
        XCTAssertTrue(settings.hasActiveCredential)
    }

    @MainActor
    func testLoginResponseCannotReactivateAfterUserSelectsAnotherChannel() async throws {
        let fixture = Fixture()
        let settings = fixture.open()
        try fixture.installKey(settings)
        settings.authMode = .rankaiFree
        let data = try JSONSerialization.data(withJSONObject: [
            "access_token": UUID().uuidString, "refresh_token": UUID().uuidString,
            "user": ["id": "account", "username": "account", "nickname": "", "primary_email": ""]
        ])
        await RankChordAccountService.$testTransport.withValue({ _ in
            await MainActor.run { _ = settings.selectSavedChannel(.apiKey) }
            return (200, data)
        }) {
            do {
                _ = try await RankChordAccountService.verifyEmailOtp(
                    email: "fixture@example.invalid", code: "000000", settings: settings
                )
                XCTFail("A superseded login should have been cancelled")
            } catch is CancellationError {
                // Expected.
            } catch {
                XCTFail("Wrong error type")
            }
        }
        XCTAssertEqual(settings.authMode, .apiKey)
        XCTAssertFalse(settings.isRankChordSignedIn)
        XCTAssertFalse(fixture.open().isRankChordSignedIn)
    }

    @MainActor
    func testQueuedUploadIsCancelledOnLogoutAndOriginalIsRetainedForRetry() async throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        let (file, _) = try AttachmentStore.saveLocally(data: Data("example".utf8), originalName: "note.txt", isImage: false)
        let local = try XCTUnwrap(AttachmentStore.localURL(for: file))
        defer { try? FileManager.default.removeItem(at: local) }
        let calls = LockedState { 0 }
        let store = DraftStore { _, _, _ in
            calls.withLock { $0 += 1 }
            return "placeholder"
        }
        let id = UUID()
        let entry = DraftAttachment(id: file.id, file: file, status: .failed("retry"))
        store.drafts[id.uuidString] = DraftEntry(text: "draft", attachments: [entry])
        let queued = try XCTUnwrap(store.retryAttachment(fileId: file.id, for: id, settings: settings, onToast: { _ in }))
        settings.clearRankChordAuthLocal()
        store.cancelProviderWork(keeping: settings.providerGeneration)
        await queued.value
        XCTAssertTrue(queued.isCancelled)
        XCTAssertTrue(store.retryAttachment(fileId: file.id, for: id, settings: settings, onToast: { _ in }) == nil)
        XCTAssertEqual(calls.withLock { $0 }, 0)
        let saved = try XCTUnwrap(store.draft(for: id).attachments.first)
        XCTAssertTrue(saved.file.serverId == nil && saved.file.serverIdScope == nil)
        XCTAssertEqual(saved.file.localFileName, file.localFileName)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: local.path))
        XCTAssertFalse(store.canSend(for: id, isBusy: false))
        XCTAssertTrue(settings.selectSavedChannel(.apiKey))
        let retry = try XCTUnwrap(store.retryAttachment(fileId: file.id, for: id, settings: settings, onToast: { _ in }))
        await retry.value
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertTrue(store.canSend(for: id, isBusy: false))
        XCTAssertEqual(store.draft(for: id).text, "draft")
    }

    @MainActor
    func testUploadReplyFromOlderSelectionCannotPopulateDraftAfterSwitchingBack() async throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        let original = AttachmentRequestContext(settings: settings)
        let (file, _) = try AttachmentStore.saveLocally(data: Data("example".utf8), originalName: "note.txt", isImage: false)
        let local = try XCTUnwrap(AttachmentStore.localURL(for: file))
        defer { try? FileManager.default.removeItem(at: local) }
        let store = DraftStore { _, _, _ in
            await MainActor.run {
                XCTAssertTrue(settings.selectSavedChannel(.deepseekAccount))
                XCTAssertTrue(settings.selectSavedChannel(.rankaiFree))
            }
            return "superseded"
        }
        let id = UUID()
        let entry = DraftAttachment(id: file.id, file: file, status: .failed("retry"))
        store.drafts[id.uuidString] = DraftEntry(text: "draft", attachments: [entry])
        let task = try XCTUnwrap(store.retryAttachment(fileId: file.id, for: id, settings: settings, onToast: { _ in }))
        await task.value
        XCTAssertFalse(original == AttachmentRequestContext(settings: settings))
        let after = try XCTUnwrap(store.draft(for: id).attachments.first)
        guard case .failed = after.status else { return XCTFail("Expected explicit retry") }
        XCTAssertTrue(after.file.serverId == nil && after.file.serverIdScope == nil)
        XCTAssertEqual(after.file.localFileName, file.localFileName)
        XCTAssertFalse(store.canSend(for: id, isBusy: false))
    }

    @MainActor
    func testWalletAndRedemptionNeverUseOrRefreshSelectedCustomProvider() async throws {
        let fixture = Fixture()
        let settings = fixture.open()
        try fixture.installKey(settings)
        try fixture.login(settings)
        let personal = settings.rcRankaiApiKey
        let paths = LockedState { [String]() }
        try await RankChordAccountService.$testTransport.withValue({ request in
            let path = request.url?.path ?? ""
            paths.withLock { $0.append(path) }
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + personal)
            return (200, Data("{}".utf8))
        }) {
            _ = try await RankAIBalanceService.fetchWallet(settings: settings)
            _ = try await RankAIBalanceService.redeemSubscription(code: "offline-example", settings: settings)
        }
        XCTAssertEqual(paths.withLock { $0 }, ["/v1/user/wallet", "/v1/user/subscriptions/redeem"])
        XCTAssertTrue(fixture.balances.withLock { $0.isEmpty })
        XCTAssertEqual(settings.authMode, .apiKey)
    }
}
