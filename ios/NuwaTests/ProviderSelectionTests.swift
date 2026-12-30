//
//  ProviderSelectionTests.swift
//  NuwaTests
//
//  模块职责：验证多渠道鉴权模式（RankAI 官方账号、DeepSeek 网页账号、自定义 API Key、未选择态）的严格显式切换边界、
//           旧版无账号免费模式升级通知、原子记录损坏防旧密钥复活、表单编辑密钥掩码、后台签到/钱包通道隔离及草稿上传跨渠道取消语义。
//  调用链与依赖：ProviderSelectionTests -> SettingsStore / CredentialVault / RankChordAccountService /
//              RankAIBalanceService / ProviderKeyDraft / DraftStore / AttachmentStore / AttachmentRequestContext。
//  核心约束：
//  1. 任一当前激活渠道登出、Token 刷新遭 401 拒绝或原子 profile/session 记录损坏时，必须原地进入未激活无凭据态，严禁自动静默切换到已保存的其他渠道凭据；
//  2. 旧版多凭据并存或存在登出标记时，自动迁移必须停留在 `.unselected` 等待用户显式选择；
//  3. 用户切到自定义 Provider 期间，RankChord 个人每日签到、钱包查询与兑换仍走个人 RankAI Key，绝不触发自定义 Provider 余额查询；
//  4. 登出或切渠道再切回（Generation 变更）必须使排队中或在途的草稿附件上传作废并保留本地原件以供显式重试。
//

import Foundation
import XCTest
@testable import Nuwa

/// 多渠道凭据切换隔离、旧配置升级消歧、表单密钥防泄露与草稿上传跨渠道取消测试套件。
final class ProviderSelectionTests: XCTestCase {
    /// 封装独立 `UserDefaults` 域、可模拟写故障的内存 `CredentialVault` 与余额请求日志的测试夹具。
    private final class Fixture {
        let domain = "nuwa-routes-" + UUID().uuidString
        let defaults: UserDefaults
        var values: [String: String] = [:]
        let balances = LockedState { [String]() }
        var denyWrites = false
        let user = UUID().uuidString

        init() { defaults = UserDefaults(suiteName: domain)! }
        deinit { defaults.removePersistentDomain(forName: domain) }

        /// 打开绑定当前夹具存储与余额调用记录器的全新 `SettingsStore` 实例。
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

        /// 向指定 `SettingsStore` 安装测试用自定义 OpenAI 兼容 API Key。
        @MainActor
        func installKey(_ settings: SettingsStore) throws {
            try settings.installAPIKey(UUID().uuidString, api: .openai,
                                       baseURL: "https://custom.test.invalid/v1", model: "fixture")
        }

        /// 向指定 `SettingsStore` 登录测试 RankChord 账号并写入个人托管 RankAI Key。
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

        /// 同时配置自定义 API Key、DeepSeek 账号与 RankChord 账号，并将当前模式设为 `.rankaiFree`。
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

