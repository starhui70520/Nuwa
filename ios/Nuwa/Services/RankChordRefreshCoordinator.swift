import Foundation

/// Owned by exactly one SettingsStore. A new login invalidates all pending work,
/// including retries and per-account throttles. Never join another account's task.
@MainActor
final class RankChordRefreshCoordinator {
    private var refreshTask: Task<String?, Never>?
    private var exchangeTask: Task<Bool, Never>?
    private var lastExchangeAttemptAt: Date?
    private var lastProfileSyncAt: Date?
    private var checkinGeneration: UUID?

    func invalidate() {
        refreshTask?.cancel()
        exchangeTask?.cancel()
        refreshTask = nil
        exchangeTask = nil
        lastExchangeAttemptAt = nil
        lastProfileSyncAt = nil
        checkinGeneration = nil
    }

    func refresh(settings: SettingsStore, force: Bool, expected: UUID) async -> String? {
        guard settings.rankChordGeneration == expected, settings.isRankChordSignedIn, !Task.isCancelled else { return nil }
        let snapshot = settings.rankChord
        if !force, !snapshot.access.isEmpty, snapshot.expiresAt - Date().timeIntervalSince1970 > 60 {
            return snapshot.access
        }
        guard !snapshot.refresh.isEmpty else {
            if force || (snapshot.expiresAt > 0 && snapshot.expiresAt <= Date().timeIntervalSince1970) {
                settings.clearRankChordAuthLocal()
            }
            return nil
        }
        let task: Task<String?, Never>
        if let existing = refreshTask {
            task = existing
        } else {
            task = Task { @MainActor in
                defer { if settings.rankChordGeneration == expected { self.refreshTask = nil } }
                do {
                    try settings.requireAccount(expected)
                    let (status, data) = try await RankChordAccountService.rawRequest(
                        urlString: "\(SettingsStore.rankChordAccountOrigin)/api/v1/auth/refresh",
                        method: "POST",
                        headers: ["Content-Type": "application/json"],
                        body: try JSONSerialization.data(withJSONObject: ["refresh_token": snapshot.refresh])
                    )
                    try settings.requireAccount(expected)
                    guard settings.rcRefreshToken == snapshot.refresh else { return nil }
                    if status == 401 {
                        settings.clearRankChordAuthLocal()
                        return nil
                    }
                    guard (200...299).contains(status) else { return nil }
                    let result = try RankChordAccountService.decodeAuthPayload(data)
                    try settings.updateRankChordTokens(result, expected: expected, refreshToken: snapshot.refresh)
                    return result.accessToken
                } catch {
                    return nil
                }
            }
            refreshTask = task
        }
        let access = await task.value
        guard settings.rankChordGeneration == expected, !Task.isCancelled else { return nil }
        return access
    }

    func exchange(settings: SettingsStore, force: Bool) async -> Bool {
        guard settings.isRankChordSignedIn, !Task.isCancelled else { return false }
        let expected = settings.rankChordGeneration
        let task: Task<Bool, Never>
        if let existing = exchangeTask {
            task = existing
        } else {
            if !force, let last = lastExchangeAttemptAt, Date().timeIntervalSince(last) < 60 {
                return settings.hasPersonalRankAIKey
            }
            lastExchangeAttemptAt = Date()
            task = Task { @MainActor in
                defer { if settings.rankChordGeneration == expected { self.exchangeTask = nil } }
                return await RankChordAccountService.performKeyExchange(settings: settings, expected: expected)
            }
            exchangeTask = task
        }
        let result = await task.value
        return settings.rankChordGeneration == expected && !Task.isCancelled && result
    }

    func shouldSyncProfile() -> Bool {
        if let last = lastProfileSyncAt, Date().timeIntervalSince(last) < 300 { return false }
        lastProfileSyncAt = Date()
        return true
    }

    func beginCheckin(_ generation: UUID) -> Bool {
        guard checkinGeneration == nil else { return false }
        checkinGeneration = generation
        return true
    }

    func endCheckin(_ generation: UUID) {
        if checkinGeneration == generation { checkinGeneration = nil }
    }
}
