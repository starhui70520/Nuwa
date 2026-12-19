/// 模块职责：App Store 官方版本检查服务（`AppUpdateService`）与前后台周期性更新提示编排器（`AppUpdateMonitor`）。
/// 调用链与依赖：由 `NuwaApp` 生命周期驱动 `start()`、`handleForegroundActive()` 与 `handleBackground()`，内部通过 StoreKit `Storefront.current` 与 `StorefrontLookup` 构造符合审核规范的苹果官方 Lookup 请求。
/// 核心约束与不变量：后台每 30 分钟的静默轮询（`promptOnFound: false`）仅写入本地缓存而绝不中途打断用户正在进行的聊天，留待下次冷启动或前台恢复（节流 10 分钟）时展示；用户点击“稍后再说”对同一版本号静默免打扰 6 小时。

import Foundation
import SwiftUI
import StoreKit

/// App Store 版本检测对比结果模型。
struct AppUpdateResult: Codable, Equatable {
    let currentVersion: String
    let buildNumber: String
    let latestVersion: String
    let hasUpdate: Bool
    let releaseNotes: String
    let storeUrl: URL?
}

/// Periodic App Store update monitor matching Android `v0.1.27` (`a268bcd`) cadence:
/// - Cold start: immediately surfaces a cached pending update (unless snoozed) and silently checks once.
/// - Foreground resume: surfaces cached update; re-checks if >= 10 minutes elapsed.
/// - Foreground timer: checks silently every 30 minutes and caches for the next entry without interrupting chat.
/// - Dismissing ("稍后再说") snoozes that version for 6 hours.
@MainActor
final class AppUpdateMonitor: ObservableObject {
    @Published var pendingPrompt: AppUpdateResult?

    private enum Keys {
        static let lastAutoCheckAt = "nuwa.update.lastAutoCheckAt"
        static let cachedUpdate = "nuwa.update.cachedPending"
        static let dismissedVersion = "nuwa.update.dismissedVersion"
        static let dismissedAt = "nuwa.update.dismissedAt"
    }

    private let pollIntervalSeconds: TimeInterval = 30 * 60
    private let resumeThrottleSeconds: TimeInterval = 10 * 60
    private let dismissSnoozeSeconds: TimeInterval = 6 * 60 * 60

    private var isChecking = false
    private var pollTask: Task<Void, Never>?
    private var started = false

    /// 应用首次进入活动场景时启动更新监控：优先尝试展示未处于免打扰期且仍高于当前包版本的本地缓存更新，随后执行一次静默检查并开启后台轮询。
    func start() {
        guard !started else { return }
        started = true
        promptCachedIfNeeded()
        Task { await checkSilently(promptOnFound: true) }
        startPollLoop()
    }

    /// 应用从后台切回前台活跃态时触发：展示已缓存的新版本提示，若距上次自动检查已满 10 分钟则补发一次检查并重启轮询循环。
    func handleForegroundActive() {
        guard started else {
            start()
            return
        }
        promptCachedIfNeeded()
        let last = UserDefaults.standard.double(forKey: Keys.lastAutoCheckAt)
        if Date().timeIntervalSince1970 - last >= resumeThrottleSeconds {
            Task { await checkSilently(promptOnFound: true) }
        }
        startPollLoop()
    }

    /// 应用退入后台时立即取消定时轮询任务以节省电量与网络唤醒。
    func handleBackground() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// 关闭当前更新弹窗并将对应目标版本号记入 6 小时免打扰（Snooze）窗口。
    func dismissPrompt() {
        if let version = pendingPrompt?.latestVersion {
            markDismissed(version)
        }
        pendingPrompt = nil
    }