    /// 断言 `SettingsStore` 处于指定 `mode` 但无有效激活凭据，且余额、语音路由、赞助压缩、记忆提取与角色 LLM 配置全面关闭。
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
    func testIndependentSearchCredentialsAndConsentStayIsolatedAcrossRolesAndReopen() throws {
        let fixture = Fixture()
        let settings = fixture.open()
        let ordinary = WebSearchScope(session: UUID(), binding: nil)
        let role = WebSearchScope(session: UUID(), binding: SessionCreationBinding(
            sessionId: "first", mode: .characterChat, characterId: "character"))
        let other = WebSearchScope(session: UUID(), binding: role.binding)
        XCTAssertEqual(settings.searchProvider, .native)
        settings.setSearch(true, in: ordinary)
        XCTAssertEqual(try settings.turnSearch(in: ordinary, text: "test"), .native)
        XCTAssertEqual(try settings.turnSearch(in: role, text: "story"), .off)

        let key = UUID().uuidString
        let endpoint = "https://search.test.invalid/private"
        let profile = WebSearchProfile(provider: .custom, endpoint: endpoint, key: key)
        try settings.saveSearchProfile(profile)
        XCTAssertNotNil(fixture.values[WebSearchProvider.custom.account])
        let stored = String(describing: fixture.defaults.dictionaryRepresentation())
        XCTAssertFalse(stored.contains(key))
        XCTAssertFalse(stored.contains(endpoint))
        XCTAssertFalse(settings.searchIsOn(in: ordinary))
        XCTAssertFalse(settings.searchIsOn(in: role))
        settings.setSearch(true, in: role)
        XCTAssertEqual(try settings.turnSearch(in: role, text: "  story  "), .independent(profile, query: "story"))
        XCTAssertEqual(try settings.turnSearch(in: other, text: "secret"), .off)
        let preparingAttachment = settings.searchGeneration
        settings.leaveOtherSearchScopes(role)
        XCTAssertEqual(settings.searchGeneration, preparingAttachment)
        settings.leaveOtherSearchScopes(other)
        settings.leaveOtherSearchScopes(role)
        XCTAssertNotEqual(settings.searchGeneration, preparingAttachment)
        XCTAssertFalse(settings.searchIsOn(in: role))
        XCTAssertEqual(try settings.turnSearch(in: role, text: "story"), .off)
        let reopened = fixture.open()
        XCTAssertEqual(reopened.searchProvider, .custom)
        XCTAssertFalse(reopened.searchIsOn(in: role))
        XCTAssertEqual(reopened.savedSearchProfile(.custom), profile)
        reopened.removeAPIKey()
        XCTAssertEqual(reopened.savedSearchProfile(.custom), profile)
        fixture.denyWrites = true
        XCTAssertThrowsError(try reopened.saveSearchProfile(.init(provider: .tavily, key: key)))
        XCTAssertEqual(reopened.searchProvider, .custom)
        reopened.signOutAll()
        fixture.denyWrites = false
        let signedOut = fixture.open()
        XCTAssertNil(signedOut.savedSearchProfile(.custom))
        XCTAssertEqual(signedOut.searchProvider, .native)
    }

    /// 验证旧版未登录账号的 `rankaiFree` 配置启动后保持未激活等待用户手选渠道，且升级提示关闭后不再重复弹出。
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

    /// 验证个人 RankChord 账号登出（即使遭遇 Keychain 写入拒绝）后停留在未激活态，绝不自动切换至已保存的 DeepSeek 或自定义 API Key。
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

    /// 验证 DeepSeek 账号登出后保持当前渠道未激活，不擅自回退至已保存的个人 RankAI 账号或自定义密钥，直至用户显式切换。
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

    /// 验证刷新令牌返回 401 仅终结个人会话而不自动切往其他渠道，返回 503 瞬时故障则保留既有个人会话与托管 Key 可用。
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

    /// 验证原子化 v2 Profile 或 Session 记录损坏/缺失时，即使底层仍残留旧版裸密钥字段，也不会复活失效的旧凭据。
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

    /// 验证旧版无渠道选择器配置仅在存在唯一明确凭据且无登出标记/冲突时自动迁移，多渠道并存或未知模式一律置为 `.unselected`。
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

    /// 验证 Provider 编辑表单草稿（`ProviderKeyDraft`）在更改端点 URL、切换协议或重装密钥导致代际递增后立即清空旧密钥回显，防止密钥发往新端点。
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

    /// 验证当前选中自定义 API Key 时，应用回到前台触发的 RankChord 每日签到仅使用个人托管 Key 且不触发自定义渠道余额刷新，登出个人号也不影响当前自定义渠道。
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

    /// 验证邮箱验证码登录请求在途期间若用户主动切换到其他已保存渠道，迟到的登录成功响应以 `CancellationError` 中止且不覆盖所选渠道。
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

    /// 验证排队等待上传的草稿附件在账号登出时立即取消、清空远程引用并保留本地原文件，待用户显式切换到可用渠道后可重新上传发送。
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

