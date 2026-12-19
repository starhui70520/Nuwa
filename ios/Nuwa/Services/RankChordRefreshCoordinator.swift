import Foundation

/// 模块职责：协调单一 `SettingsStore` 实例下的 RankChord Access Token 单飞刷新（Single-Flight Refresh）、托管 RankAI 密钥交换节流、资料同步节流与每日签到并发互斥。
/// 调用链与依赖：由 `SettingsStore` 独占持有，供 `RankChordAccountService` 在鉴权请求、前后台激活与登录切换时调用。
/// 核心约束：
/// 1. 主线程隔离（`@MainActor`）：所有在途 `Task` 句柄与节流时间戳均在主 actor 上读写，无需额外锁。
/// 2. 严禁跨账号复用任务：账号登出或新登录触发 `invalidate()` 立即取消在途刷新与密钥交换任务并清空节流器，且所有异步返回点均核对 `rankChordGeneration == expected`。
@MainActor
final class RankChordRefreshCoordinator {
    private var refreshTask: Task<String?, Never>?
    private var exchangeTask: Task<Bool, Never>?
    private var lastExchangeAttemptAt: Date?
    private var lastProfileSyncAt: Date?
    private var checkinGeneration: UUID?

    /// 取消所有在途 Token 刷新与密钥交换任务，并重置当前账号的节流时间戳与签到互斥标记。
    func invalidate() {
        refreshTask?.cancel()
        exchangeTask?.cancel()
        refreshTask = nil
        exchangeTask = nil
        lastExchangeAttemptAt = nil
        lastProfileSyncAt = nil
        checkinGeneration = nil
    }

    /// 获取有效的 Access Token：未强制刷新且距过期 >60s 时直接复用缓存；否则单飞合并 `/api/v1/auth/refresh` 请求，若 Refresh Token 缺失或返回 401 则自动清理本地失效登录态。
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

    /// 单飞执行设备托管 RankAI 密钥交换（非强制模式下 60 秒内不重复发起失败重试）。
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

    /// 判断距离上次自动同步账号资料是否已满 300 秒冷却期，通过时立即更新时间戳。
    func shouldSyncProfile() -> Bool {
        if let last = lastProfileSyncAt, Date().timeIntervalSince(last) < 300 { return false }
        lastProfileSyncAt = Date()
        return true
    }

    /// 为指定账号代数获取每日签到防并发互斥锁；若已有签到请求在途则返回 `false`。
    func beginCheckin(_ generation: UUID) -> Bool {
        guard checkinGeneration == nil else { return false }
        checkinGeneration = generation
        return true
    }

    /// 释放匹配的账号代数签到互斥锁。
    func endCheckin(_ generation: UUID) {
        if checkinGeneration == generation { checkinGeneration = nil }
    }
}
