import Foundation
import UIKit

struct RankChordApiError: LocalizedError {
    let status: Int
    let code: String
    let message: String

    var errorDescription: String? { message }
}

struct RankChordOtpSentInfo {
    let sent: Bool
    let expiresIn: Int
    let cooldownSeconds: Int
}

struct RankChordMfaChallenge {
    let mfaToken: String
    let methods: [String]
    let maskedEmail: String
}

struct RankChordAuthOutcome {
    let accessToken: String
    let refreshToken: String
    let expiresIn: Int
    let sessionId: String?
    let isNewUser: Bool
    let user: RankChordAccountUser
}

enum RankChordPasswordLoginOutcome {
    case authenticated(RankChordAuthOutcome)
    case mfaRequired(RankChordMfaChallenge)
}

enum RankChordAccountService {
    static let rankAIOrigin = "https://api.rankai.rankchord.com"
    private static let checkinPrefix = "rankai_checkin_"

    @TaskLocal static var testTransport: (@Sendable (URLRequest) async throws -> (Int, Data))?

    static func rawRequest(
        urlString: String,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 20
    ) async throws -> (Int, Data) {
        guard let url = URL(string: urlString) else {
            throw RankChordApiError(status: 0, code: "invalid_url", message: "无效的服务地址")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = body
        try Task.checkCancellation()
        if let testTransport { return try await testTransport(req) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw RankChordApiError(status: 0, code: "network_error", message: "网络异常，请检查你的网络状况")
        }
        return (http.statusCode, data)
    }

    static func parseApiError(status: Int, data: Data) -> RankChordApiError {
        var code = "http_\(status)"
        var message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "HTTP \(status)"
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            if let c = err["code"] as? String, !c.isEmpty { code = c }
            if let m = err["message"] as? String, !m.isEmpty { message = m }
        }
        if message.isEmpty { message = "请求失败（HTTP \(status)）" }
        return RankChordApiError(status: status, code: code, message: message)
    }

    static func decodeAuthPayload(_ data: Data) throws -> RankChordAuthOutcome {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty,
              let refresh = obj["refresh_token"] as? String, !refresh.isEmpty,
              let userObj = obj["user"]
        else {
            throw RankChordApiError(status: 500, code: "invalid_response", message: "登录响应数据格式异常")
        }
        let userData = try JSONSerialization.data(withJSONObject: userObj)
        let user = try JSONDecoder().decode(RankChordAccountUser.self, from: userData)
        return RankChordAuthOutcome(
            accessToken: access,
            refreshToken: refresh,
            expiresIn: (obj["expires_in"] as? Int) ?? 900,
            sessionId: obj["session_id"] as? String,
            isNewUser: (obj["is_new_user"] as? Bool) ?? false,
            user: user
        )
    }

    private static func deviceName() async -> String {
        await MainActor.run {
            let model = UIDevice.current.model.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? (model.isEmpty ? "iPhone" : model) : name
        }
    }

    // MARK: - Auth APIs

    static func sendEmailOtp(email: String) async throws -> RankChordOtpSentInfo {
        let body = try JSONSerialization.data(withJSONObject: [
            "email": email.trimmingCharacters(in: .whitespacesAndNewlines),
            "purpose": "login",
        ])
        let (status, data) = try await rawRequest(
            urlString: "\(SettingsStore.rankChordAccountOrigin)/api/v1/auth/email/send-code",
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: body
        )
        guard (200...299).contains(status) else { throw parseApiError(status: status, data: data) }
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return RankChordOtpSentInfo(
            sent: (obj["sent"] as? Bool) ?? true,
            expiresIn: (obj["expires_in"] as? Int) ?? 300,
            cooldownSeconds: (obj["cooldown_seconds"] as? Int) ?? 60
        )
    }