    /// 验证附件上传途中若发生过渠道切换（即使随后又切回原渠道类型），因请求上下文代际已变，旧上传响应不得写入草稿而要求用户显式重试。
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

    /// 验证在自定义 Provider 激活状态下查询个人钱包与兑换订阅码，始终携带个人托管 Key 且不误刷自定义 Provider 余额或篡改当前 `authMode`。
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

    /// 验证第三方标准 Anthropic 代理下图片、PDF 与小纯文本在 `DraftStore.addFile` 与 `retryAttachment` 均直接本地就绪（零次访问 `/v1/files`），不支持内联的二进制文档遇到 404 时给出明确提示。
    @MainActor
    func testStandardAnthropicProxySkipsFilesUploadForInlineAttachmentsAndReports404ForDocx() async throws {
        let fixture = Fixture()
        let settings = fixture.open()
        try settings.installAPIKey(
            UUID().uuidString,
            api: .anthropic,
            baseURL: "https://proxy.anthropic.test.invalid/v1",
            model: "claude-sonnet-4-5"
        )
        XCTAssertTrue(AttachmentRequestContext(settings: settings).isStandardAnthropicProxy)

        let uploadCalls = LockedState { 0 }
        let store = DraftStore { _, _, _ in
            uploadCalls.withLock { $0 += 1 }
            throw AIClientError.httpError(404, "Not Found")
        }
        let sid = UUID()
        var toasts: [String] = []
        let pngBytes = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2m8AAAAASUVORK5CYII="))
        let pdfBytes = Data("%PDF-1.4\n%%EOF\n".utf8)
        let txtBytes = Data("inline rule text".utf8)

        let t1 = try XCTUnwrap(store.addFile(data: pngBytes, fileName: "shot.png", isImage: true, for: sid, settings: settings, onToast: { toasts.append($0) }))
        let t2 = try XCTUnwrap(store.addFile(data: pdfBytes, fileName: "spec.pdf", isImage: false, for: sid, settings: settings, onToast: { toasts.append($0) }))
        let t3 = try XCTUnwrap(store.addFile(data: txtBytes, fileName: "rule.txt", isImage: false, for: sid, settings: settings, onToast: { toasts.append($0) }))
        let added1 = await t1.value
        let added2 = await t2.value
        let added3 = await t3.value
        defer {
            for item in store.draft(for: sid).attachments {
                if let url = AttachmentStore.localURL(for: item.file) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        XCTAssertTrue(added1 && added2 && added3)
        XCTAssertEqual(uploadCalls.withLock { $0 }, 0)
        XCTAssertEqual(store.draft(for: sid).attachments.count, 3)
        XCTAssertTrue(store.draft(for: sid).attachments.allSatisfy { $0.status == .done })
        XCTAssertTrue(store.canSend(for: sid, isBusy: false))

        var entry = store.draft(for: sid)
        entry.attachments[1].status = .failed("stale")
        store.drafts[sid.uuidString] = entry
        let retryInline = store.retryAttachment(fileId: entry.attachments[1].id, for: sid, settings: settings, onToast: { toasts.append($0) })
        XCTAssertNil(retryInline)
        XCTAssertEqual(uploadCalls.withLock { $0 }, 0)
        XCTAssertEqual(store.draft(for: sid).attachments[1].status, .done)

        let (docxFile, _) = try AttachmentStore.saveLocally(data: Data("PK\u{03}\u{04}dummy".utf8), originalName: "manual.docx", isImage: false)
        defer {
            if let url = AttachmentStore.localURL(for: docxFile) { try? FileManager.default.removeItem(at: url) }
        }
        let docxSid = UUID()
        store.drafts[docxSid.uuidString] = DraftEntry(
            text: "",
            attachments: [DraftAttachment(id: docxFile.id, file: docxFile, status: .failed("retry"))]
        )
        let retryDocx = try XCTUnwrap(store.retryAttachment(fileId: docxFile.id, for: docxSid, settings: settings, onToast: { toasts.append($0) }))
        await retryDocx.value
        XCTAssertEqual(uploadCalls.withLock { $0 }, 1)
        XCTAssertEqual(
            store.draft(for: docxSid).attachments.first?.status,
            .failed(AIClient.anthropicProxyFilesUnsupportedReason)
        )
        XCTAssertEqual(toasts.last, AIClient.anthropicProxyFilesUnsupportedReason)
    }
}

extension ProviderSelectionTests {
    @MainActor
    func testAutomaticQuotasAreOptInOrderedAndManualSelectionLocksOnRelaunch() throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        XCTAssertFalse(settings.autoUseOtherQuotas)
        XCTAssertEqual(settings.chatQuotaOrder, [.rankaiFree])
        XCTAssertTrue(settings.selectSavedChannel(.apiKey))
        settings.setAutoUseOtherQuotas(true)
        XCTAssertEqual(settings.authMode, .rankaiFree)
        XCTAssertEqual(settings.chatQuotaOrder, [.rankaiFree, .deepseekAccount, .apiKey])
        let routes = settings.quotaRoutes()
        XCTAssertEqual(routes[1].context.apiProtocol, .anthropic)
        XCTAssertTrue(routes[1].context.useAccount)
        XCTAssertEqual(routes[2].context.baseURL, "https://custom.test.invalid/v1")
        XCTAssertFalse(routes[2].context.useAccount)
        XCTAssertNotEqual(routes[1].context.scope, routes[2].context.scope)
        let reopened = fixture.open()
        XCTAssertTrue(reopened.autoUseOtherQuotas)
        XCTAssertEqual(reopened.chatQuotaOrder, [.rankaiFree, .deepseekAccount, .apiKey])
        XCTAssertTrue(settings.selectSavedChannel(.deepseekAccount))
        XCTAssertFalse(routes[1].current(settings))
        XCTAssertFalse(settings.autoUseOtherQuotas)
        XCTAssertTrue(settings.hasPersonalRankAIKey)
        settings.signOutDeepSeekAccount()
        XCTAssertTrue(settings.chatQuotaOrder.isEmpty)
        XCTAssertTrue(fixture.open().chatQuotaOrder.isEmpty)
    }

    @MainActor
    func testRuleExtractionConsentIsIndependentAndBoundToTheSelectedRoute() throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        XCTAssertFalse(settings.automaticRuleExtraction)
        settings.setAutomaticImageDescriptions(true)
        XCTAssertFalse(settings.automaticRuleExtraction)
        settings.setAutomaticRuleExtraction(true)
        XCTAssertTrue(fixture.open().automaticRuleExtraction)
        settings.setAutomaticImageDescriptions(false)
        XCTAssertTrue(settings.automaticRuleExtraction)
        XCTAssertTrue(settings.selectSavedChannel(.apiKey))
        XCTAssertFalse(settings.automaticRuleExtraction)
        XCTAssertTrue(settings.selectSavedChannel(.rankaiFree))
        XCTAssertFalse(fixture.open().automaticRuleExtraction)
    }