    private func startPollLoop() {
        pollTask?.cancel()
        let interval = pollIntervalSeconds
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(max(0, interval) * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.checkSilently(promptOnFound: false)
            }
        }
    }

    private func checkSilently(promptOnFound: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            let result = try await AppUpdateService.checkAppStoreUpdate()
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Keys.lastAutoCheckAt)
            if result.hasUpdate {
                writeCached(result)
                if promptOnFound && !isSnoozed(result.latestVersion) && pendingPrompt == nil {
                    pendingPrompt = result
                }
            } else {
                writeCached(nil)
            }
        } catch {
            // Silent check swallows transient network errors.
        }
    }

    private func promptCachedIfNeeded() {
        guard let cached = readCached(), !isSnoozed(cached.latestVersion) else { return }
        let current = AppUpdateService.currentVersion
        guard AppUpdateService.compareVersions(cached.latestVersion, current) > 0 else {
            writeCached(nil)
            return
        }
        if pendingPrompt == nil {
            pendingPrompt = AppUpdateResult(
                currentVersion: current,
                buildNumber: AppUpdateService.buildNumber,
                latestVersion: cached.latestVersion,
                hasUpdate: true,
                releaseNotes: cached.releaseNotes,
                storeUrl: cached.storeUrl
            )
        }
    }

    private func readCached() -> AppUpdateResult? {
        guard let data = UserDefaults.standard.data(forKey: Keys.cachedUpdate) else { return nil }
        return try? JSONDecoder().decode(AppUpdateResult.self, from: data)
    }

    private func writeCached(_ value: AppUpdateResult?) {
        if let value, value.hasUpdate, let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: Keys.cachedUpdate)
        } else {
            UserDefaults.standard.removeObject(forKey: Keys.cachedUpdate)
        }
    }

    private func isSnoozed(_ version: String) -> Bool {
        let dismissed = UserDefaults.standard.string(forKey: Keys.dismissedVersion)
        let at = UserDefaults.standard.double(forKey: Keys.dismissedAt)
        guard dismissed == version, at > 0 else { return false }
        return Date().timeIntervalSince1970 - at < dismissSnoozeSeconds
    }

    private func markDismissed(_ version: String) {
        UserDefaults.standard.set(version, forKey: Keys.dismissedVersion)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Keys.dismissedAt)
    }
}

/// 封装当前包版本信息读取、苹果官方 App Store Lookup 查询与语义化版本号比较的无状态服务。
enum AppUpdateService {
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.31"
    }

    static var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "com.rankchord.nuwa"
    }

    /// Queries the official Apple App Store lookup API for iOS updates (App Store Guideline compliant).
    static func checkAppStoreUpdate() async throws -> AppUpdateResult {
        let current = currentVersion
        let build = buildNumber
        let currentStorefront = await Storefront.current
        let region: String?
        if #available(iOS 16.0, *) { region = Locale.current.region?.identifier }
        else { region = Locale.current.regionCode }
        guard let url = StorefrontLookup.url(bundleID: bundleIdentifier, storefront: currentStorefront?.countryCode, region: region) else {
            return AppUpdateResult(
                currentVersion: current,
                buildNumber: build,
                latestVersion: current,
                hasUpdate: false,
                releaseNotes: "",
                storeUrl: nil
            )
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

        struct LookupResponse: Decodable {
            struct Item: Decodable {
                let version: String?
                let releaseNotes: String?
                let trackViewUrl: String?
            }
            let results: [Item]
        }

        let decoded = try JSONDecoder().decode(LookupResponse.self, from: data)
        guard let item = decoded.results.first, let storeVersion = item.version else {
            // App not yet publicly listed on App Store (e.g. TestFlight phase)
            return AppUpdateResult(
                currentVersion: current,
                buildNumber: build,
                latestVersion: current,
                hasUpdate: false,
                releaseNotes: "当前商店未查到此应用。如使用 TestFlight，请到 TestFlight 检查更新。",
                storeUrl: URL(string: "itms-beta://")
            )
        }

        let hasUpdate = compareVersions(storeVersion, current) > 0
        return AppUpdateResult(
            currentVersion: current,
            buildNumber: build,
            latestVersion: storeVersion,
            hasUpdate: hasUpdate,
            releaseNotes: item.releaseNotes ?? "",
            storeUrl: item.trackViewUrl.flatMap(URL.init(string:))
        )
    }

    /// 按点分十进制段位逐级比较两个版本号字符串：`a > b` 返回 `1`，`a < b` 返回 `-1`，相等返回 `0`。
    static func compareVersions(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }
}