    @MainActor
    static func verifyEmailOtp(
        email: String,
        code: String,
        settings: SettingsStore,
        activate: Bool = true
    ) async throws -> RankChordAuthOutcome {
        let expected = settings.rankChordGeneration
        let provider = settings.providerGeneration
        let devName = await deviceName()
        let body = try JSONSerialization.data(withJSONObject: [
            "email": email.trimmingCharacters(in: .whitespacesAndNewlines),
            "code": code.trimmingCharacters(in: .whitespacesAndNewlines),
            "client_id": SettingsStore.rankChordClientId,
            "device_name": devName,
            "platform": "ios",
        ])
        guard !Task.isCancelled, settings.rankChordGeneration == expected,
              settings.providerGeneration == provider else { throw CancellationError() }
        let (status, data) = try await rawRequest(
            urlString: "\(SettingsStore.rankChordAccountOrigin)/api/v1/auth/email/verify",
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: body
        )
        guard !Task.isCancelled, settings.rankChordGeneration == expected,
              settings.providerGeneration == provider else { throw CancellationError() }
        guard (200...299).contains(status) else { throw parseApiError(status: status, data: data) }
        let outcome = try decodeAuthPayload(data)
        try settings.applyRankChordAuth(outcome, activate: activate, expected: expected)
        return outcome
    }