    @MainActor
    func testImageDescriptionPermissionIsScopedAndRevokedOnProviderChange() throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        XCTAssertFalse(settings.automaticImageDescriptions)
        settings.setAutomaticImageDescriptions(true)
        XCTAssertTrue(fixture.open().automaticImageDescriptions)
        XCTAssertTrue(settings.selectSavedChannel(.apiKey))
        XCTAssertFalse(settings.automaticImageDescriptions)
        XCTAssertTrue(settings.selectSavedChannel(.rankaiFree))
        XCTAssertFalse(settings.automaticImageDescriptions)
        XCTAssertFalse(fixture.open().automaticImageDescriptions)
    }

    @MainActor
    func testEditingBackupDoesNotRevokeCurrentConsentOrReuseAnOldRoute() throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        settings.setAutoUseOtherQuotas(true)
        settings.setAutomaticImageDescriptions(true)
        let oldBackup = try XCTUnwrap(settings.quotaRoutes().last)
        try settings.installAPIKey(UUID().uuidString, api: .gemini,
                                   baseURL: "https://test.invalid/v1beta", model: "fixture")
        XCTAssertEqual(settings.authMode, .rankaiFree)
        XCTAssertTrue(settings.automaticImageDescriptions)
        XCTAssertFalse(oldBackup.current(settings))
        settings.signOutDeepSeekAccount()
        XCTAssertTrue(fixture.open().automaticImageDescriptions)
        XCTAssertEqual(settings.quotaOrderLabel, "RankChord → API")
        settings.clearRankChordAuthLocal()
        XCTAssertEqual(settings.authMode, .apiKey)
        XCTAssertFalse(settings.quotaOrderLabel.contains("→"))
        XCTAssertFalse(settings.automaticImageDescriptions)
    }

    @MainActor
    func testAccountIdentityAndRoleSummaryPermissionFollowTheSelectedAccount() throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        let firstOwner = settings.imageMemoryOwner
        settings.autoCompactEnabled = false
        let source = ChatSession()
        XCTAssertTrue(settings.shouldAutoCompact(source, character: true))
        XCTAssertFalse(settings.shouldAutoCompact(source))
        XCTAssertTrue(settings.signInDeepSeekAccount(token: UUID().uuidString,
            label: " Mira ", email: " mira@example.invalid "))
        XCTAssertNotEqual(settings.imageMemoryOwner, firstOwner)
        XCTAssertEqual(NuwaAccountIdentity(settings).title, "Mira")
        XCTAssertEqual(NuwaAccountIdentity(settings).subtitle, "mira@example.invalid")
        XCTAssertEqual(NuwaAccountIdentity(fixture.open()), NuwaAccountIdentity(settings))
        XCTAssertFalse(settings.shouldAutoCompact(source, character: true))
        settings.allowExternalCompaction = true
        XCTAssertTrue(settings.shouldAutoCompact(source, character: true))
        XCTAssertTrue(settings.signInDeepSeekAccount(token: UUID().uuidString,
            label: "mira@example.invalid", email: "mira@example.invalid"))
        XCTAssertEqual(NuwaAccountIdentity(settings).title, "DeepSeek")
        XCTAssertFalse(settings.shouldAutoCompact(source, character: true))
        XCTAssertTrue(settings.selectSavedChannel(.rankaiFree))
        XCTAssertEqual(settings.imageMemoryOwner, firstOwner)
    }

    @MainActor
    func testSwipingAnInactiveBalanceNeverChangesTheChatProvider() async throws {
        let fixture = Fixture()
        let settings = try fixture.configureAll()
        let account = settings.authMode
        let generation = settings.providerGeneration
        let owner = settings.imageMemoryOwner
        let previous = settings.accountBalance
        _ = await settings.balanceForCard(.deepseekAccount)
        _ = await settings.balanceForCard(.apiKey)
        XCTAssertEqual(settings.authMode, account)
        XCTAssertEqual(settings.providerGeneration, generation)
        XCTAssertEqual(settings.imageMemoryOwner, owner)
        XCTAssertEqual(settings.accountBalance?.formatted, previous?.formatted)
        XCTAssertEqual(settings.chatQuotaOrder, [.rankaiFree])
        let requested = fixture.balances.withLock { $0 }
        XCTAssertTrue(requested.contains(AIClient.deepSeekOrigin))
        XCTAssertTrue(requested.contains(settings.apiBaseUrl))
    }

    @MainActor
    func testMissingManagedKeyWithOptedInBackupKeepsDraftLocalUntilSend() async throws {
        let fixture = Fixture()
        let settings = fixture.open()
        try fixture.installKey(settings)
        let user = fixture.user
        let signIn = RankChordAuthOutcome(
            accessToken: UUID().uuidString, refreshToken: UUID().uuidString,
            expiresIn: 3600, sessionId: UUID().uuidString, isNewUser: false,
            user: RankChordAccountUser(id: user, username: user, nickname: user, primaryEmail: "")
        )
        try settings.applyRankChordAuth(signIn, activate: true, expected: settings.rankChordGeneration)
        XCTAssertFalse(settings.hasActiveCredential)
        XCTAssertFalse(settings.hasChatCredential)
        settings.setAutoUseOtherQuotas(true)
        XCTAssertTrue(settings.hasChatCredential)
        XCTAssertEqual(settings.chatQuotaOrder, [.rankaiFree, .apiKey])
        let store = DraftStore { _, _, _ in
            XCTFail("An attachment must not be uploaded until a usable route is selected")
            return "unexpected"
        }
        let session = UUID()
        let fileTask = try XCTUnwrap(store.addFile(
            data: Data("test".utf8), fileName: "note.txt", isImage: false,
            for: session, settings: settings, onToast: { _ in }
        ))
        let queued = await fileTask.value
        XCTAssertTrue(queued)
        let file = try XCTUnwrap(store.draft(for: session).attachments.first)
        let local = try XCTUnwrap(AttachmentStore.localURL(for: file.file))
        defer { try? FileManager.default.removeItem(at: local) }
        XCTAssertEqual(file.status, .done)
        XCTAssertNil(file.file.serverId)
        var failed = file
        failed.status = .failed("retry")
        store.drafts[session.uuidString] = DraftEntry(text: "", attachments: [failed])
        XCTAssertNil(store.retryAttachment(fileId: file.id, for: session, settings: settings, onToast: { _ in }))
        XCTAssertTrue(store.canSend(for: session, isBusy: false))
    }

    func testQuotaCannotAdvanceAfterAnyServerEventOrAmbiguousFailure() {
        let rejected = AIClientError.httpError(402, "quota")
        let rejectedBeforeStream = ChatQuotaAttempt()
        XCTAssertTrue(rejectedBeforeStream.canAdvance(rejected, hasNext: true))
        XCTAssertTrue(rejectedBeforeStream.canAdvance(AIClientError.httpError(429, "slow down"), hasNext: true))
        XCTAssertFalse(rejectedBeforeStream.canAdvance(rejected, hasNext: false))
        XCTAssertFalse(rejectedBeforeStream.canAdvance(AIClientError.httpError(413, "limit"), hasNext: true))
        XCTAssertFalse(rejectedBeforeStream.canAdvance(AIClientError.streamError("quota"), hasNext: true))
        XCTAssertFalse(rejectedBeforeStream.canAdvance(URLError(.timedOut), hasNext: true))
        XCTAssertFalse(rejectedBeforeStream.canAdvance(URLError(.networkConnectionLost), hasNext: true))
        XCTAssertFalse(rejectedBeforeStream.canAdvance(CancellationError(), hasNext: true))
        XCTAssertTrue(ChatQuotaAttempt.definitelyUnsent(.dnsLookupFailed))
        XCTAssertFalse(ChatQuotaAttempt.definitelyUnsent(.networkConnectionLost))
        let events: [AIStreamEvent] = [
            .thinkingDelta(index: 0, thinking: "hidden"), .textDelta(index: 0, text: "partial"), .signatureDelta(index: 0, signature: "signature"),
            .usage(inputTokens: 1, outputTokens: nil, cachedInputTokens: nil), .prependToolBlocks([]), .blockStop(index: 0)
        ]
        for event in events {
            var attempt = ChatQuotaAttempt()
            attempt.observe(.historyAttachmentsOmitted(1))
            XCTAssertTrue(attempt.canAdvance(rejected, hasNext: true))
            attempt.observe(event)
            XCTAssertFalse(attempt.canAdvance(rejected, hasNext: true))
        }
        var director = ChatQuotaAttempt()
        director.finishStage()
        XCTAssertFalse(director.canAdvance(rejected, hasNext: true))
    }
}