    @MainActor
    static func loginWithPassword(
        identifier: String,
        password: String,
        settings: SettingsStore,
        activate: Bool = true
    ) async throws -> RankChordPasswordLoginOutcome {
        let expected = settings.rankChordGeneration
        let provider = settings.providerGeneration
        let devName = await deviceName()
        let body = try JSONSerialization.data(withJSONObject: [
            "identifier": identifier.trimmingCharacters(in: .whitespacesAndNewlines),
            "password": password,
            "client_id": SettingsStore.rankChordClientId,
            "device_name": devName,
            "platform": "ios",
        ])
        guard !Task.isCancelled, settings.rankChordGeneration == expected,
              settings.providerGeneration == provider else { throw CancellationError() }
        let (status, data) = try await rawRequest(
            urlString: "\(SettingsStore.rankChordAccountOrigin)/api/v1/auth/password/login",
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: body
        )
        guard !Task.isCancelled, settings.rankChordGeneration == expected,
              settings.providerGeneration == provider else { throw CancellationError() }
        guard (200...299).contains(status) else { throw parseApiError(status: status, data: data) }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["mfa_required"] as? Bool) == true {
            let methods = (obj["methods"] as? [String])?.filter { $0 == "totp" || $0 == "email" } ?? ["totp"]
            return .mfaRequired(RankChordMfaChallenge(
                mfaToken: (obj["mfa_token"] as? String) ?? "",
                methods: methods.isEmpty ? ["totp"] : methods,
                maskedEmail: (obj["masked_email"] as? String) ?? ""
            ))
        }
        let outcome = try decodeAuthPayload(data)
        try settings.applyRankChordAuth(outcome, activate: activate, expected: expected)
        return .authenticated(outcome)
    }

    static func sendMfaEmailCode(mfaToken: String) async throws -> Int {
        let body = try JSONSerialization.data(withJSONObject: ["mfa_token": mfaToken])
        let (status, data) = try await rawRequest(
            urlString: "\(SettingsStore.rankChordAccountOrigin)/api/v1/auth/mfa/send-email-code",
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: body
        )
        guard (200...299).contains(status) else { throw parseApiError(status: status, data: data) }
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (obj["cooldown_seconds"] as? Int) ?? 60
    }

    @MainActor
    static func verifyMfa(
        mfaToken: String,
        method: String,
        code: String,
        settings: SettingsStore,
        activate: Bool = true
    ) async throws -> RankChordAuthOutcome {
        let expected = settings.rankChordGeneration
        let provider = settings.providerGeneration
        let body = try JSONSerialization.data(withJSONObject: [
            "mfa_token": mfaToken,
            "method": method,
            "code": code.trimmingCharacters(in: .whitespacesAndNewlines),
        ])
        guard !Task.isCancelled, settings.rankChordGeneration == expected,
              settings.providerGeneration == provider else { throw CancellationError() }
        let (status, data) = try await rawRequest(
            urlString: "\(SettingsStore.rankChordAccountOrigin)/api/v1/auth/mfa/verify",
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: body
        )
        guard !Task.isCancelled, settings.rankChordGeneration == expected,
              settings.providerGeneration == provider else { throw CancellationError() }
        guard (200...299).contains(status) else { throw parseApiError(status: status, data: data) }
        let outcome = try decodeAuthPayload(data)
        try settings.applyRankChordAuth(outcome, activate: activate, expected: expected)
        return outcome
    }

    // MARK: - Authenticated Account APIs

    @MainActor
    private static func authenticatedRequest(
        path: String,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        settings: SettingsStore
    ) async throws -> Data {
        let expected = settings.rankChordGeneration
        guard var token = await settings.refreshCoordinator.refresh(settings: settings, force: false, expected: expected) else {
            throw RankChordApiError(status: 401, code: "unauthorized", message: "请重新登录 RankChord 账号")
        }
        try settings.requireAccount(expected)
        let urlString = "\(SettingsStore.rankChordAccountOrigin)\(path)"
        var merged = headers
        merged["Authorization"] = "Bearer \(token)"
        var (status, data) = try await rawRequest(urlString: urlString, method: method, headers: merged, body: body)
        try settings.requireAccount(expected)
        if status == 401 {
            guard let refreshed = await settings.refreshCoordinator.refresh(settings: settings, force: true, expected: expected) else {
                throw RankChordApiError(status: 401, code: "invalid_refresh_token", message: "登录态已过期，请重新登录")
            }
            try settings.requireAccount(expected)
            token = refreshed
            merged["Authorization"] = "Bearer \(token)"
            (status, data) = try await rawRequest(urlString: urlString, method: method, headers: merged, body: body)
        }
        try settings.requireAccount(expected)
        // A second 401 from the account service rejects even the refreshed
        // session. A wallet or model provider rejection has a different scope.
        if status == 401 { settings.clearRankChordAuthLocal() }
        guard (200...299).contains(status) else {
            throw parseApiError(status: status, data: data)
        }
        return data
    }

    private static func decodeAccountUser(from data: Data) throws -> RankChordAccountUser {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let nested = obj["user"] {
            let nestedData = try JSONSerialization.data(withJSONObject: nested)
            return try JSONDecoder().decode(RankChordAccountUser.self, from: nestedData)
        }
        return try JSONDecoder().decode(RankChordAccountUser.self, from: data)
    }

    @discardableResult
    @MainActor
    static func fetchMe(settings: SettingsStore) async throws -> RankChordAccountUser {
        let expected = settings.rankChordGeneration
        let data = try await authenticatedRequest(path: "/api/v1/account/me", settings: settings)
        let user = try decodeAccountUser(from: data)
        try settings.updateRankChordUser(user, expected: expected)
        return user
    }

    @discardableResult
    @MainActor
    static func updateProfile(settings: SettingsStore, nickname: String) async throws -> RankChordAccountUser {
        let expected = settings.rankChordGeneration
        let body = try JSONSerialization.data(withJSONObject: [
            "nickname": nickname.trimmingCharacters(in: .whitespacesAndNewlines),
        ])
        let data = try await authenticatedRequest(
            path: "/api/v1/account/profile",
            method: "PATCH",
            headers: ["Content-Type": "application/json"],
            body: body,
            settings: settings
        )
        let user = try decodeAccountUser(from: data)
        try settings.updateRankChordUser(user, expected: expected)
        return user
    }

    @discardableResult
    @MainActor
    static func uploadAvatar(settings: SettingsStore, image: UIImage) async throws -> RankChordAccountUser {
        let expected = settings.rankChordGeneration
        let prepared: Data? = await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                prepareAvatarJPEG(image)
            }
        }.value
        guard let imageData = prepared, imageData.count <= 2 * 1024 * 1024 else {
            throw RankChordApiError(status: 413, code: "avatar_too_large", message: "头像图片不能超过 2 MB")
        }
        try settings.requireAccount(expected)
        let data = try await authenticatedRequest(
            path: "/api/v1/account/avatar",
            method: "POST",
            headers: ["Content-Type": "image/jpeg"],
            body: imageData,
            settings: settings
        )
        let user = try decodeAccountUser(from: data)
        try settings.updateRankChordUser(user, expected: expected)
        return user
    }

    private static func prepareAvatarJPEG(_ image: UIImage) -> Data? {
        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let side = min(512, min(pixelW, pixelH))
        let targetSize = CGSize(width: max(1, floor(side)), height: max(1, floor(side)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            let scale = max(targetSize.width / max(1, pixelW), targetSize.height / max(1, pixelH))
            let drawW = pixelW * scale
            let drawH = pixelH * scale
            let rect = CGRect(
                x: (targetSize.width - drawW) / 2,
                y: (targetSize.height - drawH) / 2,
                width: drawW,
                height: drawH
            )
            image.draw(in: rect)
        }
        return rendered.jpegData(compressionQuality: 0.85)
    }

    // MARK: - RankAI Managed Key Exchange & Daily Check-in

    @discardableResult
    @MainActor
    static func exchangeManagedRankAIKey(settings: SettingsStore, force: Bool = false) async -> Bool {
        await settings.refreshCoordinator.exchange(settings: settings, force: force)
    }

    @MainActor
    static func performKeyExchange(settings: SettingsStore, expected: UUID) async -> Bool {
        guard var token = await settings.refreshCoordinator.refresh(settings: settings, force: false, expected: expected) else {
            return false
        }
        let devName = await deviceName()
        guard settings.rankChordGeneration == expected, !Task.isCancelled else { return false }
        let deviceId = settings.rcDeviceId
        guard let body = try? JSONSerialization.data(withJSONObject: [
            "app_name": "Nuwa",
            "client_id": SettingsStore.rankChordClientId,
            "device_id": deviceId,
            "device_model": devName,
            "platform": "ios",
        ]) else { return false }

        do {
            var (status, data) = try await rawRequest(
                urlString: "\(rankAIOrigin)/v1/app/auth/exchange",
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Authorization": "Bearer \(token)",
                ],
                body: body
            )
            if status == 401,
               let refreshed = await settings.refreshCoordinator.refresh(settings: settings, force: true, expected: expected) {
                try settings.requireAccount(expected)
                token = refreshed
                (status, data) = try await rawRequest(
                    urlString: "\(rankAIOrigin)/v1/app/auth/exchange",
                    method: "POST",
                    headers: [
                        "Content-Type": "application/json",
                        "Authorization": "Bearer \(token)",
                    ],
                    body: body
                )
            }
            if status == 404 || status == 405 || status == 501 {
                return false
            }
            guard (200...299).contains(status),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let apiKey = obj["api_key"] as? String,
                  !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                return false
            }
            let keyId = obj["key_id"] as? String
            let mode = obj["app_daily_quota_mode"] as? String
            try settings.setRankChordRankAIKey(apiKey: apiKey, keyId: keyId, dailyQuotaMode: mode, expected: expected)
            return true
        } catch {
            return false
        }
    }

    private static let beijingDateLock = NSLock()
    private static let beijingDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    static func beijingDateString(for date: Date = Date()) -> String {
        beijingDateLock.lock()
        defer { beijingDateLock.unlock() }
        return beijingDateFormatter.string(from: date)
    }

    /// 每日首次打开签到（POST /v1/user/checkin）。仅在服务端开启 daily_random 且实际获赠时返回 toast 文案，限时免费期完全静默隐藏。
    @MainActor
    static func runDailyCheckin(settings: SettingsStore, force: Bool = false) async -> String? {
        let expected = settings.rankChordGeneration
        let snapshot = (
            hasPersonal: settings.hasPersonalRankAIKey,
            userId: settings.rcUser?.id ?? "",
            apiKey: settings.rcRankaiApiKey,
            locale: settings.locale
        )
        guard snapshot.hasPersonal, !snapshot.userId.isEmpty, !snapshot.apiKey.isEmpty else {
            return nil
        }
        let cstDate = beijingDateString()
        let cacheKey = "\(checkinPrefix)\(snapshot.userId)"
        if !force, UserDefaults.standard.string(forKey: cacheKey) == cstDate {
            return nil
        }
        guard settings.refreshCoordinator.beginCheckin(expected) else { return nil }
        defer { settings.refreshCoordinator.endCheckin(expected) }

        guard let body = try? JSONSerialization.data(withJSONObject: ["channel": "app"]) else { return nil }
        guard let (status, data) = try? await rawRequest(
            urlString: "\(rankAIOrigin)/v1/user/checkin",
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Authorization": "Bearer \(snapshot.apiKey)",
            ],
            body: body
        ), (200...299).contains(status),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        let mode = (obj["mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unlimited"
        guard settings.rankChordGeneration == expected, snapshot.apiKey == settings.rcRankaiApiKey, !Task.isCancelled else { return nil }
        settings.updateRankChordDailyQuotaMode(mode)

        let granted = (obj["granted"] as? Bool) ?? false
        let alreadyClaimed = (obj["already_claimed"] as? Bool) ?? (obj["already_checked_in"] as? Bool) ?? false
        if granted || alreadyClaimed {
            UserDefaults.standard.set(cstDate, forKey: cacheKey)
        }

        guard SettingsStore.isDailyGrantMode(mode), granted else {
            return nil
        }

        let numeric: Double?
        if let s = obj["granted_credits"] as? String {
            numeric = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if let d = obj["granted_credits"] as? Double {
            numeric = d
        } else if let n = obj["granted_credits"] as? NSNumber {
            numeric = n.doubleValue
        } else {
            numeric = nil
        }
        if settings.isUsingRankAIFree { await settings.refreshBalance(force: true) }
        guard settings.rankChordGeneration == expected, let amountVal = numeric, amountVal > 0 else { return nil }
        let formattedAmount: String
        if amountVal < 0.01 {
            var s = String(format: "%.4f", amountVal)
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            formattedAmount = s
        } else {
            formattedAmount = String(format: "%.2f", amountVal)
        }
        return L10n.t("rankaiCheckinGrantedToast", locale: snapshot.locale)
            .replacingOccurrences(of: "{amount}", with: formattedAmount)
    }

    /// 登录后 / 冷启动 / 切回前台时的后台静默同步
    @MainActor
    static func syncOnActive(
        settings: SettingsStore,
        onGiftToast: (@MainActor (String) -> Void)? = nil
    ) async {
        let expected = settings.rankChordGeneration
        guard settings.isRankChordSignedIn else { return }
        if !settings.hasPersonalRankAIKey {
            await exchangeManagedRankAIKey(settings: settings, force: false)
        }
        guard settings.rankChordGeneration == expected, !Task.isCancelled else { return }
        if settings.hasPersonalRankAIKey, let toast = await runDailyCheckin(settings: settings),
           settings.rankChordGeneration == expected { onGiftToast?(toast) }
        guard settings.rankChordGeneration == expected, !Task.isCancelled else { return }
        if settings.refreshCoordinator.shouldSyncProfile() { _ = try? await fetchMe(settings: settings) }
    }

    @MainActor
    static func postLoginBootstrap(
        settings: SettingsStore, expected: UUID,
        onGiftToast: (@MainActor (String) -> Void)? = nil
    ) async {
        guard settings.rankChordGeneration == expected else { return }
        await exchangeManagedRankAIKey(settings: settings, force: true)
        guard settings.rankChordGeneration == expected, settings.hasPersonalRankAIKey else { return }
        if let toast = await runDailyCheckin(settings: settings), settings.rankChordGeneration == expected {
            onGiftToast?(toast)
        }
        guard settings.rankChordGeneration == expected else { return }
        if settings.isUsingRankAIFree { await settings.refreshBalance(force: true) }
    }

    @MainActor
    static func logout(settings: SettingsStore, allDevices: Bool = false) {
        let snapshot = settings.rankChord
        settings.clearRankChordAuthLocal()
        Task { await revoke(snapshot, allDevices: allDevices) }
    }

    private static func revoke(_ snapshot: RankChordSession, allDevices: Bool) async {
        if !snapshot.managedKey.isEmpty {
            _ = try? await rawRequest(
                urlString: "\(rankAIOrigin)/v1/app/auth/revoke",
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Authorization": "Bearer \(snapshot.managedKey)",
                ],
                body: Data("{}".utf8)
            )
        }

        if !snapshot.refresh.isEmpty {
            var headers = ["Content-Type": "application/json"]
            if !snapshot.access.isEmpty {
                headers["Authorization"] = "Bearer \(snapshot.access)"
            }
            if let body = try? JSONSerialization.data(withJSONObject: [
                "refresh_token": snapshot.refresh,
                "all_devices": allDevices,
            ]) {
                _ = try? await rawRequest(
                    urlString: "\(SettingsStore.rankChordAccountOrigin)/api/v1/auth/logout",
                    method: "POST",
                    headers: headers,
                    body: body
                )
            }
        }
    }
}
