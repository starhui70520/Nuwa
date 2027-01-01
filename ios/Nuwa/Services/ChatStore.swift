/// 模块职责：Nuwa 聊天与创作业务核心编排状态源（`ChatStore`）及隔离高频刷新的侧边栏列表状态源（`SessionListStore`）、流式回复独立状态源（`LiveReplyStore`），统筹会话树 CRUD 与分支克隆、单驻留低内存按需懒加载、30fps 自适应平滑流式增量聚合、后台保活与流式中途落盘检查点、发送前自动压缩与本地记忆唤醒、多格式归档/分享扩展增量树合并、iCloud 自动快照以及群像剧场双阶段导演编排。
/// 调用链与依赖：由 `NuwaApp` 创建并注入聊天主界面，持有并协调 `DraftStore`、`SessionListStore`、`LiveReplyStore`、`CharacterStudioStore`、`SearchIndexStore` 及串行队列独占的 `ChatHistoryPersistence`；网络层与逻辑层委托 `AIClient`、`ContextCompaction`、`DeepSeekZipImporter` / `DeepSeekZipExporter`、`CharacterCreationService` 与 `NuwaShareGroup`。
/// 核心约束与不变量：所有 `@Published` UI 状态读写严格隔离在 `@MainActor`；打字态（`DraftStore`）、流式增量态（`LiveReplyStore`）与侧边栏分组态（`SessionListStore`）三者物理拆离以实现零全量重绘掉帧；内存中除当前活跃会话与后台流式会话外，其余已落盘干净会话必须及时退化为 `metadataOnly` 壳结构以守住 4GB 设备内存红线；删除与归档导入通过 `committingImport` 互斥屏障及 SQLite `history_cleanup` 预写日志保证数据库、搜索索引、角色绑定与磁盘附件的最终一致性。

import Foundation
import SwiftUI
import UIKit

/// 侧边栏单行会话轻量摘要元数据（镜像 Android `SessionSummary`），流式吐字期间绝不变更以避免触发侧边栏重排。
struct SessionSummaryItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let updatedAt: Date
    let isPinned: Bool
    let pinnedAt: Date?
}

/// 预分组的侧边栏时间段桶结构（置顶、今天、昨天、7天内、30天内及按自然月归档）。
struct SessionBucket: Identifiable, Equatable, Sendable {
    enum Kind: Hashable, Sendable {
        case pinned
        case today
        case yesterday
        case last7Days
        case last30Days
        case month(String)

        var id: String {
            switch self {
            case .pinned: return "pinned"
            case .today: return "today"
            case .yesterday: return "yesterday"
            case .last7Days: return "7days"
            case .last30Days: return "30days"
            case .month(let ym): return "month-\(ym)"
            }
        }

        func localizedTitle(locale: AppLocale) -> String {
            let isEn = locale == .enUS
            switch self {
            case .pinned: return isEn ? "Pinned" : "置顶"
            case .today: return isEn ? "Today" : "今天"
            case .yesterday: return isEn ? "Yesterday" : "昨天"
            case .last7Days: return isEn ? "Last 7 Days" : "7 天内"
            case .last30Days: return isEn ? "Last 30 Days" : "30 天内"
            case .month(let ym): return ym
            }
        }
    }

    let kind: Kind
    let sessions: [SessionSummaryItem]
    var id: String { kind.id }
}

/// 指向 `SessionListStore.summaries` 连续区间的零拷贝索引切片，避免在 5 万级历史会话下复制双份摘要数组。
struct SessionBucketSlice: Identifiable, Equatable, Sendable {
    let kind: SessionBucket.Kind
    let range: Range<Int>
    var id: String { kind.id }
    var count: Int { range.count }
}

/// 后台预排序与时间分桶完成后的不可变会话列表快照。
struct SessionListSnapshot: Sendable {
    let summaries: [SessionSummaryItem]
    let slices: [SessionBucketSlice]
}

/// 物理隔离的侧边栏列表状态源：仅在会话新增、删除、重命名、置顶或回合结束时同步（>512 条自动卸载至后台队列排序分桶），流式增量期间零重算。
@MainActor
final class SessionListStore: ObservableObject {
    @Published private(set) var summaries: [SessionSummaryItem] = []
    private(set) var defaultBucketSlices: [SessionBucketSlice] = []
    @Published private(set) var revision: UInt64 = 0 {
        didSet { if indexedDrawer != nil { indexedDrawer = nil } }
    }
    @Published private var indexedDrawer: SessionDrawerSnapshot?

    func drawerRevision(for studio: CharacterStudioStore) -> SessionDrawerSnapshot.Revision {
        .init(list: revision, bindings: studio.bindingsRevision)
    }

    func drawerSnapshot(for studio: CharacterStudioStore) -> SessionDrawerSnapshot? {
        let current = drawerRevision(for: studio)
        if studio.bindingsBySessionId.isEmpty || summaries.isEmpty {
            return .unbound(revision: current, summaries: summaries, slices: defaultBucketSlices)
        }
        return indexedDrawer?.revision == current ? indexedDrawer : nil
    }

    func prepareDrawer(for studio: CharacterStudioStore) async {
        guard drawerSnapshot(for: studio) == nil else { return }
        let requested = drawerRevision(for: studio)
        let snapshot = await SessionDrawerSnapshot.prepare(
            revision: requested, summaries: summaries, slices: defaultBucketSlices,
            bindings: studio.bindingsBySessionId
        )
        guard !Task.isCancelled, requested == drawerRevision(for: studio), let snapshot else { return }
        indexedDrawer = snapshot
    }

    func characterSessionId(for characterId: String, studio: CharacterStudioStore) -> UUID? {
        if let drawer = drawerSnapshot(for: studio) {
            return drawer.existingCharacterSessionId(for: characterId)
        }
        return studio.existingCharacterSessionId(for: characterId, catalog: summaries)
    }

    private var syncGeneration: UInt64 = 0
    private static let synchronousSnapshotLimit = 512
    private static let syncQueue = DispatchQueue(label: "com.rankchord.nuwa.sessionListSync", qos: .userInitiated)

    nonisolated private static func sortKey(_ item: SessionSummaryItem) -> (pin: TimeInterval, updated: TimeInterval) {
        let pin = item.isPinned ? (item.pinnedAt ?? item.updatedAt).timeIntervalSince1970 : 0
        return (pin, item.updatedAt.timeIntervalSinceReferenceDate)
    }

    nonisolated private static func isOrderedBefore(_ lhs: SessionSummaryItem, _ rhs: SessionSummaryItem) -> Bool {
        let a = sortKey(lhs)
        let b = sortKey(rhs)
        if a.pin != b.pin { return a.pin > b.pin }
        return a.updated > b.updated
    }

    /// Computes zero-copy contiguous `Range<Int>` bucket slices over pre-sorted `summaries`
    /// (`Pinned` first, then `updatedAt` descending -> every bucket is strictly contiguous).
    nonisolated static func computeBucketSlices(_ items: [SessionSummaryItem], now: Date = Date()) -> [SessionBucketSlice] {
        guard !items.isEmpty else { return [] }
        let localCal = Calendar.current
        let todayStart = localCal.startOfDay(for: now)
        let yesterdayStart = localCal.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        let weekStart = localCal.date(byAdding: .day, value: -7, to: todayStart) ?? todayStart
        let monthStart = localCal.date(byAdding: .day, value: -30, to: todayStart) ?? todayStart
        let todayStartTs = todayStart.timeIntervalSinceReferenceDate
        let yesterdayStartTs = yesterdayStart.timeIntervalSinceReferenceDate
        let weekStartTs = weekStart.timeIntervalSinceReferenceDate
        let monthStartTs = monthStart.timeIntervalSinceReferenceDate

        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = localCal.timeZone
        var cachedMonthStartTs = Double.greatestFiniteMagnitude
        var cachedMonthEndTs = -Double.greatestFiniteMagnitude
        var cachedMonthKind: SessionBucket.Kind = .month("1970-01")

        var slices: [SessionBucketSlice] = []
        slices.reserveCapacity(64)

        var currentKind: SessionBucket.Kind?
        var currentStart = 0

        for idx in items.indices {
            let s = items[idx]
            let kind: SessionBucket.Kind
            if s.isPinned {
                kind = .pinned
            } else {
                let updatedTs = s.updatedAt.timeIntervalSinceReferenceDate
                if updatedTs >= todayStartTs {
                    kind = .today
                } else if updatedTs >= yesterdayStartTs {
                    kind = .yesterday
                } else if updatedTs >= weekStartTs {
                    kind = .last7Days
                } else if updatedTs >= monthStartTs {
                    kind = .last30Days
                } else if updatedTs >= cachedMonthStartTs && updatedTs < cachedMonthEndTs {
                    kind = cachedMonthKind
                } else {
                    let comps = gregorian.dateComponents([.year, .month], from: s.updatedAt)
                    let year = comps.year ?? 1970
                    let month = comps.month ?? 1
                    let label = month < 10 ? "\(year)-0\(month)" : "\(year)-\(month)"
                    if let mStart = gregorian.date(from: DateComponents(year: year, month: month, day: 1)),
                       let mEnd = gregorian.date(byAdding: .month, value: 1, to: mStart) {
                        cachedMonthStartTs = mStart.timeIntervalSinceReferenceDate
                        cachedMonthEndTs = mEnd.timeIntervalSinceReferenceDate
                    } else {
                        cachedMonthStartTs = Double.greatestFiniteMagnitude
                        cachedMonthEndTs = -Double.greatestFiniteMagnitude
                    }
                    cachedMonthKind = .month(label)
                    kind = cachedMonthKind
                }
            }

            if let activeKind = currentKind {
                if activeKind != kind {
                    slices.append(SessionBucketSlice(kind: activeKind, range: currentStart..<idx))
                    currentKind = kind
                    currentStart = idx
                }
            } else {
                currentKind = kind
                currentStart = idx
            }
        }
        if let activeKind = currentKind, currentStart < items.count {
            slices.append(SessionBucketSlice(kind: activeKind, range: currentStart..<items.count))
        }
        return slices
    }

    /// Groups arbitrary filtered summary arrays (e.g., search results) into `SessionBucket`s.
    nonisolated static func groupSummaries(_ items: [SessionSummaryItem], now: Date = Date()) -> [SessionBucket] {
        let slices = computeBucketSlices(items, now: now)
        return slices.map { SessionBucket(kind: $0.kind, sessions: Array(items[$0.range])) }
    }

    nonisolated static func buildSnapshot(from sessions: [ChatSession]) -> SessionListSnapshot {
        var items: [SessionSummaryItem] = []
        items.reserveCapacity(sessions.count)
        var alreadySorted = true
        var prevPin = Double.greatestFiniteMagnitude
        var prevUpdated = Double.greatestFiniteMagnitude

        for s in sessions {
            let item = SessionSummaryItem(
                id: s.id,
                title: s.title,
                updatedAt: s.updatedAt,
                isPinned: s.isPinned,
                pinnedAt: s.pinnedAt
            )
            if alreadySorted {
                let k = sortKey(item)
                if k.pin > prevPin || (k.pin == prevPin && k.updated > prevUpdated) {
                    alreadySorted = false
                }
                prevPin = k.pin
                prevUpdated = k.updated
            }
            items.append(item)
        }

        if !alreadySorted {
            items.sort(by: isOrderedBefore)
        }
        let slices = computeBucketSlices(items)
        return SessionListSnapshot(summaries: items, slices: slices)
    }

    func applySnapshot(_ snapshot: SessionListSnapshot) {
        syncGeneration &+= 1
        summaries = snapshot.summaries
        defaultBucketSlices = snapshot.slices
        revision &+= 1
    }

    func sync(from sessions: [ChatSession]) {
        syncGeneration &+= 1
        let gen = syncGeneration
        if sessions.count <= Self.synchronousSnapshotLimit {
            let snap = Self.buildSnapshot(from: sessions)
            if snap.summaries != summaries || defaultBucketSlices.isEmpty != snap.slices.isEmpty {
                summaries = snap.summaries
                defaultBucketSlices = snap.slices
                revision &+= 1
            }
            return
        }
        let captured = sessions
        Self.syncQueue.async { [weak self] in
            let snap = Self.buildSnapshot(from: captured)
            Task { @MainActor [weak self] in
                guard let self, self.syncGeneration == gen else { return }
                self.summaries = snap.summaries
                self.defaultBucketSlices = snap.slices
                self.revision &+= 1
            }
        }
    }
}

/// 仅承载当前正在流式输出的那一条助手消息快照的独立状态源，使高频 SSE 刷新仅重绘底部活跃气泡而不触碰历史消息列表。
@MainActor
final class LiveReplyStore: ObservableObject {
    @Published var message: ChatMessage?
    var revision: Int = 0
}

/// 历史备份导入的阶段（解析读取 vs 树合并落库）与已处理会话/图片实时进度。
struct ImportProgress: Equatable {
    enum Phase: Equatable {
        case reading
        case merging
    }
    let phase: Phase
    let sessions: Int
    let images: Int
}

/// 历史归档或角色工坊数据导入完成后的分类统计结果（新增、增量追加、分叉保留 `N分支/D分支`、跳过及自动聚焦目标）。
struct SessionImportOutcome: Equatable {
    let addedCount: Int
    let updatedCount: Int
    let branchedCount: Int
    let skippedCount: Int
    let focusSessionId: UUID?
    var studioSummary: String? = nil
    var archiveRecovery: String? = nil

    var importedCount: Int { addedCount + updatedCount + branchedCount }
}

/// 聊天子系统全局主控制器（`@MainActor` 隔离），统一编排会话生命周期、多模态流式推理、上下文压缩、全文检索与跨渠道数据迁移。
@MainActor
final class ChatStore: ObservableObject {
    @Published private(set) var sessions: [ChatSession] = []
    @Published private(set) var activeSessionId: UUID? {
        didSet {
            guard oldValue != activeSessionId else { return }
            draftStore.invalidateVoiceInput()
            cachedActiveIndex = nil
            loadActiveSessionIfNeeded()
            if let sid = activeSessionId {
                studioStore.loadInvocations(for: sid)
            }
        }
    }
    @Published private(set) var activeSessionLoadFailed = false
    @Published var isGenerating = false
    @Published private(set) var streamingSessionId: UUID?
    @Published private(set) var compactingProgress: [UUID: CompactionProgress] = [:]

    var isActiveSessionGenerating: Bool {
        isGenerating && streamingSessionId != nil && streamingSessionId == activeSessionId
    }
    @Published private(set) var importingHistory = false {
        didSet { if importingHistory { fixedRules.cancel() } }
    }
    @Published private(set) var importProgress: ImportProgress?
    @Published var toastMessage: String?
    @Published var pendingIncomingFile: IncomingFileRequest?
    @Published var shareToChatFocusToken = 0
    @Published private(set) var pendingJumpMessageId: UUID?
    @Published private(set) var pendingJumpQuery: String?
    @Published private(set) var pendingJumpToken: Int = 0
    private let initialHistoryLoad = HistoryLoadSignal()
    @Published private(set) var historyLoaded = false {
        didSet { if historyLoaded { initialHistoryLoad.finish() } }
    }
    private(set) var scaleStartupReport: String?
    @Published private(set) var historyLoadFailed = false {
        didSet { if historyLoadFailed { initialHistoryLoad.finish() } }
    }

    /// Wired by `ChatView` so settled assistant replies auto-speak when `!settings.ttsMuted`.
    var onAutoReadAloudReply: ((UUID, String) -> Void)?

    /// Dedicated isolated sub-stores so typing and streaming NEVER cause whole-app redraws.
    let draftStore = DraftStore()
    let listStore = SessionListStore()
    let liveReply = LiveReplyStore()
    let studioStore = CharacterStudioStore()
    let imageMemory = ImageMemoryController()
    let fixedRules = FixedRuleController()
    private(set) var pendingBranchImages = [UUID: [ImageMemoryNote]]()

    private var activeTask: Task<Void, Never>?
    private var prepareDraftTask: Task<Void, Never>?
    private var prepareDraftTicket: UUID?
    /// `clearAllHistoryCompactions` 世代。在途 `loadSession` 若看到更新的世代，不得把旧压缩写回内存。
    private var compactionWipeGeneration: UInt64 = 0
    private var generationID: UUID? {
        didSet { if generationID != oldValue { materializeLiveReply = nil } }
    }
    // Capture the complete buffers lazily, so an ordinary save never falls behind
    // the last checkpoint or forces a copy of a long response on each SSE event.
    private var materializeLiveReply: (@MainActor () -> ChatMessage)?
    private var pendingHistoryCleanup: [HistoryCleanup] = []
    private var cleaningHistory = false
    private var cleanupWaiters: [CheckedContinuation<Void, Never>] = []
    private var discardedDraftFiles = Set<String>()
    private var deletingHistory = false
    private var queuedDeletions = Set<UUID>()
    private var streamingAssistantId: UUID?
    /// 角色单聊末条回复原地重试完成前的原文。不进 Codable；落盘快照在成功前仍写这份原文。
    private var characterRetryOriginals: [UUID: ChatMessage] = [:]
    private var compactionTasks: [UUID: Task<CompactionOutcome, Never>] = [:]
    private var toastTask: Task<Void, Never>?
    private var saveWorkItem: DispatchWorkItem?
    private var saveToken: UUID?
    private var saveRetryTask: Task<Void, Never>?
    private var saveRetryAttempt = 0
    private var walNeedsCheckpoint = false
    private var lastIcloudBackupAt: Date?
    private var cloudBackupTask: Task<Bool, Never>?
    private var cloudBackupGeneration = UUID()
    private var manuallyRenamedSessions: Set<UUID> = []
    private let titleTasks = SessionTitleTasks()
    private var pendingSettingsSessionId: UUID?
    private var sessionsRequiring1M: Set<UUID> = []
    private var consumingPendingMigration = false
    private var pendingAutoImports: [IncomingFileRequest] = []
    private var consumedShareTokens = Set<String>()
    private var processingShareImport = false
    private var committingImport = false
    private var saveDeferredByImport = false
    private var timelineCache: [UUID: ActiveTimeline] = [:]
    private var timelineCacheOrder: [UUID] = []
    private static let maxCachedTimelines = ChatMemoryBudget.isConstrainedDevice ? 2 : 3
    private var cachedActiveIndex: Int?
    /// Compact 16-entry recent-session index cache (~640 B vs ~2.5 MB for a full 50k UUID->Int dictionary).
    private var recentSessionIndices: [UUID: Int] = [:]
    private var loadedSessionIds: Set<UUID> = []
    private var sessionRevisions: [UUID: UInt64] = [:]
    private var persistedRevisions: [UUID: UInt64] = [:]
    private var nextRevision: UInt64 = 1
    private var sessionLoadTask: Task<Void, Never>?
    private var searchBackfillTask: Task<Void, Never>?
    private var activeKeepAliveCount = 0
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var flushBackgroundTaskId: UIBackgroundTaskIdentifier = .invalid

    private static let persistenceQueue = DispatchQueue(label: "com.rankchord.nuwa.persistence", qos: .utility)
    nonisolated(unsafe) private static let persistence = ChatHistoryPersistence()
    private let searchIndex = SearchIndexStore(legacyURL: ChatStore.storageURL)

    static var storageURL: URL {
        if let url = ScaleHistoryFixture.storeURL { return url }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Nuwa", isDirectory: true)
        return dir.appendingPathComponent("sessions.json")
    }

    init() {
        studioStore.onWriteFailure = { [weak self] message in self?.showToast(message) }
        draftStore.onDiscardFiles = { [weak self] names in
            guard let self, !NuwaUITestMode.isStressTestEnabled else { return }
            self.discardedDraftFiles.formUnion(names)
            if self.historyLoaded { Task { await self.retryHistoryCleanup() } }
        }
        HistoryImageRejection.discardLegacyCache(in: .standard)
        loadAsync()
    }

    // MARK: - Background Stream Keep-Alive

    /// 场景即将失活（如来电、下拉控制中心或上滑切换应用）时，若存在在途流式回复或未落盘修改则立即触发无延迟保存。
    func handleSceneInactive() {
        guard !NuwaUITestMode.isStressTestEnabled, historyLoaded else { return }
        let hasLive = isGenerating && (materializeLiveReply != nil || liveReply.message != nil)
        if hasLive || saveWorkItem != nil || hasUnpersistedDirtySessions {
            scheduleSave(immediate: true)
        }
    }

    /// 应用退入后台时为活跃网络流申请系统后台保活时间片，并在独立后台任务保护下刷空待定持久化与 SQLite WAL 检查点。
    func handleBackground() {
        if activeKeepAliveCount > 0 {
            armBackgroundTaskIfNeeded()
        }
        flushPersistenceForBackground()
    }

    private var hasUnpersistedDirtySessions: Bool {
        for id in loadedSessionIds {
            let curRev = sessionRevisions[id] ?? 0
            if curRev > 0 && persistedRevisions[id] != curRev {
                return true
            }
        }
        return false
    }

    /// Cancels any debounced save timer and forces immediate SQLite WAL flush + active streaming checkpoint
    /// inside a short-lived UIKit background task so iOS does not suspend the app before disk commit completes.
    private func flushPersistenceForBackground() {
        guard !NuwaUITestMode.isStressTestEnabled, historyLoaded else { return }
        let hasLive = isGenerating && (materializeLiveReply != nil || liveReply.message != nil)
        let hasPendingWork = saveWorkItem != nil || hasUnpersistedDirtySessions
        guard hasLive || hasPendingWork || walNeedsCheckpoint else { return }

        endFlushBackgroundTask()
        flushBackgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "NuwaPersistenceFlush") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endFlushBackgroundTask()
            }
        }
        if hasLive || hasPendingWork {
            scheduleSave(immediate: true)
        }
        let targetURL = Self.storageURL
        Self.persistenceQueue.async { [weak self] in
            Self.persistence.checkpointWalPassive(legacyURL: targetURL)
            Task { @MainActor [weak self] in
                self?.walNeedsCheckpoint = false
                self?.endFlushBackgroundTask()
            }
        }
    }

    private func endFlushBackgroundTask() {
        guard flushBackgroundTaskId != .invalid else { return }
        let taskId = flushBackgroundTaskId
        flushBackgroundTaskId = .invalid
        UIApplication.shared.endBackgroundTask(taskId)
    }

    /// 应用回到前台活跃态时重放未完成的附件/索引清理日志、恢复流式防息屏保活并兜底刷盘未持久化的脏会话。
    func handleForegroundActive() {
        if historyLoaded, !pendingHistoryCleanup.isEmpty || !discardedDraftFiles.isEmpty {
            Task { await retryHistoryCleanup() }
        }
        if activeKeepAliveCount > 0 {
            UIApplication.shared.isIdleTimerDisabled = true
            armBackgroundTaskIfNeeded()
        }
        if hasUnpersistedDirtySessions && saveWorkItem == nil {
            scheduleSave(immediate: true)
        }
    }

    private func beginNetworkKeepAlive() {
        activeKeepAliveCount += 1
        UIApplication.shared.isIdleTimerDisabled = true
        armBackgroundTaskIfNeeded()
    }

    private func endNetworkKeepAlive() {
        activeKeepAliveCount = max(0, activeKeepAliveCount - 1)
        guard activeKeepAliveCount == 0 else { return }
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundTaskOnly()
    }

    private func armBackgroundTaskIfNeeded() {
        guard backgroundTaskId == .invalid else { return }
        backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "NuwaStreamReply") { [weak self] in
            Task { @MainActor [weak self] in
                self?.flushPersistenceForBackground()
                self?.endBackgroundTaskOnly()
            }
        }
    }

    private func endBackgroundTaskOnly() {
        guard backgroundTaskId != .invalid else { return }
        let taskId = backgroundTaskId
        backgroundTaskId = .invalid
        UIApplication.shared.endBackgroundTask(taskId)
    }

    private func rebuildSessionIndexMap() {
        recentSessionIndices.removeAll(keepingCapacity: true)
        var loaded = Set<UUID>()
        for (i, s) in sessions.enumerated() where s.hasLoadedMessages {
            loaded.insert(s.id)
            if recentSessionIndices.count < 16 {
                recentSessionIndices[s.id] = i
            }
        }
        loadedSessionIds = loaded
    }

    func sessionIndex(for id: UUID) -> Int? {
        if id == activeSessionId,
           let idx = cachedActiveIndex,
           sessions.indices.contains(idx),
           sessions[idx].id == id {
            return idx
        }
        if let idx = recentSessionIndices[id],
           sessions.indices.contains(idx),
           sessions[idx].id == id {
            return idx
        }
        let found = sessions.firstIndex(where: { $0.id == id })
        if let found {
            if recentSessionIndices.count >= 16 {
                recentSessionIndices.removeAll(keepingCapacity: true)
            }
            recentSessionIndices[id] = found
        } else {
            recentSessionIndices.removeValue(forKey: id)
        }
        return found
    }

    func session(withId id: UUID) -> ChatSession? {
        guard let idx = sessionIndex(for: id) else { return nil }
        return sessions[idx]
    }

    private func cacheTimeline(_ timeline: ActiveTimeline) {
        let id = timeline.sessionId
        timelineCache[id] = timeline
        if let existingIdx = timelineCacheOrder.firstIndex(of: id) {
            timelineCacheOrder.remove(at: existingIdx)
        }
        timelineCacheOrder.append(id)
        while timelineCacheOrder.count > Self.maxCachedTimelines {
            if let evictIdx = timelineCacheOrder.firstIndex(where: { $0 != activeSessionId }) {
                let evictedId = timelineCacheOrder.remove(at: evictIdx)
                timelineCache.removeValue(forKey: evictedId)
            } else {
                break
            }
        }
    }

    private func invalidateTimelineCache(for id: UUID) {
        timelineCache.removeValue(forKey: id)
        if let idx = timelineCacheOrder.firstIndex(of: id) {
            timelineCacheOrder.remove(at: idx)
        }
    }

    private func clearTimelineCache(keepingActive: Bool = false) {
        if keepingActive, let activeSessionId, let active = timelineCache[activeSessionId] {
            timelineCache = [activeSessionId: active]
            timelineCacheOrder = [activeSessionId]
        } else {
            timelineCache.removeAll()
            timelineCacheOrder.removeAll()
        }
    }

    private var activeSessionIndex: Int? {
        guard let activeSessionId else { return nil }
        if let idx = cachedActiveIndex,
           sessions.indices.contains(idx),
           sessions[idx].id == activeSessionId {
            return idx
        }
        let found = sessionIndex(for: activeSessionId)
        cachedActiveIndex = found
        return found
    }

    var activeSession: ChatSession? {
        guard let idx = activeSessionIndex else { return nil }
        return sessions[idx]
    }

    private func currentVisibleMessages(for sessionIndex: Int) -> [ChatMessage] {
        let session = sessions[sessionIndex]
        if session.id == activeSessionId, let timeline = activeTimeline {
            return timeline.messages
        }
        return session.visibleMessages()
    }

    var activeSessionIsLoading: Bool {
        activeSession?.hasLoadedMessages == false && !activeSessionLoadFailed
    }

    func sessionForSharing(_ id: UUID) async throws -> ChatSession {
        guard let record = session(withId: id) else { throw CocoaError(.fileReadNoSuchFile) }
        if record.hasLoadedMessages {
            return persistenceSnapshot([record]).sessions[0]
        }
        let url = Self.storageURL
        return try await Task.detached(priority: .userInitiated) {
            try ChatHistoryPersistence.withSessionLoader(legacyURL: url) { read in
                var session = try read(id)
                session.applyMetadata(from: record)
                return session
            }
        }.value
    }

    @discardableResult
    private func bumpSessionRevision(_ id: UUID) -> UInt64 {
        let rev = nextRevision
        nextRevision &+= 1
        sessionRevisions[id] = rev
        invalidateTimelineCache(for: id)
        return rev
    }

    /// 响应系统内存警告：立即卸载所有非活跃且已落盘的会话消息体，并清空非当前会话的时间线缓存。
    func handleMemoryWarning() {
        evictCleanNonActiveSessions()
        clearTimelineCache(keepingActive: activeSessionId != nil)
    }

    private func evictCleanNonActiveSessions() {
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        guard !loadedSessionIds.isEmpty else { return }
        var toEvict: [(Int, UUID)] = []
        for id in loadedSessionIds where id != activeSessionId && id != streamingSessionId && !fixedRules.running.contains(id) {
            let curRev = sessionRevisions[id] ?? 0
            if curRev > 0 && persistedRevisions[id] == curRev,
               let idx = sessionIndex(for: id),
               sessions[idx].hasLoadedMessages {
                toEvict.append((idx, id))
            }
        }
        guard !toEvict.isEmpty else { return }
        var next = sessions
        for (idx, id) in toEvict {
            next[idx] = next[idx].metadataOnly
            loadedSessionIds.remove(id)
            invalidateTimelineCache(for: id)
        }
        sessions = next
    }

    /// 当前活跃会话经分支展开、兄弟版本映射与上下文压缩统计计算后的只读时间线投影缓存项。
    struct ActiveTimeline {
        let sessionId: UUID
        let version: UInt64
        let messages: [ChatMessage]
        let versions: [UUID: MessageVersionInfo]
        let contextStats: ContextStats
        let compactionAfterMessage: [UUID: CompactionSpan]
    }

    nonisolated static func buildTimeline(for session: ChatSession, version: UInt64) -> ActiveTimeline {
        let messages = session.visibleMessages()
        let versions = session.messageVersions()
        let stats = ContextCompaction.inspectContextStats(
            visibleMessages: messages,
            compactions: session.compactions,
            compactionsUpdatedAt: session.compactionsUpdatedAt,
            retryState: session.compactionRetry
        )
        let compactionAfter = Dictionary(
            stats.activeCompactions.map { ($0.span.endMessageId, $0.span) },
            uniquingKeysWith: { first, _ in first }
        )
        return ActiveTimeline(
            sessionId: session.id,
            version: version,
            messages: messages,
            versions: versions,
            contextStats: stats,
            compactionAfterMessage: compactionAfter
        )
    }

    var activeTimeline: ActiveTimeline? {
        guard let session = activeSession, session.hasLoadedMessages else { return nil }
        let rev = sessionRevisions[session.id] ?? 0
        if let cached = timelineCache[session.id], cached.version == rev {
            return cached
        }
        let timeline = Self.buildTimeline(for: session, version: rev)
        cacheTimeline(timeline)
        return timeline
    }

    /// 面向侧边栏搜索框的高性能查询入口：融合磁盘 FTS4 正文命中与内存实时会话修订覆盖，并在后台分组构建 `SessionSearchSnapshot`（列表版本变化或取消时自动丢弃陈旧结果）。
    func searchDrawer(query: String) async -> SessionSearchSnapshot? {
        let revision = listStore.revision
        let summaries = listStore.summaries
        let bodyHits = await searchSessions(query: query, includeTitles: false)
        guard !Task.isCancelled, revision == listStore.revision else { return nil }
        let grouping = Task.detached(priority: .userInitiated) {
            SessionSearchSnapshot.build(
                query: query, revision: revision, summaries: summaries, bodyHits: bodyHits
            )
        }
        let result = await withTaskCancellationHandler {
            await grouping.value
        } onCancel: {
            grouping.cancel()
        }
        guard !Task.isCancelled, revision == listStore.revision else { return nil }
        return result
    }

    /// Full-result API for callers that explicitly need a hit per matching id.
    func searchSessions(query: String) async -> [UUID: SearchHit] {
        await searchSessions(query: query, includeTitles: true)
    }

    private func searchSessions(query: String, includeTitles: Bool) async -> [UUID: SearchHit] {
        guard historyLoaded else { return [:] }
        guard let parsed = SearchTokenizer.parseQuery(query) else { return [:] }

        let snapshot = sessions
        let skipDiskSearch = NuwaUITestMode.isStressTestEnabled && ScaleHistoryFixture.storeURL == nil
        let indexStore = searchIndex
        let cancelToken = SearchCancellationToken()

        let lookup = Task.detached(priority: .userInitiated) { () -> [UUID: SearchHit] in
            var hits: [UUID: SearchHit] = [:]
            // The snapshot pass below checks live titles, including those not yet
            // indexed. Do not create a second catalog-sized title map on every search.
            if !skipDiskSearch && !cancelToken.isCancelled && !Task.isCancelled {
                hits = indexStore.search(
                    query: query,
                    limitSessions: 80,
                    titleBySessionId: [:],
                    cancellation: cancelToken
                )
            }

            for record in snapshot {
                if cancelToken.isCancelled || Task.isCancelled { return hits }
                if record.hasLoadedMessages {
                    // Disk FTS may still contain the previous branch or an edited message.
                    hits.removeValue(forKey: record.id)
                    let visible = record.visibleMessages()
                    var matchedMsg: (id: UUID, round: Int, text: String)?
                    var currentRound = 0
                    var msgRounds: [(ChatMessage, Int)] = []
                    msgRounds.reserveCapacity(visible.count)
                    for m in visible {
                        if m.role == .user { currentRound += 1 }
                        msgRounds.append((m, max(1, currentRound)))
                    }
                    for (m, round) in msgRounds.reversed() {
                        let combined = m.historySearchText
                        if SearchTokenizer.matchesAllClauses(combined, clauses: parsed.clauses) {
                            matchedMsg = (m.id, round, combined)
                            break
                        }
                    }
                    if let hitMsg = matchedMsg,
                       let snip = SearchTokenizer.extractSnippet(hitMsg.text, clauses: parsed.clauses) {
                        hits[record.id] = SearchHit(
                            sessionId: record.id,
                            messageId: hitMsg.id,
                            roundNum: hitMsg.round,
                            isTitleHit: false,
                            snippet: snip.text,
                            highlightStart: snip.highlightStart,
                            highlightEnd: snip.highlightEnd,
                            updatedAt: record.updatedAt.timeIntervalSince1970
                        )
                        continue
                    }
                }
                if includeTitles, hits[record.id] == nil,
                   let titleHit = SessionSearchSnapshot.titleHit(
                       id: record.id, title: record.title, updatedAt: record.updatedAt, clauses: parsed.clauses
                   ) {
                    hits[record.id] = titleHit
                }
            }
            return hits
        }

        return await withTaskCancellationHandler {
            await lookup.value
        } onCancel: {
            cancelToken.cancel()
            lookup.cancel()
        }
    }

    func consumePendingJump() {
        pendingJumpMessageId = nil
        pendingJumpQuery = nil
    }

    // MARK: - Session CRUD

    /// 切换至全新空白对话状态（保持后台正在生成的其它会话不断流，并清理未提交的新会话角色预绑定）。
    @discardableResult
    func createNewSession(silentIfAlreadyNew: Bool = false) -> ChatSession? {
        guard !committingImport else { return nil }
        pendingJumpMessageId = nil
        let hadPendingRole = studioStore.pendingNewSessionBinding != nil
        studioStore.clearPendingBinding()
        // Keep any actively streaming session alive in background instead of aborting it when opening a new chat.
        if activeSessionId == nil || (activeSession?.hasLoadedMessages == true && activeSession?.messages.isEmpty == true) {
            if !silentIfAlreadyNew && !hadPendingRole {
                showToast("已在最新对话中")
            }
            activeSessionId = nil
            return nil
        }
        activeSessionId = nil
        return nil
    }

    /// 选中并激活指定历史会话（可选携带全文搜索命中的目标消息 ID 与高亮词触发自动滚动定位，不影响其它正在后台生成的会话）。
    func selectSession(_ id: UUID, targetMessageId: UUID? = nil, targetQuery: String? = nil) {
        guard !committingImport else { return }
        studioStore.clearPendingBinding()
        pendingJumpMessageId = targetMessageId
        pendingJumpQuery = targetMessageId != nil ? targetQuery?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if targetMessageId != nil {
            pendingJumpToken &+= 1
        }
        if activeSessionId != id {
            // Preserve ongoing generation in background when checking another chat (parity with Android/HarmonyOS).
            activeSessionId = id
        } else if activeSessionLoadFailed {
            loadActiveSessionIfNeeded()
        }
    }

    func togglePin(_ id: UUID) {
        guard !committingImport else { return }
        guard let idx = sessionIndex(for: id) else { return }
        sessions[idx].isPinned.toggle()
        sessions[idx].pinnedAt = sessions[idx].isPinned ? Date() : nil
        listStore.sync(from: sessions)
        scheduleSave()
    }

    func setSessionsPinned(_ ids: Set<UUID>, pinned: Bool) {
        guard !committingImport else { return }
        var changed = false
        let now = Date()
        for idx in sessions.indices where ids.contains(sessions[idx].id) {
            if sessions[idx].isPinned != pinned {
                sessions[idx].isPinned = pinned
                sessions[idx].pinnedAt = pinned ? now : nil
                changed = true
            }
        }
        if changed {
            listStore.sync(from: sessions)
            scheduleSave()
        }
    }

    func renameSession(_ id: UUID, title: String) {
        guard !committingImport else { return }
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let idx = sessionIndex(for: id) else { return }
        titleTasks.cancel(for: id)
        manuallyRenamedSessions.insert(id)
        sessions[idx].title = clean
        sessions[idx].updatedAt = Date()
        listStore.sync(from: sessions)
        searchIndex.indexSessionTitleOnlyAsync(
            sessionId: id,
            title: clean,
            updatedAt: sessions[idx].updatedAt.timeIntervalSince1970
        )
        scheduleSave()
    }

    /// 将指定会话深拷贝为独立分支会话（同步继承其单角色或创作剧组绑定关系，但不复制源会话的逐消息角色调用日志），并自动切入新分支。
    @discardableResult
    func branchSession(_ id: UUID, locale: AppLocale) async -> ChatSession? {
        guard historyLoaded, !committingImport, !importingHistory else { return nil }
        do {
            await studioStore.waitForInitialLoad()
            guard studioStore.canResolveRole(for: id) else {
                studioStore.loadAsync()
                throw HistoryUnavailable()
            }
            let source = try await sessionForSharing(id)
            guard !committingImport, !importingHistory,
                  sessions.contains(where: { $0.id == id })
            else { return nil }
            let existingTitles = Set(sessions.map(\.title))
            let branched = source.clonedAsBranch(
                existingTitles: existingTitles,
                untitledFallback: L10n.t("untitledChat", locale: locale),
                branchSuffix: L10n.t("sessionBranchSuffix", locale: locale)
            )
            var inherited = [ImageMemoryNote]()
            if !NuwaUITestMode.isStressTestEnabled, source.messages.contains(where: { $0.files.contains(where: \.isImage) }) {
                flushPendingSave()
                let sourceNotes = try await persistedImageNotes(session: id, owner: "", character: nil)
                inherited = ImageMemoryNote.inherited(from: source, by: branched, notes: sourceNotes)
                guard !committingImport, !importingHistory, sessionIndex(for: id) != nil else { return nil }
            }
            if let role = studioStore.activeBinding(for: id) {
                let binding = try await studioStore.persistBinding(branched.id, from: role)
                guard !committingImport, !importingHistory, sessionIndex(for: id) != nil,
                      studioStore.activeBinding(for: id) == role else {
                    studioStore.discardUnusedBinding(binding)
                    return nil
                }
                studioStore.publishBinding(binding, consumePending: false)
            }
            if !inherited.isEmpty { pendingBranchImages[branched.id] = inherited }
            bumpSessionRevision(branched.id)
            sessions.insert(branched, at: 0)
            loadedSessionIds.insert(branched.id)
            rebuildSessionIndexMap()
            activeSessionId = branched.id
            listStore.sync(from: sessions)
            scheduleSave(immediate: true)
            showToast(
                L10n.t("sessionBranchedToast", locale: locale)
                    .replacingOccurrences(of: "{title}", with: branched.title)
            )
            return branched
        } catch {
            AppLogStore.shared.record(.error, source: "chat.branch", message: ClientDiagnostics.failure(error))
            showToast(L10n.t("sessionBranchFailedToast", locale: locale))
            return nil
        }
    }

    func deleteSession(_ id: UUID) { deleteSessions([id]) }

    func deleteSessions(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if deletingHistory {
            queuedDeletions.formUnion(ids)
            return
        }
        beginDeletion(ids: ids, clearAll: false)
    }

    func deleteAllSessions() {
        guard historyLoaded, !importingHistory, !committingImport else {
            showToast("正在更新对话，请稍后重试")
            return
        }
        beginDeletion(ids: Set(sessions.map(\.id)), clearAll: true)
    }

    /// 执行崩溃安全的会话删除事务：先停止目标会话的压缩与流式生成，在 SQLite 主库同一事务内删除会话记录并写入 `history_cleanup` 待清理清单，提交后再异步清理内存态、草稿、角色绑定、FTS 索引与无引用磁盘附件。
    private func beginDeletion(ids: Set<UUID>, clearAll: Bool) {
        guard historyLoaded, !committingImport, !importingHistory else { return }
        deletingHistory = true
        committingImport = true
        importingHistory = true
        if clearAll {
            titleTasks.cancelAll()
        } else {
            for id in ids { titleTasks.cancel(for: id) }
        }
        for id in ids { stopCompaction(id) }
        if let sid = streamingSessionId, ids.contains(sid) { stopGenerating() }
        searchBackfillTask?.cancel()
        searchBackfillTask = nil
        saveWorkItem?.cancel()
        saveWorkItem = nil
        saveToken = nil
        let draftsBefore = draftStore.drafts
        let targetURL = Self.storageURL
        var names = Set<String>()
        for session in sessions where session.hasLoadedMessages && (clearAll || ids.contains(session.id)) {
            for message in session.messages { names.formUnion(message.files.compactMap(\.localFileName)) }
        }
        for (key, draft) in draftsBefore where clearAll || UUID(uuidString: key).map(ids.contains) == true {
            names.formUnion(draft.attachments.compactMap { $0.file.localFileName })
        }
        let localNames = names
        Task { @MainActor in
            defer {
                committingImport = false
                importingHistory = false
                deletingHistory = false
                if saveDeferredByImport {
                    saveDeferredByImport = false
                    scheduleSave(immediate: true)
                }
                triggerSearchIndexBackfill()
                let queued = queuedDeletions.intersection(sessions.map(\.id))
                queuedDeletions.removeAll()
                if !queued.isEmpty { deleteSessions(queued) }
            }
            do {
                let work: HistoryCleanup
                if NuwaUITestMode.isStressTestEnabled {
                    work = HistoryCleanup(sessionIDs: ids, localFileNames: [], clearAll: clearAll)
                } else {
                    work = try await onPersistenceQueue { persistence in
                        try persistence.commitDeletion(
                            sessionIDs: ids, clearAll: clearAll, localFileNames: localNames, legacyURL: targetURL
                        )
                    }
                }
                let removed = work.sessionIDs
                if let current = activeSessionId, removed.contains(current) { activeSessionId = nil }
                sessions.removeAll { removed.contains($0.id) }
                loadedSessionIds.subtract(removed)
                sessionRevisions = sessionRevisions.filter { !removed.contains($0.key) }
                persistedRevisions = persistedRevisions.filter { !removed.contains($0.key) }
                manuallyRenamedSessions.subtract(removed)
                sessionsRequiring1M.subtract(removed)
                clearTimelineCache(keepingActive: false)
                rebuildSessionIndexMap()
                listStore.sync(from: sessions)
                draftStore.invalidateFileReads(for: removed, clearAll: clearAll)
                for (key, draft) in draftsBefore where clearAll || UUID(uuidString: key).map(removed.contains) == true {
                    if draftStore.drafts[key] == draft { draftStore.drafts.removeValue(forKey: key) }
                }
                studioStore.forgetSessions(removed)
                if !NuwaUITestMode.isStressTestEnabled {
                    pendingHistoryCleanup.append(work)
                    await retryHistoryCleanup()
                }
                if !clearAll { saveDeferredByImport = true }
                if clearAll, pendingHistoryCleanup.isEmpty { showToast("删除成功") }
            } catch {
                // The database transaction rolled back. Restore the cancelled save,
                // including unsaved metadata and any just-stopped assistant response.
                saveDeferredByImport = true
                showToast("对话删除失败，原对话和附件仍保留，请检查存储空间后重试")
            }
        }
    }

    func onPersistenceQueue<T: Sendable>(
        _ operation: @escaping @Sendable (ChatHistoryPersistence) throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.persistenceQueue.async {
                continuation.resume(with: Result { try operation(Self.persistence) })
            }
        }
    }

    /// 串行重放 `pendingHistoryCleanup` 与被丢弃的草稿附件集合，按“先角色绑定与搜索索引 -> 再核对全库与存活草稿引用后删物理文件 -> 最后向主库确认 `acknowledgeCleanup`”顺序推进。
    private func retryHistoryCleanup() async {
        guard !cleaningHistory, !committingImport, !NuwaUITestMode.isStressTestEnabled else { return }
        cleaningHistory = true
        defer {
            cleaningHistory = false
            let waiting = cleanupWaiters
            cleanupWaiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }
        let url = Self.storageURL
        let index = searchIndex
        while !pendingHistoryCleanup.isEmpty || !discardedDraftFiles.isEmpty {
            if !discardedDraftFiles.isEmpty {
                let discarded = discardedDraftFiles
                discardedDraftFiles.removeAll()
                do {
                    let cleanup = try await onPersistenceQueue {
                        try $0.commitDeletion(sessionIDs: [], clearAll: false, localFileNames: discarded, legacyURL: url)
                    }
                    pendingHistoryCleanup.append(cleanup)
                } catch {
                    discardedDraftFiles.formUnion(discarded)
                    showToast("草稿附件待清理，存储恢复后将重试")
                    return
                }
            }
            guard let work = pendingHistoryCleanup.first else { break }
            let removed = work.sessionIDs.subtracting(sessions.map(\.id))
            let clearAll = work.clearAll && sessions.isEmpty
            var remaining: [String] = []
            if clearAll || !removed.isEmpty {
                do { try await studioStore.removePersistedSessions(removed, clearAll: clearAll) }
                catch { remaining.append("角色记录") }
                do {
                    try await Task.detached(priority: .utility) {
                        try index.removeCommittedSessions(removed, clearAll: clearAll)
                    }.value
                } catch { remaining.append("搜索索引") }
            }
            if !work.localFileNames.isEmpty {
                do {
                    // A later import, branch, draft or unsaved edit can reuse the
                    // same file. Read disk first, then snapshot current live state.
                    var keep = try await onPersistenceQueue { try $0.referencedLocalFiles(legacyURL: url) }
                    for draft in draftStore.drafts.values {
                        keep.formUnion(draft.attachments.compactMap { $0.file.localFileName })
                    }
                    for session in sessions where session.hasLoadedMessages {
                        for message in session.messages { keep.formUnion(message.files.compactMap(\.localFileName)) }
                    }
                    let retained = keep
                    try await Task.detached(priority: .utility) {
                        try work.removeFiles(in: AttachmentStore.filesDirectory, preserving: retained)
                        AttachmentStore.purgeThumbnailCache()
                    }.value
                } catch { remaining.append("附件") }
            }
            if remaining.isEmpty {
                do {
                    try await onPersistenceQueue { try $0.acknowledgeCleanup(work.id, legacyURL: url) }
                    pendingHistoryCleanup.removeFirst()
                    continue
                } catch { remaining.append("清理状态") }
            }
            let prefix = work.sessionIDs.isEmpty && !work.clearAll ? "" : "对话已删除，"
            showToast("\(prefix)\(remaining.joined(separator: "、"))待清理，将在下次打开时重试")
            return
        }
    }

    /// 立即手动停止当前流式回复（及关联的自动压缩与导演子角色调用），将已收到的增量缓冲固化为 `.stopped` 状态并立即落盘。
    func stopGenerating() {
        guard isGenerating else { return }
        let targetSid = streamingSessionId ?? activeSessionId
        if let sid = targetSid {
            stopCompaction(sid)
        }
        let receivedReply = materializeLiveReply?() ?? liveReply.message
        let targetAid = streamingAssistantId
        let restoringRetry = targetAid.map { characterRetryOriginals[$0] != nil } ?? false
        generationID = nil
        if let targetAid { studioStore.stopInvocations(for: targetAid) }
        streamingSessionId = nil
        streamingAssistantId = nil
        activeTask?.cancel()
        activeTask = nil
        isGenerating = false
        if restoringRetry, let targetAid {
            restoreCharacterRetry(targetAid)
            liveReply.message = nil
            listStore.sync(from: sessions)
            scheduleSave(immediate: true)
            return
        }
        if let targetSid, let sIdx = sessionIndex(for: targetSid) {
            var session = sessions[sIdx]
            let streamingIndices = session.messages.indices.filter { session.messages[$0].isStreaming }
            for mIdx in streamingIndices {
                if let message = receivedReply,
                   message.id == session.messages[mIdx].id,
                   (targetAid == nil || message.id == targetAid) {
                    var merged = message
                    merged.parentId = session.messages[mIdx].parentId
                    merged.selectedChildId = session.messages[mIdx].selectedChildId
                    session.messages[mIdx] = merged
                }
                session.messages[mIdx].status = .stopped
            }
            if !streamingIndices.isEmpty {
                session.updatedAt = Date()
                bumpSessionRevision(session.id)
                sessions[sIdx] = session
                listStore.sync(from: sessions)
                scheduleSave(immediate: true)
            }
        }
        if liveReply.message != nil { liveReply.message = nil }
    }

    // MARK: - Branching Chat Actions (Send / Edit / Regenerate / Continue / Switch Version)

    private func warnIfOtherSessionGenerating(locale: AppLocale) -> Bool {
        guard isGenerating else { return false }
        if let streamSid = streamingSessionId, streamSid != activeSessionId {
            showToast(
                locale == .enUS
                    ? "Another chat is still generating in the background. Please wait or switch back to stop it."
                    : "原对话正在后台生成，请稍候完成或切回停止"
            )
        }
        return true
    }

    var activeSearchScope: WebSearchScope {
        let pending = activeSessionId == pendingSettingsSessionId && activeSession?.messages.isEmpty == true
            ? studioStore.pendingNewSessionBinding : nil
        return WebSearchScope(session: activeSessionId, binding: pending ?? studioStore.activeBinding(for: activeSessionId))
    }

    private func searchPlan(_ text: String, settings: SettingsStore) -> TurnSearchPlan? {
        do { return try settings.turnSearch(in: activeSearchScope, text: text) }
        catch {
            showToast(((error as? WebSearchError) ?? .configuration).message(english: settings.locale == .enUS))
            return nil
        }
    }

    private func requireResolvedRole(_ id: UUID?) -> Bool {
        guard studioStore.canResolveRole(for: id) else {
            studioStore.loadAsync()
            showToast("角色或项目绑定读取失败，请稍后重试")
            return false
        }
        return true
    }

    /// 发送当前活跃会话草稿的完整主入口：锁定渠道与角色绑定快照、调用 `AIClient.prepareDraft` 预上传/校验当轮附件、按需懒创建会话并持久化待绑定角色，校验期间上下文零篡改后正式消费草稿追加分支并发起流式生成。
    func sendCurrentDraft(settings: SettingsStore) {
        guard historyLoaded, activeSession?.hasLoadedMessages != false else { return }
        if warnIfOtherSessionGenerating(locale: settings.locale) { return }
        let targetId = activeSessionId
        guard draftStore.canSend(for: targetId, isBusy: importingHistory || isGenerating) else { return }
        guard requireResolvedRole(targetId) else { return }
        let original = draftStore.draft(for: targetId)
        let searchScope = activeSearchScope
        let searchGeneration = settings.searchGeneration
        guard let search = searchPlan(original.text, settings: settings) else { return }
        let newConversation = targetId == nil || (targetId == pendingSettingsSessionId && activeSession?.messages.isEmpty == true)
        if newConversation && !requireResolvedRole(nil) { return }
        let pending = newConversation ? studioStore.pendingNewSessionBinding : nil
        let originalBinding = studioStore.activeBinding(for: targetId)
        let context = AttachmentRequestContext(settings: settings)
        let secret = settings.activeSecret
        draftStore.preparingSend = true
        prepareDraftTask?.cancel()
        let ticket = UUID()
        prepareDraftTicket = ticket
        prepareDraftTask = Task { @MainActor in
            defer {
                if prepareDraftTicket == ticket {
                    prepareDraftTicket = nil
                    prepareDraftTask = nil
                    draftStore.preparingSend = false
                }
            }
            do {
                // With backups enabled, defer network preparation until the per-turn route is known.
                let prepared: DraftEntry
                if settings.chatQuotaOrder.count > 1 {
                    prepared = original
                } else {
                    prepared = try await AIClient.prepareDraft(original, context: context, secret: secret)
                }
                try Task.checkCancellation()
                @MainActor func isCurrent() -> Bool {
                    activeSessionId == targetId && !importingHistory && !isGenerating
                        && (targetId == nil || activeSession?.hasLoadedMessages == true)
                        && !draftStore.hasPendingFiles(for: targetId)
                        && draftStore.draft(for: targetId) == original
                        && AttachmentRequestContext(settings: settings) == context
                        && settings.searchGeneration == searchGeneration
                        && studioStore.canResolveRole(for: targetId)
                        && studioStore.activeBinding(for: targetId) == originalBinding
                        && (!newConversation || (studioStore.pendingNewSessionBinding == pending && studioStore.canResolveRole(for: nil)))
                }
                guard isCurrent() else {
                    showToast("草稿、对话或渠道已改变，请确认后重新发送")
                    return
                }
                let sid = targetId ?? UUID()
                if let pending {
                    let binding = try await studioStore.persistBinding(sid, from: pending)
                    guard isCurrent() else {
                        studioStore.discardUnusedBinding(binding)
                        showToast("草稿或角色已改变，请确认后重新发送")
                        return
                    }
                    studioStore.publishBinding(binding, consumePending: true)
                }
                if targetId == nil {
                    let isCharChat = pending?.mode == .characterChat
                    let title = isCharChat ? (studioStore.characterById(pending?.characterId)?.name ?? "") : ""
                    var fresh = ChatSession(id: sid, title: title)
                    if isCharChat { fresh.autoCompact = true }
                    sessions.insert(fresh, at: 0)
                    loadedSessionIds.insert(sid)
                    rebuildSessionIndexMap()
                    activeSessionId = sid
                }
                guard let index = sessionIndex(for: sid) else { return }
                try Task.checkCancellation()
                guard prepareDraftTicket == ticket else { return }
                _ = draftStore.consumeDraft(for: targetId)
                settings.moveSearchScope(from: searchScope, to: activeSearchScope)
                appendPreparedDraft(prepared, sessionId: sid, index: index, settings: settings, search: search)
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled || prepareDraftTicket != ticket { return }
                AppLogStore.shared.record(.warn, source: "chat.draft", message: ClientDiagnostics.failure(error))
                let detail = (error as? AttachmentDeliveryError)?.localizedDescription ?? "准备发送失败，请检查存储空间和网络"
                showToast("\(detail)。草稿已保留")
            }
        }
    }

    private func appendPreparedDraft(_ draft: DraftEntry, sessionId: UUID, index sIdx: Int, settings: SettingsStore,
                                     search: TurnSearchPlan) {
        let trimmed = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = draft.attachments.map(\.file)
        let visible = currentVisibleMessages(for: sIdx)
        let originalParentId = visible.last?.id
        var newMessages: [ChatMessage] = []
        if visible.isEmpty,
           let activeBind = studioStore.bindingsBySessionId[sessionId.uuidString],
           activeBind.mode == .characterChat,
           let greeting = studioStore.characterById(activeBind.characterId)?
            .openingGreeting.trimmingCharacters(in: .whitespacesAndNewlines),
           !greeting.isEmpty {
            let greetMsg = ChatMessage(
                role: .assistant,
                content: greeting,
                blocks: [.text(id: UUID(), text: greeting, citations: [], isTemplate: false)],
                status: .done
            )
            newMessages.append(greetMsg)
        }
        let userMsg = ChatMessage(role: .user, content: trimmed, files: files)
        let assistantMsg = ChatMessage(
            role: .assistant,
            content: "",
            status: .pending,
            thinkingEnabled: settings.thinkingEnabled,
            searchEnabled: search.enabled,
            latestReminder: settings.includeTimeContext
                ? LocationCatalog.createLatestReminder(locale: settings.locale, location: settings.location)
                : nil,
            model: settings.effectiveModel,
            billingSource: ReplyBilling.resolveBillingSource(settings)
        )
        newMessages.append(userMsg)
        newMessages.append(assistantMsg)

        sessions[sIdx].appendBranch(parentId: originalParentId, newMessages: newMessages)
        sessions[sIdx].updatedAt = Date()
        bumpSessionRevision(sessionId)
        listStore.sync(from: sessions)
        scheduleSave()
        ShareSuggestionDonor.donateUsage(mode: .chat)

        let historyForTurn = currentVisibleMessages(for: sIdx).dropLast(2)
        streamReply(
            sessionId: sessionId,
            assistantId: assistantMsg.id,
            history: Array(historyForTurn),
            question: userMsg,
            prefixReply: nil,
            latestReminder: assistantMsg.latestReminder,
            settings: settings,
            search: search,
            sourceDraft: draft
        )
    }

    /// 编辑已有用户消息并在原父节点下开辟新分支重新请求助手回复（完整保留原分支供版本切换器回看）。
    func editUserMessage(messageId: UUID, newContent: String, settings: SettingsStore) {
        let trimmed = newContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if warnIfOtherSessionGenerating(locale: settings.locale) { return }
        guard !importingHistory, !isGenerating,
              let sessionId = activeSessionId, requireResolvedRole(sessionId),
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId })
        else { return }

        let path = currentVisibleMessages(for: sIdx)
        guard let idx = path.firstIndex(where: { $0.id == messageId && $0.role == .user }) else { return }
        let original = path[idx]
        guard !trimmed.isEmpty || !original.files.isEmpty else { return }
        guard let search = searchPlan(trimmed, settings: settings) else { return }
        let history = Array(path.prefix(idx))

        let editedUser = ChatMessage(role: .user, content: trimmed, files: original.files)
        let assistantMsg = ChatMessage(
            role: .assistant,
            content: "",
            status: .pending,
            thinkingEnabled: settings.thinkingEnabled,
            searchEnabled: search.enabled,
            latestReminder: settings.includeTimeContext
                ? LocationCatalog.createLatestReminder(locale: settings.locale, location: settings.location)
                : nil,
            model: settings.effectiveModel,
            billingSource: ReplyBilling.resolveBillingSource(settings)
        )

        let targetParentId: UUID? = idx == 0 ? nil : path[idx - 1].id
        sessions[sIdx].appendBranch(parentId: targetParentId, newMessages: [editedUser, assistantMsg])
        sessions[sIdx].updatedAt = Date()
        bumpSessionRevision(sessionId)
        listStore.sync(from: sessions)
        scheduleSave()

        streamReply(
            sessionId: sessionId,
            assistantId: assistantMsg.id,
            history: history,
            question: editedUser,
            prefixReply: nil,
            latestReminder: assistantMsg.latestReminder,
            settings: settings, search: search
        )
    }

    private func replyEditIndex(session: UUID, message: UUID) throws -> Int {
        guard session == activeSessionId, let index = activeSessionIndex, sessions[index].hasLoadedMessages,
              studioStore.canResolveRole(for: session), studioStore.activeBinding(for: session)?.mode != .creationSession,
              studioStore.invocationsByMessageId[message.uuidString]?.isEmpty != false else { throw ReplyEditError.changed }
        guard !importingHistory, !committingImport, !isActiveSessionGenerating, !draftStore.preparingSend,
              compactionTasks[session] == nil, !deletingHistory,
              !studioStore.isCharacterSession(session) || studioStore.extractingMemoryCharacterId == nil
        else { throw ReplyEditError.busy }
        return index
    }

    func replyEditDraft(session: UUID, message: UUID) throws -> ReplyEditDraft {
        let index = try replyEditIndex(session: session, message: message)
        return try sessions[index].replyEditDraft(message, character: studioStore.isCharacterSession(session))
    }

    func saveReplyEdit(_ draft: ReplyEditDraft, replacement: String?) throws {
        let index = try replyEditIndex(session: draft.session, message: draft.id)
        guard draft.character == studioStore.isCharacterSession(draft.session) else { throw ReplyEditError.changed }
        try sessions[index].saveReplyEdit(draft, replacement: replacement)
        studioStore.cancelAutomaticMemoryExtraction(for: draft.session)
        fixedRules.cancel(draft.session)
        bumpSessionRevision(draft.session)
        listStore.sync(from: sessions)
        scheduleSave(immediate: true)
    }

    /// 针对同一条用户提问重新生成回答。普通会话挂兄弟分支；角色单聊的末条回复原地替换，失败前保留原文。
    func regenerateReply(messageId: UUID? = nil, settings: SettingsStore) {
        if warnIfOtherSessionGenerating(locale: settings.locale) { return }
        guard !importingHistory, !isGenerating,
              let sessionId = activeSessionId, requireResolvedRole(sessionId),
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId })
        else { return }

        let path = currentVisibleMessages(for: sIdx)
        let targetIdx: Int
        if let messageId {
            guard let found = path.firstIndex(where: { $0.id == messageId }) else { return }
            targetIdx = found
        } else {
            targetIdx = path.count - 1
        }
        guard targetIdx >= 1,
              path[targetIdx].role == .assistant,
              path[targetIdx - 1].role == .user
        else { return }

        let question = path[targetIdx - 1]
        guard let search = searchPlan(question.content, settings: settings) else { return }
        let history = Array(path.prefix(targetIdx - 1))
        let assistantMsg = ChatMessage(
            role: .assistant,
            content: "",
            status: .pending,
            thinkingEnabled: settings.thinkingEnabled,
            searchEnabled: search.enabled,
            latestReminder: settings.includeTimeContext
                ? LocationCatalog.createLatestReminder(locale: settings.locale, location: settings.location)
                : nil,
            model: settings.effectiveModel,
            billingSource: ReplyBilling.resolveBillingSource(settings)
        )

        let characterSession = studioStore.isCharacterSession(sessionId)
        if characterSession {
            guard path[targetIdx].parentId != nil, targetIdx == path.count - 1 else { return }
            let original = path[targetIdx]
            guard !original.isStreaming, characterRetryOriginals[original.id] == nil else { return }
            characterRetryOriginals[original.id] = original
            guard let mIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == original.id }) else {
                characterRetryOriginals.removeValue(forKey: original.id)
                return
            }
            var draft = assistantMsg.reidentified(as: original.id)
            draft.parentId = original.parentId
            draft.selectedChildId = original.selectedChildId
            sessions[sIdx].messages[mIdx] = draft
            sessions[sIdx].updatedAt = Date()
            bumpSessionRevision(sessionId)
            listStore.sync(from: sessions)
            scheduleSave()
            streamReply(
                sessionId: sessionId,
                assistantId: original.id,
                history: history,
                question: question,
                prefixReply: nil,
                latestReminder: draft.latestReminder,
                settings: settings, search: search
            )
            return
        }

        sessions[sIdx].appendBranch(parentId: question.id, newMessages: [assistantMsg])
        sessions[sIdx].updatedAt = Date()
        bumpSessionRevision(sessionId)
        listStore.sync(from: sessions)
        scheduleSave()

        streamReply(
            sessionId: sessionId,
            assistantId: assistantMsg.id,
            history: history,
            question: question,
            prefixReply: nil,
            latestReminder: assistantMsg.latestReminder,
            settings: settings, search: search
        )
    }

    /// 对末尾被停止、因 `max_tokens` 截断或中途断流报错的助手消息发起原位前缀续写（`prefixReply`）。
    func continueReply(messageId: UUID, settings: SettingsStore) {
        if warnIfOtherSessionGenerating(locale: settings.locale) { return }
        guard !importingHistory, !isGenerating,
              let sessionId = activeSessionId, requireResolvedRole(sessionId),
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId })
        else { return }

        let path = currentVisibleMessages(for: sIdx)
        guard let idx = path.firstIndex(where: { $0.id == messageId }),
              idx == path.count - 1,
              idx >= 1,
              path[idx].canContinueReply,
              path[idx - 1].role == .user
        else { return }

        let prefixSnapshot = path[idx]
        let search: TurnSearchPlan
        if let previous = prefixSnapshot.existingSearchReference { search = .reuse(previous) }
        else {
            search = prefixSnapshot.searchEnabled && settings.searchProvider == .native
                && settings.searchIsOn(in: activeSearchScope) ? .native : .off
        }
        let question = path[idx - 1]
        let history = Array(path.prefix(idx - 1))

        if let mIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == messageId }) {
            sessions[sIdx].messages[mIdx].status = .streaming
            sessions[sIdx].messages[mIdx].stopReason = nil
            sessions[sIdx].messages[mIdx].errorMessage = nil
            bumpSessionRevision(sessionId)
        }
        scheduleSave()

        streamReply(
            sessionId: sessionId,
            assistantId: messageId,
            history: history,
            question: question,
            prefixReply: prefixSnapshot,
            latestReminder: settings.includeTimeContext ? prefixSnapshot.latestReminder : nil,
            settings: settings, search: search
        )
    }

    /// 在当前活跃会话的兄弟分支间切换可见路径版本。
    func selectVersion(messageId: UUID) {
        guard !committingImport, !isActiveSessionGenerating,
              let sessionId = activeSessionId,
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId })
        else { return }
        fixedRules.cancel(sessionId)
        sessions[sIdx].selectVersion(messageId: messageId)
        bumpSessionRevision(sessionId)
        scheduleSave()
    }

    /// 删除指定兄弟分支及其全部子孙消息，自动切换到相邻保留分支并安全回收孤立本地附件。
    func deleteBranch(messageId: UUID, locale: AppLocale = .zhCN) {
        guard !committingImport, !isActiveSessionGenerating,
              let sessionId = activeSessionId,
              compactingProgress[sessionId] == nil,
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId })
        else { return }
        let beforeCount = sessions[sIdx].messages.count
        fixedRules.cancel(sessionId)
        let orphans = sessions[sIdx].deleteBranch(targetMessageId: messageId)
        guard sessions[sIdx].messages.count < beforeCount else { return }
        sessions[sIdx].updatedAt = Date()
        bumpSessionRevision(sessionId)
        listStore.sync(from: sessions)
        scheduleSave()
        if !orphans.isEmpty {
            discardedDraftFiles.formUnion(orphans)
            Task { await retryHistoryCleanup() }
        }
        showToast(locale == .enUS ? "Branch deleted" : "已删除当前分支")
    }

    /// 仅保留指定兄弟分支（及其后代），批量裁剪同级所有其余冗余分支并安全回收孤立本地附件。
    func pruneOtherBranches(keeping messageId: UUID, locale: AppLocale = .zhCN) {
        guard !committingImport, !isActiveSessionGenerating,
              let sessionId = activeSessionId,
              compactingProgress[sessionId] == nil,
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId })
        else { return }
        let beforeCount = sessions[sIdx].messages.count
        fixedRules.cancel(sessionId)
        let orphans = sessions[sIdx].pruneOtherBranches(keeping: messageId)
        guard sessions[sIdx].messages.count < beforeCount else { return }
        sessions[sIdx].updatedAt = Date()
        bumpSessionRevision(sessionId)
        listStore.sync(from: sessions)
        scheduleSave()
        if !orphans.isEmpty {
            discardedDraftFiles.formUnion(orphans)
            Task { await retryHistoryCleanup() }
        }
        showToast(locale == .enUS ? "Other branches removed" : "已清理多余分支")
    }

    // MARK: - Attachment Preparation & Re-upload Recovery

    private func saveServerIds(
        sessionId: UUID, messages: Set<UUID>, map: [AttachmentUploadKey: String], scope: String
    ) {
        guard !Task.isCancelled, !map.isEmpty, let s = sessionIndex(for: sessionId) else { return }
        for i in sessions[s].messages.indices {
            let message = sessions[s].messages[i]
            guard messages.contains(message.id), message.role == .user, !message.files.isEmpty else { continue }
            sessions[s].messages[i] = AttachmentUploadKey.applying(map, scope: scope, to: message)
        }
        bumpSessionRevision(sessionId)
        scheduleSave()
    }

    /// 发送前准备请求关联的当轮与历史附件：严格校验并确保当轮附件具备同作用域 `serverId`（或可内联），再按自近向远顺序尽力补齐投影历史与压缩保留附件的远端引用（遇到 401/402 立即熔断短路）。
    private func prepareFilesForRequest(
        sessionId: UUID,
        history: [ChatMessage],
        question: ChatMessage,
        settings: SettingsStore,
        route: ChatQuotaRoute,
        imageMemory: ImageMemoryPlan?
    ) async throws -> (history: [ChatMessage], question: ChatMessage) {
        let secret = route.secret
        let useAccount = route.context.useAccount
        let apiProtocol = route.context.apiProtocol
        let isOpenAIMode = !useAccount && apiProtocol == .openai
        let baseUrl = route.context.baseURL
        let context = route.context
        let currentScope = context.scope
        @MainActor func verifyRoute() throws {
            guard route.current(settings) else {
                throw AttachmentDeliveryError(fileName: question.files.first?.name ?? "本轮", reason: "当前渠道已改变，请确认后重新发送")
            }
        }
        let openAICap = isOpenAIMode ? AIClient.openAIFileCapability(for: baseUrl) : .unknown

        let liveById: [UUID: ChatMessage]
        if let s = sessions.first(where: { $0.id == sessionId }) {
            liveById = Dictionary(s.messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        } else {
            liveById = [:]
        }
        let liveQuestion = liveById[question.id] ?? question
        let updatedHistory = history.map { liveById[$0.id] ?? $0 }
        let liveHistory = ImageMemoryPlan.excluding(imageMemory?.blocked ?? [], from: updatedHistory)

        if !useAccount && apiProtocol == .gemini {
            // Google Gemini 原生协议通过 inlineData / 纯文本内联发送附件，无需走 /files 上传
            return (liveHistory, liveQuestion)
        }

        if isOpenAIMode && openAICap == .unsupported {
            if let blocked = liveQuestion.files.first(where: { !$0.isImage && !AIClient.canInlineTextFile(name: $0.name, size: $0.size) }) {
                throw AttachmentDeliveryError(fileName: blocked.name, reason: "当前渠道不支持该文件，请切换渠道或移除附件")
            }
            return (liveHistory, liveQuestion)
        }

        var uploadedMap: [AttachmentUploadKey: String] = [:]

        for file in liveQuestion.files {
            if file.size > 0 {
                try context.policy.validateForDelivery(name: file.name, isImage: file.isImage, bytes: file.size)
            }
            if AIClient.isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: currentScope) {
                continue
            }
            if AIClient.shouldPrepareAttachmentLocally(file, in: context) {
                continue
            }
            try Task.checkCancellation()
            try verifyRoute()
            do {
                uploadedMap[AttachmentUploadKey(file)] = try await AIClient.uploadStoredFile(file, context: context, secret: secret)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw error
                }
                if isOpenAIMode && AIClient.isOpenAIFilesEndpointUnsupportedError(error) {
                    AIClient.setOpenAIFileCapability(.unsupported, for: baseUrl)
                    if file.isImage || AIClient.canInlineTextFile(name: file.name, size: file.size) {
                        continue
                    }
                    throw AttachmentDeliveryError(fileName: file.name, reason: "当前渠道不支持该文件，请切换渠道或移除附件")
                }
                if context.isStandardAnthropicProxy && AIClient.isOpenAIFilesEndpointUnsupportedError(error) {
                    if file.isImage || AIClient.canInlineAnthropicProxyDocument(file) {
                        continue
                    }
                    throw AttachmentDeliveryError(fileName: file.name, reason: AIClient.anthropicProxyFilesUnsupportedReason)
                }
                if error is AttachmentDeliveryError { throw error }
                if route.automatic, let failure = error as? URLError, ChatQuotaAttempt.definitelyUnsent(failure.code) {
                    throw QuotaUnavailable.notSent
                }
                if route.automatic, ChatQuotaAttempt().canAdvance(error, hasNext: true) { throw error }
                throw AttachmentDeliveryError(fileName: file.name, reason: "上传失败，请确认当前渠道和网络后重试")
            }
        }

        let latestCap = isOpenAIMode ? AIClient.openAIFileCapability(for: baseUrl) : .deepseekFlat
        let activeCompactions = sessions.first(where: { $0.id == sessionId })?.compactions
        let namedOnly = isOpenAIMode && latestCap == .unknown
        if latestCap != .unsupported && (!namedOnly || liveHistory.contains(where: { !$0.files.isEmpty })) {
            let (projectedHistory, requestedDocument) = await ContextCompaction.deliveryProjection(
                history: liveHistory,
                compactions: activeCompactions,
                request: DocumentRecall(query: liveQuestion.content, context: context,
                                        preparingUpload: true, currentFiles: liveQuestion.files),
                imageMemory: imageMemory, fixedMemories: session(withId: sessionId)?.fixedMemories ?? []
            )
            try Task.checkCancellation()
            try verifyRoute()
            var imageBudget = max(0, AIClient.maxRequestImages - liveQuestion.files.filter(\.isImage).count)
            var anthropicProxyFilesUnsupported = false
            for item in projectedHistory.reversed() {
                let itemFiles: [FileAttachment]
                switch item {
                case .round(let msg, _):
                    itemFiles = msg.files
                case .compaction(_, let carriedFiles):
                    itemFiles = carriedFiles
                }
                for file in itemFiles.reversed() {
                    // Unknown OpenAI-compatible routes only probe a specifically requested
                    // non-inline document, never unrelated history or photos.
                    if namedOnly && (requestedDocument != file || AIClient.readInlineTextFile(for: file) != nil) {
                        continue
                    }
                    if isOpenAIMode && AIClient.openAIFileCapability(for: baseUrl) == .unsupported {
                        break
                    }
                    if file.isImage {
                        if imageBudget <= 0 { continue }
                        imageBudget -= 1
                    }
                    if isOpenAIMode, imageMemory?.hits.contains(where: {
                        $0.row.external && $0.file.id == file.id && $0.file.localFileName == file.localFileName
                    }) == true { continue }
                    if AIClient.shouldPrepareAttachmentLocally(file, in: context) {
                        continue
                    }
                    if anthropicProxyFilesUnsupported {
                        continue
                    }
                    guard !AIClient.isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: currentScope),
                          uploadedMap[AttachmentUploadKey(file)] == nil
                    else { continue }
                    try Task.checkCancellation()
                    try verifyRoute()
                    do {
                        uploadedMap[AttachmentUploadKey(file)] = try await AIClient.uploadStoredFile(file, context: context, secret: secret)
                    } catch AIClientError.httpError(let code, let msg) where code == 401 || code == 402 {
                        // 余额不足（402）或鉴权失效（401）立即短路，避免几十张历史图连打 /files 402
                        throw AIClientError.httpError(code, msg)
                    } catch {
                        if context.isStandardAnthropicProxy && AIClient.isOpenAIFilesEndpointUnsupportedError(error) {
                            anthropicProxyFilesUnsupported = true
                        }
                        // 单张历史附件失败跳过，不影响本轮消息
                    }
                }
            }
        }

        try Task.checkCancellation()
        try verifyRoute()
        guard !uploadedMap.isEmpty else { return (liveHistory, liveQuestion) }
        let allowed = Set(liveHistory.map(\.id) + [liveQuestion.id])
        saveServerIds(sessionId: sessionId, messages: allowed, map: uploadedMap, scope: currentScope)
        func update(_ message: ChatMessage) -> ChatMessage {
            AttachmentUploadKey.applying(uploadedMap, scope: currentScope, to: message)
        }
        return (liveHistory.map(update), update(liveQuestion))
    }

    /// Refresh only files that reached the wire. Do not rerun the normal history
    /// uploader, which could also pick up unrelated or previously omitted files.
    private func refreshSentFiles(
        _ targetIDs: Set<String>, in prepared: (history: [ChatMessage], question: ChatMessage),
        sessionId: UUID, context: AttachmentRequestContext, secret: String, settings: SettingsStore,
        route: ChatQuotaRoute, imageMemory: ImageMemoryPlan?, originalDocumentQuery: String? = nil
    ) async throws -> (history: [ChatMessage], question: ChatMessage)? {
        guard let idx = sessionIndex(for: sessionId) else { return nil }
        let (projected, _) = await ContextCompaction.deliveryProjection(
            history: prepared.history,
            compactions: sessions[idx].compactions,
            request: DocumentRecall(query: originalDocumentQuery ?? prepared.question.content,
                                    context: context, currentFiles: prepared.question.files),
            imageMemory: imageMemory, fixedMemories: sessions[idx].fixedMemories ?? []
        )
        try Task.checkCancellation()
        guard route.current(settings), sessionIndex(for: sessionId) != nil else { return nil }
        // External references belong to a temporary upload, never rewrite them in either transcript.
        if imageMemory?.hits.contains(where: { $0.row.external && targetIDs.contains($0.file.serverId ?? "") }) == true {
            return nil
        }
        let historyFiles = projected.flatMap { item -> [FileAttachment] in
            switch item {
            case .round(let q, _): return q.files
            case .compaction(_, let files): return files
            }
        }
        let candidates = AttachmentRecovery.candidates(
            targetIDs: targetIDs, projectedFiles: prepared.question.files + historyFiles, scope: context.scope
        ) { file in
            guard let url = AttachmentStore.localURL(for: file) else { return false }
            return FileManager.default.isReadableFile(atPath: url.path)
        }
        guard !candidates.isEmpty else { return nil }
        var replacements: [AttachmentUploadKey: String] = [:]
        for file in candidates {
            try Task.checkCancellation()
            guard route.current(settings) else { return nil }
            let fresh = try await AIClient.uploadStoredFile(file, context: context, secret: secret)
            guard AttachmentRecovery.changesReference(fresh, replacing: file) else { return nil }
            for reference in prepared.question.files + historyFiles
            where reference.serverId == file.serverId && reference.serverIdScope == context.scope
                && reference.localFileName == file.localFileName {
                replacements[AttachmentUploadKey(reference)] = fresh
            }
        }
        try Task.checkCancellation()
        guard route.current(settings), sessionIndex(for: sessionId) != nil else { return nil }
        func replace(_ message: ChatMessage) -> ChatMessage {
            AttachmentUploadKey.applying(replacements, scope: context.scope, to: message)
        }
        let allowedIDs = Set(prepared.history.map(\.id) + [prepared.question.id])
        saveServerIds(sessionId: sessionId, messages: allowedIDs, map: replacements, scope: context.scope)
        AppLogStore.shared.record(.info, source: "chat.files", message: "refreshed=\(candidates.count)")
        return (prepared.history.map(replace), replace(prepared.question))
    }

    // MARK: - 30fps Coalesced Streaming Reducer (Zero UI Jank!)

    private func reportOmittedHistory(_ count: Int, in sessionId: UUID, locale: AppLocale) {
        AppLogStore.shared.record(.warn, source: "chat.files", message: "history_omitted=\(count)")
        if activeSessionId == sessionId {
            showToast(locale == .enUS
                ? "\(count) earlier attachments were unavailable or over the request limit."
                : "有 \(count) 个历史附件不可用或超出预算，本次未随原文发送")
        }
    }

    /// 核心多协议流式生成与自愈状态机：串联附件预备、发送前自动压缩、0ms 本地历史记忆唤醒、1v1 角色/群像导演分流、32K->1M 模式自动切换、自适应步长平滑显示队列、每 1.5~3s 流式中途落盘检查点、参数/过期文件/历史坏图透明重试以及结束后的自动记忆提炼与语音朗读。
    private func streamReply(
        sessionId: UUID,
        assistantId: UUID,
        history: [ChatMessage],
        question: ChatMessage,
        prefixReply: ChatMessage?,
        latestReminder: String?,
        settings: SettingsStore,
        search: TurnSearchPlan,
        sourceDraft: DraftEntry? = nil
    ) {
        let generation = UUID()
        generationID = generation
        isGenerating = true
        manuallyRenamedSessions.remove(sessionId)

        let useAccount = settings.isUsingDeepSeekAccount
        let apiProtocol = settings.effectiveProtocol
        let baseUrl = settings.effectiveBaseUrl
        let secret = settings.activeSecret
        let routes = settings.quotaRoutes()
        let expectedRole = studioStore.activeBinding(for: sessionId)
        let customSystemPrompt = settings.systemPrompt
        let thinkingEnabled = prefixReply?.thinkingEnabled ?? settings.thinkingEnabled
        let searchEnabled = search.nativeEnabled
        let searchGeneration = settings.searchGeneration
        let allowAutomaticLinkReading = expectedRole == nil && settings.searchProvider == .native
        let firstUserForTitle: ChatMessage = sessions.first(where: { $0.id == sessionId })?.messages.first(where: { $0.role == .user }) ?? question
        let questionForTitle = ChatTitleGenerator.questionSummary(firstUserForTitle)
        let provisionalTitle = ChatTitleGenerator.provisionalTitle(questionForTitle, fallback: "新对话")
        let initialWantsTitle: Bool = {
            guard let target = sessions.first(where: { $0.id == sessionId }) else { return true }
            return ChatTitleGenerator.isProvisionalTitle(target.title, firstUserMessage: firstUserForTitle)
        }()
        let initialRequestAiTitle = initialWantsTitle && settings.effectiveAutoGenerateTitle && !studioStore.isCharacterSession(sessionId)

        if NuwaUITestMode.isStressTestEnabled {
            runSimulatedStressStream(
                sessionId: sessionId,
                assistantId: assistantId,
                question: question,
                thinkingEnabled: thinkingEnabled
            )
            return
        }

        let parallelTitleLaunched = search.independentProvider == nil && routes.count == 1
            && initialRequestAiTitle && !useAccount && !questionForTitle.isEmpty
        if parallelTitleLaunched {
            scheduleParallelTitleGeneration(
                sessionId: sessionId,
                provisionalTitle: provisionalTitle,
                settings: settings,
                useAccount: useAccount,
                apiProtocol: apiProtocol,
                baseUrl: baseUrl,
                secret: secret,
                model: settings.effectiveModel(thinkingEnabled: false),
                question: questionForTitle
            )
        }

        streamingSessionId = sessionId
        streamingAssistantId = assistantId

        activeTask = Task {
            beginNetworkKeepAlive()
            defer { endNetworkKeepAlive() }
            // Resolve once, before entering the model retry loop. A failure here must
            // never be interpreted as a model quota or capability failure.
            let searchReference: SearchReference?
            do {
                if case .independent(let profile, let query) = search {
                    guard generationID == generation, !Task.isCancelled,
                          settings.searchGeneration == searchGeneration,
                          routes.first?.current(settings) == true, settings.hasChatCredential,
                          studioStore.activeBinding(for: sessionId) == expectedRole,
                          var pending = session(withId: sessionId)?.messages.first(where: { $0.id == assistantId })
                    else { throw WebSearchError.changed }
                    pending.blocks = [SearchReference.pending(provider: profile.provider, query: query)]
                    liveReply.revision &+= 1
                    liveReply.message = pending
                }
                searchReference = try await search.resolve()
                guard generationID == generation, !Task.isCancelled else { return }
                if let searchReference, prefixReply == nil {
                    guard settings.searchGeneration == searchGeneration, let s = sessionIndex(for: sessionId),
                          let m = sessions[s].messages.firstIndex(where: { $0.id == assistantId }) else {
                        throw WebSearchError.changed
                    }
                    sessions[s].messages[m].blocks = searchReference.blocks
                    liveReply.revision &+= 1
                    liveReply.message = sessions[s].messages[m]
                    bumpSessionRevision(sessionId)
                }
            } catch {
                guard generationID == generation else { return }
                let en = settings.locale == .enUS
                let service = search.independentProvider?.label(english: en) ?? (en ? "Search" : "搜索")
                let reason = ((error as? WebSearchError) ?? .failed).message(english: en)
                let hint = en ? "Turn off Search to retry without web results." : "本轮已停止，可关闭智能搜索后重试。"
                setStreamError(sessionId: sessionId, assistantId: assistantId, message: "\(service) · \(reason) \(hint)")
                finishStream()
                return
            }
            let supportsReplyHaptics = UIDevice.current.userInterfaceIdiom == .phone
            var lastReplyHaptic: TimeInterval?
            var replyHaptics: UIImpactFeedbackGenerator?
            var omitExtendedFor1M = !searchEnabled && sessionsRequiring1M.contains(sessionId)
            var recovery = StreamRecovery(maxRetries: 79, rememberCapabilities: true)
            var cachedPrepared: (history: [ChatMessage], question: ChatMessage)?
            var cachedRecalled: RecalledMemoryResult?
            var didPreSendPrepare = false
            var routeIndex = 0
            var attempt = ChatQuotaAttempt()
            var cachedImageMemory: ImageMemoryPlan?
            let temporaryImages = TemporaryImageUploads()
            defer { temporaryImages.release() }

            while true {
                guard generationID == generation else { return }
                guard routes.indices.contains(routeIndex), routes[routeIndex].current(settings) else {
                    if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                    setStreamError(sessionId: sessionId, assistantId: assistantId, message: "当前渠道已切换，请确认后重新发送")
                    break
                }
                let route = routes[routeIndex]
                let hasNextQuota = routeIndex + 1 < routes.count
                let attachmentContext = route.context
                let useAccount = attachmentContext.useAccount
                let apiProtocol = attachmentContext.apiProtocol
                let baseUrl = attachmentContext.baseURL
                let secret = route.secret
                let model = attachmentContext.model
                let isOpenAIMode = attachmentContext.isOpenAI
                var receivedContent = false
                var working: ChatMessage?
                var submitted: AIClient.StreamParams?
                let next = recovery.pending
                let currentOpenAIFileStyle: OpenAIFileBlockStyle = next?.openAIFileBlockStyle
                    ?? (AIClient.openAIFileCapability(for: baseUrl) == .openaiNested ? .openaiNested : .deepseekFlat)
                let activeOpenAISearchMode: OpenAISearchMode = (isOpenAIMode && searchEnabled && !omitExtendedFor1M)
                    ? (next?.openAISearchMode ?? AIClient.openAISearchMode(for: baseUrl, model: model))
                    : .none
                let activeOpenAIIncludeThinking = next?.openAIIncludeThinking
                    ?? (isOpenAIMode && AIClient.shouldIncludeOpenAIThinking(for: baseUrl, model: model))
                do {
                    if secret.isEmpty {
                        if route.mode == .rankaiFree && hasNextQuota { throw QuotaUnavailable.managedKey }
                        throw AIClientError.missingConfiguration
                    }
                    var prepared = cachedPrepared ?? (history: history, question: question)
                    if !didPreSendPrepare {
                        didPreSendPrepare = true
                        if prefixReply == nil {
                            let currentSession = sessions.first(where: { $0.id == sessionId })
                            let initialCompactions = currentSession?.compactions
                            let isCharBound = studioStore.bindingsBySessionId[sessionId.uuidString]?.mode == .characterChat
                            let autoCompactEnabled = settings.shouldAutoCompact(currentSession, character: isCharBound)
                            if autoCompactEnabled,
                               ContextCompaction.selectCompactionTarget(
                                   visibleMessages: prepared.history,
                                   compactions: initialCompactions,
                                   source: .auto,
                                   compactionsUpdatedAt: currentSession?.compactionsUpdatedAt
                               ) != nil {
                                if isCharBound {
                                    studioStore.maybeAutoExtractCharacterMemories(
                                        sessionId: sessionId,
                                        messages: prepared.history,
                                        settings: settings,
                                        force: true,
                                        onToast: { [weak self] in self?.showToast($0) }
                                    )
                                }
                                let outcome = await compactSession(
                                    sessionId,
                                    source: .auto,
                                    settings: settings,
                                    historyOverride: prepared.history
                                )
                                guard generationID == generation, !Task.isCancelled else { return }
                                if outcome.status == .success, outcome.hasAttachmentLimits {
                                    showToast(L10n.t("compactionAttachmentLimits", locale: settings.locale))
                                } else if outcome.status == .failed {
                                    let reason = outcome.errorMessage ?? L10n.t("compactMemoryFailed", locale: settings.locale)
                                    showToast(
                                        L10n.t("compactMemoryFailedDetail", locale: settings.locale)
                                            .replacingOccurrences(of: "{reason}", with: reason)
                                    )
                                } else if outcome.status == .partial {
                                    let reason = outcome.errorMessage ?? L10n.t("compactMemoryFailed", locale: settings.locale)
                                    showToast(
                                        L10n.t("compactMemoryPartial", locale: settings.locale)
                                            .replacingOccurrences(of: "{succeeded}", with: String(outcome.succeeded))
                                            .replacingOccurrences(of: "{total}", with: String(outcome.total))
                                            .replacingOccurrences(of: "{reason}", with: reason)
                                    )
                                }
                            }
                        }
                    }
                    if cachedPrepared == nil {
                        let latestCompactions = session(withId: sessionId)?.compactions
                        let catalog = try await imageCatalog(session: sessionId, history: history, question: question,
                            settings: settings, includeShared: routeIndex == 0 && prefixReply == nil)
                        guard generationID == generation, route.current(settings) else { throw CancellationError() }
                        let safeHistory = ImageMemoryPlan.excluding(catalog.blocked, from: history)
                        let lookup = await Task.detached(priority: .userInitiated) {
                            ImageMemory.lookup(catalog, history: safeHistory, compactions: latestCompactions,
                                question: question, context: attachmentContext, continuing: prefixReply != nil)
                        }.value
                        guard generationID == generation, route.current(settings) else { throw CancellationError() }
                        var imagePlan = lookup.plan
                        if var plan = imagePlan {
                            for i in plan.hits.indices where plan.hits[i].row.external {
                                try await verifySharedImage(plan.hits[i].row, session: sessionId, settings: settings)
                                guard route.current(settings) else { throw CancellationError() }
                                plan.hits[i].file = try await temporaryImages.prepare(plan.hits[i].row.file, route: route)
                            }
                            imagePlan = plan
                        }
                        cachedImageMemory = imagePlan
                        cachedRecalled = lookup.text
                        if let notice = lookup.notice, activeSessionId == sessionId {
                            showToast(notice.text(english: settings.locale == .enUS))
                        }
                        if let sIdx = sessionIndex(for: sessionId),
                           let mIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == assistantId }) {
                            let numbers = Array(Set((lookup.text?.roundNumbers ?? []) + lookup.rounds)).sorted()
                            if !numbers.isEmpty || lookup.text != nil {
                                sessions[sIdx].messages[mIdx].recalledMemory = RecalledMemory(
                                    roundNumbers: numbers, spanTitles: lookup.text?.spanTitles ?? [],
                                    blockText: lookup.text?.blockText)
                            }
                            if prefixReply == nil {
                                sessions[sIdx].messages[mIdx].model = model
                                sessions[sIdx].messages[mIdx].billingSource = route.billingSource
                            }
                            bumpSessionRevision(sessionId)
                            scheduleSave()
                        }
                        prepared = try await prepareFilesForRequest(sessionId: sessionId, history: safeHistory,
                            question: question, settings: settings, route: route, imageMemory: imagePlan)
                        guard generationID == generation, route.current(settings) else { throw CancellationError() }
                        cachedPrepared = prepared
                    }

                    let latestSessionForStats = sessions.first(where: { $0.id == sessionId })
                    let sessionCompactions = latestSessionForStats?.compactions
                    var requestQuestion = prepared.question
                    if let recalled = cachedRecalled {
                        requestQuestion.content = requestQuestion.content.isEmpty
                            ? recalled.blockText
                            : "\(recalled.blockText)\n\n\(requestQuestion.content)"
                    }

                    // Character Studio & Creation Project Knowledge Orchestration
                    guard studioStore.activeBinding(for: sessionId) == expectedRole,
                          expectedRole == nil || studioStore.canResolveRole(for: sessionId) else {
                        if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                        setStreamError(sessionId: sessionId, assistantId: assistantId, message: "角色或项目已改变，请确认后重新发送")
                        break
                    }
                    var effectiveSystemPrompt = customSystemPrompt
                    if let roleBinding = studioStore.bindingsBySessionId[sessionId.uuidString] {
                        let boundGroup = studioStore.groupById(roleBinding.groupId)
                        let groupLore = boundGroup.flatMap { studioStore.worldbookByGroupId[$0.id] } ?? []
                        let recentTailText = prepared.history.suffix(4).map {
                            let ft = $0.fullTextContent
                            return ft.isEmpty ? $0.content : ft
                        }.joined(separator: "\n")

                        switch roleBinding.mode {
                        case .characterChat:
                            if let charCard = studioStore.characterById(roleBinding.characterId) {
                                let charLore: [WorldbookEntry]
                                if boundGroup != nil {
                                    charLore = groupLore
                                } else {
                                    charLore = studioStore.creationGroups
                                        .filter { $0.characterIds.contains(charCard.id) }
                                        .flatMap { studioStore.worldbookByGroupId[$0.id] ?? [] }
                                }
                                let db = studioStore.knowledgeDb
                                let qStr = prepared.question.content
                                let retrieval = await Task.detached(priority: .userInitiated) {
                                    db.retrieveKnowledge(
                                        queryText: qStr,
                                        recentContextText: recentTailText,
                                        groupEntries: charLore,
                                        forCharacter: charCard
                                    )
                                }.value
                                guard generationID == generation else { return }
                                effectiveSystemPrompt = CharacterCreationService.buildCharacterSystemPrompt(
                                    character: charCard,
                                    group: boundGroup,
                                    pinnedLore: retrieval.pinnedLore,
                                    pinnedMemories: retrieval.pinnedMemories,
                                    isSubAgentInvocation: false,
                                    activeStateMemories: retrieval.activeStateMemories,
                                    latestUserMessage: qStr,
                                    searchEnabled: searchEnabled
                                )
                                let dynPrefix = CharacterCreationService.buildDynamicCharacterKnowledgePrefix(retrieval: retrieval)
                                if !dynPrefix.isEmpty {
                                    requestQuestion.content = requestQuestion.content.isEmpty
                                        ? dynPrefix
                                        : "\(dynPrefix)\n\n\(requestQuestion.content)"
                                }
                            }
                        case .creationSession:
                            if let boundGroup {
                                let cast = studioStore.cast(for: boundGroup)
                                if prefixReply == nil && !cast.isEmpty {
                                    let wantsTitleNow = initialWantsTitle && !manuallyRenamedSessions.contains(sessionId)
                                    guard route.current(settings) else {
                                        throw AttachmentDeliveryError(fileName: question.files.first?.name ?? "本轮", reason: "当前渠道已改变，请确认后重新发送")
                                    }
                                    try await executeCreationDirectorTurn(
                                        generation: generation,
                                        sourceDraft: sourceDraft,
                                        mayExtractRules: routeIndex == 0 && sourceDraft != nil,
                                        sessionId: sessionId,
                                        assistantId: assistantId,
                                        currentHistory: prepared.history,
                                        currentQuestion: requestQuestion,
                                        rawQuestionText: prepared.question.content,
                                        latestReminder: latestReminder,
                                        wantsTitle: wantsTitleNow,
                                        settings: settings,
                                        group: boundGroup,
                                        cast: cast,
                                        groupLore: groupLore,
                                        omitExtendedFor1M: omitExtendedFor1M,
                                        imageCap: next?.imageCap ?? AIClient.maxRequestImages,
                                        fileStyle: currentOpenAIFileStyle,
                                        openAISearchMode: activeOpenAISearchMode,
                                        openAIIncludeThinking: activeOpenAIIncludeThinking,
                                        searchEnabled: searchEnabled, searchReference: searchReference,
                                        route: route, hasNextQuota: hasNextQuota, imageMemoryPlan: cachedImageMemory
                                    )
                                    return
                                } else {
                                    let db = studioStore.knowledgeDb
                                    let qStr = prepared.question.content
                                    let retrieval = await Task.detached(priority: .userInitiated) {
                                        db.retrieveKnowledge(
                                            queryText: qStr,
                                            recentContextText: recentTailText,
                                            groupEntries: groupLore,
                                            forCharacter: nil
                                        )
                                    }.value
                                    guard generationID == generation else { return }
                                    effectiveSystemPrompt = CharacterCreationService.buildCreationDirectorSystemPrompt(
                                        baseSystemPrompt: customSystemPrompt,
                                        group: boundGroup,
                                        cast: cast,
                                        pinnedDirectorLore: retrieval.pinnedLore
                                    )
                                    let dirPrefix = CharacterCreationService.buildDirectorTurnKnowledgePrefix(retrieval)
                                    if !dirPrefix.isEmpty {
                                        requestQuestion.content = requestQuestion.content.isEmpty
                                            ? dirPrefix
                                            : "\(dirPrefix)\n\n\(requestQuestion.content)"
                                    }
                                }
                            }
                        }
                    }

                    if !searchEnabled && next == nil {
                        let hasUrlInQuestion = prepared.question.content.range(of: "https?://", options: [.regularExpression, .caseInsensitive]) != nil
                        if !hasUrlInQuestion {
                            let historySnapshot = prepared.history
                            let questionText = requestQuestion.content + (searchReference?.prompt ?? "")
                            let documentRequest = DocumentRecall(query: prepared.question.content,
                                context: attachmentContext, currentFiles: prepared.question.files)
                            let currentFiles = requestQuestion.files
                            let fixedMemories = latestSessionForStats?.fixedMemories ?? []
                            let canFocusPins = currentFiles.isEmpty && cachedImageMemory?.hits.isEmpty != false
                                && cachedImageMemory?.focused != true
                            let compactionsUpdatedAt = latestSessionForStats?.compactionsUpdatedAt
                            let isCurrently1M = sessionsRequiring1M.contains(sessionId)
                            let check1M = await Task.detached(priority: .userInitiated) { () -> (estimatedTokens: Int, shouldRelease: Bool) in
                                let stats = ContextCompaction.inspectContextStats(
                                    visibleMessages: historySnapshot,
                                    compactions: sessionCompactions,
                                    compactionsUpdatedAt: compactionsUpdatedAt
                                )
                                let pins = FixedMemory.projection(fixedMemories, history: historySnapshot,
                                    query: documentRequest.query, allowFocus: canFocusPins).prompt
                                let qTok = ContextCompaction.estimateTextTokens(questionText) +
                                    (pins.map { ContextCompaction.estimateTextTokens($0) } ?? 0)
                                let release: Bool
                                if isCurrently1M {
                                    let projected = ContextCompaction.projectContextItems(
                                        history: historySnapshot,
                                        compactions: sessionCompactions,
                                        documentRequest: documentRequest,
                                        fixedMemories: fixedMemories,
                                        readRuleText: { AttachmentStore.readCompleteRuleOriginal(for: $0) }
                                    )
                                    release = ContextCompaction.shouldRelease1MMode(
                                        effectiveTokens: stats.effectiveTokens,
                                        questionTokens: qTok,
                                        projectedItems: projected, currentFiles: currentFiles
                                    )
                                } else {
                                    release = false
                                }
                                return (stats.effectiveTokens + qTok, release)
                            }.value
                            guard generationID == generation else { return }
                            if isCurrently1M && check1M.shouldRelease {
                                sessionsRequiring1M.remove(sessionId)
                                omitExtendedFor1M = false
                            } else if !omitExtendedFor1M && check1M.estimatedTokens >= ContextCompaction.proactive1MTokenThreshold {
                                omitExtendedFor1M = true
                                sessionsRequiring1M.insert(sessionId)
                            }
                        }
                    }

                    guard route.current(settings) else {
                        throw AttachmentDeliveryError(fileName: question.files.first?.name ?? "本轮", reason: "当前渠道已改变，请确认后重新发送")
                    }
                    for hit in cachedImageMemory?.hits ?? [] where hit.row.external {
                        try await verifySharedImage(hit.row, session: sessionId, settings: settings)
                    }
                    guard route.current(settings) else { throw CancellationError() }
                    let wantsTitle = initialWantsTitle && !manuallyRenamedSessions.contains(sessionId)
                    let requestAiTitle = wantsTitle && ChatTitleGenerator.effectiveAutoGenerateTitle(
                        preference: settings.autoGenerateTitle, isUsingDeepSeekAccount: useAccount
                    ) && !studioStore.isCharacterSession(sessionId)
                    let params = AIClient.StreamParams(
                        history: prepared.history,
                        compactions: sessionCompactions,
                        question: requestQuestion,
                        prefixReply: prefixReply,
                        useAccount: useAccount,
                        apiProtocol: apiProtocol,
                        baseUrl: baseUrl,
                        secret: secret,
                        model: model,
                        customSystemPrompt: effectiveSystemPrompt,
                        thinkingEnabled: thinkingEnabled,
                        searchEnabled: next?.searchEnabled ?? searchEnabled,
                        wantsTitle: requestAiTitle,
                        latestReminder: latestReminder,
                        omitExtendedFor1M: omitExtendedFor1M,
                        rejectedFileIds: next?.rejectedFileIds ?? [],
                        imageCap: next?.imageCap ?? AIClient.maxRequestImages,
                        openAIFileBlockStyle: currentOpenAIFileStyle,
                        openAIForceInlineFallback: next?.openAIForceInlineFallback ?? false,
                        openAISearchMode: activeOpenAISearchMode,
                        openAIIncludeThinking: activeOpenAIIncludeThinking,
                        requestScope: recovery.scope,
                        maxOutputTokens: settings.maxOutputTokens,
                        imageMemory: cachedImageMemory, markUnsent: hasNextQuota,
                        originalDocumentQuery: prepared.question.content,
                        fixedMemories: session(withId: sessionId)?.fixedMemories ?? [],
                        searchReference: searchReference,
                        allowAutomaticLinkReading: allowAutomaticLinkReading
                    )

                    guard let initSIdx = sessions.firstIndex(where: { $0.id == sessionId }),
                          let initMIdx = sessions[initSIdx].messages.firstIndex(where: { $0.id == assistantId })
                    else { break }
                    var draft = sessions[initSIdx].messages[initMIdx]
                    let requestVersion = ContextCompaction.projectionVersion(sessionCompactions)
                    if draft.model == nil { draft.model = model }
                    if draft.billingSource == nil { draft.billingSource = route.billingSource }
                    var pendingTitle: String?
                    var blockIndexMap: [Int: Int] = [:]
                    var liveBlockTexts: [Int: String] = [:]
                    var liveText = ReplyTextBuffer(content: draft.content, reasoning: draft.reasoning)
                    // Adaptive smooth display buffers: prevent bursty SSE jumps while keeping O(1) append cost.
                    var displayedContentBuffer = draft.content
                    var displayedReasoningBuffer = draft.reasoning
                    var displayedBlockTexts: [Int: String] = [:]
                    var pendingContentQueue = ""
                    var pendingReasoningQueue = ""
                    var pendingBlockQueues: [Int: String] = [:]
                    var lastThinkingElapsedUptime: TimeInterval = 0
                    var lastCheckpointUptime = ProcessInfo.processInfo.systemUptime
                    var lastCheckpointChars = liveText.content.count + liveText.reasoning.count
                    var pendingFlush: Task<Void, Never>?
                    defer { pendingFlush?.cancel() }

                    @MainActor
                    func materializeDraft() -> ChatMessage {
                        draft.content = liveText.content
                        draft.reasoning = liveText.reasoning
                        for (localIdx, bufferedText) in liveBlockTexts where localIdx < draft.blocks.count {
                            switch draft.blocks[localIdx] {
                            case .text(let id, _, let cites, let isTemplate):
                                draft.blocks[localIdx] = .text(id: id, text: bufferedText, citations: cites, isTemplate: isTemplate)
                            case .thinking(let id, _, let sig, let start, let end, let elapsed):
                                draft.blocks[localIdx] = .thinking(
                                    id: id,
                                    text: bufferedText,
                                    signature: sig,
                                    startedAt: start,
                                    endedAt: end,
                                    elapsedSeconds: elapsed
                                )
                            default:
                                break
                            }
                        }
                        return draft
                    }

                    materializeLiveReply = materializeDraft

                    @MainActor
                    func drainQueue(_ queue: inout String, into target: inout String, minChars: Int) {
                        guard !queue.isEmpty else { return }
                        let step = StreamDisplayPolicy.drainCount(queued: queue.count, minimum: minChars)
                        let endIdx = queue.index(queue.startIndex, offsetBy: step)
                        target += queue[..<endIdx]
                        queue.removeSubrange(queue.startIndex..<endIdx)
                    }

                    @MainActor
                    func hasQueuedDisplayText() -> Bool {
                        if !pendingContentQueue.isEmpty || !pendingReasoningQueue.isEmpty { return true }
                        return pendingBlockQueues.values.contains { !$0.isEmpty }
                    }

                    @MainActor
                    func publishDisplayStep(flushAll: Bool = false) {
                        guard generationID == generation else { return }
                        if flushAll {
                            displayedContentBuffer = liveText.content
                            displayedReasoningBuffer = liveText.reasoning
                            displayedBlockTexts = liveBlockTexts
                            pendingContentQueue.removeAll(keepingCapacity: false)
                            pendingReasoningQueue.removeAll(keepingCapacity: false)
                            pendingBlockQueues.removeAll(keepingCapacity: false)
                        } else {
                            let minStep = ChatMemoryBudget.isConstrainedDevice ? 6 : 3
                            drainQueue(&pendingContentQueue, into: &displayedContentBuffer, minChars: minStep)
                            drainQueue(&pendingReasoningQueue, into: &displayedReasoningBuffer, minChars: minStep * 2)
                            for localIdx in Array(pendingBlockQueues.keys) {
                                var q = pendingBlockQueues[localIdx] ?? ""
                                guard !q.isEmpty else {
                                    pendingBlockQueues.removeValue(forKey: localIdx)
                                    continue
                                }
                                var dst = displayedBlockTexts[localIdx] ?? ""
                                let isThinkingBlock: Bool
                                if localIdx < draft.blocks.count, case .thinking = draft.blocks[localIdx] {
                                    isThinkingBlock = true
                                } else {
                                    isThinkingBlock = false
                                }
                                drainQueue(&q, into: &dst, minChars: isThinkingBlock ? minStep * 2 : minStep)
                                displayedBlockTexts[localIdx] = dst
                                if q.isEmpty {
                                    pendingBlockQueues.removeValue(forKey: localIdx)
                                } else {
                                    pendingBlockQueues[localIdx] = q
                                }
                            }
                        }

                        var snapshot = draft
                        snapshot.content = displayedContentBuffer
                        snapshot.reasoning = displayedReasoningBuffer
                        for (localIdx, shownText) in displayedBlockTexts where localIdx < snapshot.blocks.count {
                            switch snapshot.blocks[localIdx] {
                            case .text(let id, _, let cites, let isTemplate):
                                snapshot.blocks[localIdx] = .text(id: id, text: shownText, citations: cites, isTemplate: isTemplate)
                            case .thinking(let id, _, let sig, let start, let end, let elapsed):
                                snapshot.blocks[localIdx] = .thinking(
                                    id: id,
                                    text: shownText,
                                    signature: sig,
                                    startedAt: start,
                                    endedAt: end,
                                    elapsedSeconds: elapsed
                                )
                            default:
                                break
                            }
                        }
                        liveReply.revision &+= 1
                        liveReply.message = snapshot
                    }

                    @MainActor
                    func scheduleSmoothFlush() {
                        guard pendingFlush == nil else { return }
                        let byteCount = displayedContentBuffer.utf8.count + displayedReasoningBuffer.utf8.count
                        let flushNs = StreamDisplayPolicy.flushNanoseconds(
                            bytes: byteCount, constrained: ChatMemoryBudget.isConstrainedDevice
                        )
                        pendingFlush = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: flushNs)
                            guard !Task.isCancelled else { return }
                            pendingFlush = nil
                            publishDisplayStep(flushAll: false)
                            if hasQueuedDisplayText() {
                                scheduleSmoothFlush()
                            }
                        }
                    }

                    do {
                        submitted = params
                        for try await event in AIClient.streamChat(params) {
                            guard generationID == generation else { return }
                            attempt.observe(event)
                            recovery.observe(event)
                            draft.status = .streaming
                            var forceImmediateFlush = false

                            switch event {
                            case .blockStart(let streamIdx, let block):
                                receivedContent = true
                                let localIdx = draft.blocks.count
                                blockIndexMap[streamIdx] = localIdx
                                draft.blocks.append(block)
                                liveText.begin(block)
                                switch block {
                                case .text(_, let initialText, _, _):
                                    pendingContentQueue += initialText
                                    liveBlockTexts[localIdx] = initialText
                                    displayedBlockTexts[localIdx] = initialText
                                case .thinking(_, let initialText, _, _, _, _):
                                    pendingReasoningQueue += initialText
                                    liveBlockTexts[localIdx] = initialText
                                    displayedBlockTexts[localIdx] = initialText
                                default:
                                    forceImmediateFlush = true
                                }

                            case .prependToolBlocks(let toolBlocks):
                                guard !toolBlocks.isEmpty else { break }
                                receivedContent = true
                                let insertAt = draft.blocks.firstIndex { block in
                                    if case .text = block { return true }
                                    return false
                                } ?? draft.blocks.count
                                draft.blocks.insert(contentsOf: toolBlocks, at: insertAt)
                                let delta = toolBlocks.count
                                if insertAt < draft.blocks.count - delta {
                                    for (sIdx, lIdx) in blockIndexMap where lIdx >= insertAt {
                                        blockIndexMap[sIdx] = lIdx + delta
                                    }
                                    var shiftedLive: [Int: String] = [:]
                                    shiftedLive.reserveCapacity(liveBlockTexts.count)
                                    for (k, v) in liveBlockTexts {
                                        shiftedLive[k >= insertAt ? k + delta : k] = v
                                    }
                                    liveBlockTexts = shiftedLive
                                    var shiftedDisplayed: [Int: String] = [:]
                                    shiftedDisplayed.reserveCapacity(displayedBlockTexts.count)
                                    for (k, v) in displayedBlockTexts {
                                        shiftedDisplayed[k >= insertAt ? k + delta : k] = v
                                    }
                                    displayedBlockTexts = shiftedDisplayed
                                    var shiftedPending: [Int: String] = [:]
                                    shiftedPending.reserveCapacity(pendingBlockQueues.count)
                                    for (k, v) in pendingBlockQueues {
                                        shiftedPending[k >= insertAt ? k + delta : k] = v
                                    }
                                    pendingBlockQueues = shiftedPending
                                }
                                forceImmediateFlush = true

                            case .textDelta(let streamIdx, let delta):
                                receivedContent = true
                                if supportsReplyHaptics, settings.hapticFeedbackEnabled, !delta.isEmpty,
                                   activeSessionId == sessionId, UIApplication.shared.applicationState == .active {
                                    let now = ProcessInfo.processInfo.systemUptime
                                    if lastReplyHaptic.map({ now - $0 >= 0.3 }) ?? true {
                                        if replyHaptics == nil { replyHaptics = UIImpactFeedbackGenerator(style: .medium) }
                                        replyHaptics?.impactOccurred()
                                        lastReplyHaptic = now
                                    }
                                }
                                if let localIdx = blockIndexMap[streamIdx], localIdx < draft.blocks.count {
                                    // Uniquely-owned buffer (refcount == 1) guarantees O(1) amortized append without CoW copies!
                                    liveBlockTexts[localIdx, default: ""] += delta
                                    pendingBlockQueues[localIdx, default: ""] += delta
                                }
                                liveText.content += delta
                                pendingContentQueue += delta

                            case .thinkingDelta(let streamIdx, let delta):
                                receivedContent = true
                                if let localIdx = blockIndexMap[streamIdx], localIdx < draft.blocks.count {
                                    liveBlockTexts[localIdx, default: ""] += delta
                                    pendingBlockQueues[localIdx, default: ""] += delta
                                    let nowUptime = ProcessInfo.processInfo.systemUptime
                                    if nowUptime - lastThinkingElapsedUptime >= 0.25,
                                       case .thinking(let id, _, let sig, let start, let end, _) = draft.blocks[localIdx] {
                                        lastThinkingElapsedUptime = nowUptime
                                        let elapsed = start.map { Date().timeIntervalSince($0) }
                                        draft.thinkingSeconds = elapsed
                                        draft.blocks[localIdx] = .thinking(
                                            id: id,
                                            text: "",
                                            signature: sig,
                                            startedAt: start,
                                            endedAt: end,
                                            elapsedSeconds: elapsed
                                        )
                                    }
                                }
                                liveText.reasoning += delta
                                pendingReasoningQueue += delta

                            case .signatureDelta(let streamIdx, let sigDelta):
                                if let localIdx = blockIndexMap[streamIdx],
                                   localIdx < draft.blocks.count,
                                   case .thinking(let id, _, let sig, let start, let end, let elapsed) = draft.blocks[localIdx] {
                                    var updatedSig = sig ?? ""
                                    draft.blocks[localIdx] = .thinking(id: id, text: "", signature: nil, startedAt: start, endedAt: end, elapsedSeconds: elapsed)
                                    updatedSig += sigDelta
                                    draft.blocks[localIdx] = .thinking(id: id, text: "", signature: updatedSig, startedAt: start, endedAt: end, elapsedSeconds: elapsed)
                                }

                            case .citationDelta(let streamIdx, let citation):
                                if let localIdx = blockIndexMap[streamIdx],
                                   localIdx < draft.blocks.count,
                                   case .text(let id, _, var cites, let isTemplate) = draft.blocks[localIdx] {
                                    draft.blocks[localIdx] = .text(id: id, text: "", citations: [], isTemplate: isTemplate)
                                    cites.append(citation)
                                    draft.blocks[localIdx] = .text(id: id, text: "", citations: cites, isTemplate: isTemplate)
                                }

                            case .blockStop(let streamIdx):
                                if let localIdx = blockIndexMap.removeValue(forKey: streamIdx),
                                   localIdx < draft.blocks.count {
                                    let finalBlockText = liveBlockTexts.removeValue(forKey: localIdx)
                                    displayedBlockTexts.removeValue(forKey: localIdx)
                                    pendingBlockQueues.removeValue(forKey: localIdx)
                                    switch draft.blocks[localIdx] {
                                    case .thinking(let id, let existing, let sig, let start, _, _):
                                        let now = Date()
                                        let elapsed = start.map { now.timeIntervalSince($0) }
                                        draft.blocks[localIdx] = .thinking(
                                            id: id,
                                            text: finalBlockText ?? existing,
                                            signature: sig,
                                            startedAt: start,
                                            endedAt: now,
                                            elapsedSeconds: elapsed
                                        )
                                        draft.thinkingSeconds = elapsed
                                        displayedReasoningBuffer = liveText.reasoning
                                        pendingReasoningQueue.removeAll(keepingCapacity: false)
                                        forceImmediateFlush = true
                                    case .text(let id, let existing, let cites, let isTemplate):
                                        draft.blocks[localIdx] = .text(
                                            id: id,
                                            text: finalBlockText ?? existing,
                                            citations: cites,
                                            isTemplate: isTemplate
                                        )
                                        displayedContentBuffer = liveText.content
                                        pendingContentQueue.removeAll(keepingCapacity: false)
                                        forceImmediateFlush = true
                                    default:
                                        break
                                    }
                                }

                            case .messageDelta(let stopReason, let autoTitle):
                                if let stopReason { draft.stopReason = stopReason }
                                if wantsTitle, stopReason == "end_turn" || stopReason == "max_tokens",
                                   let autoTitle, !autoTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    pendingTitle = autoTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                                }

                            case .usage(let inputTokens, let outputTokens, let cachedInputTokens):
                                var usage = draft.usage ?? MessageTokenUsage()
                                if let inputTokens, inputTokens > 0 {
                                    usage.inputTokens = inputTokens
                                    usage.lastRequestInputTokens = inputTokens
                                    usage.compactionVersion = requestVersion
                                    usage.containsMultipleCalls = false
                                }
                                if let outputTokens, outputTokens > 0 { usage.outputTokens = outputTokens }
                                if let cachedInputTokens, cachedInputTokens > 0 { usage.cachedInputTokens = cachedInputTokens }
                                draft.usage = usage

                            case .historyAttachmentsOmitted(let count):
                                reportOmittedHistory(count, in: sessionId, locale: settings.locale)
                                continue

                            case .disablePrefix:
                                receivedContent = true
                                draft.prefixEnabled = false
                            }

                            if liveReply.message == nil || forceImmediateFlush {
                                pendingFlush?.cancel()
                                pendingFlush = nil
                                publishDisplayStep(flushAll: forceImmediateFlush)
                                if hasQueuedDisplayText() {
                                    scheduleSmoothFlush()
                                }
                            } else {
                                scheduleSmoothFlush()
                            }

                            if receivedContent {
                                let nowUptime = ProcessInfo.processInfo.systemUptime
                                let totalChars = liveText.content.count + liveText.reasoning.count
                                let elapsedCkpt = nowUptime - lastCheckpointUptime
                                let deltaChars = totalChars - lastCheckpointChars
                                if elapsedCkpt >= 3.0 || (deltaChars >= 600 && elapsedCkpt >= 1.5) {
                                    lastCheckpointUptime = nowUptime
                                    lastCheckpointChars = totalChars
                                    scheduleSave(immediate: true)
                                }
                            }
                        }
                    } catch {
                        working = materializeDraft()
                        throw error
                    }

                    guard generationID == generation else { return }
                    try Task.checkCancellation()
                    _ = materializeDraft()
                    liveBlockTexts.removeAll(keepingCapacity: false)
                    if draft.stopReason == "refusal" {
                        draft.blocks.removeAll { block in
                            switch block {
                            case .thinking: return true
                            case .text(_, _, _, let isTemplate): return !isTemplate
                            default: return false
                            }
                        }
                        draft.content = "你好，这个问题我暂时无法回答，让我们换个话题再聊聊吧。"
                        draft.reasoning = ""
                    }
                    draft.status = .done
                    commitReply(draft, sessionId: sessionId, title: pendingTitle ?? (wantsTitle ? provisionalTitle : nil))
                    if routeIndex == 0, sourceDraft != nil, route.current(settings) {
                        describeNewImages(in: sessionId, question: prepared.question, reply: draft, settings: settings)
                        extractNewRules(session: sessionId, history: history, question: question,
                                        reply: draft, route: route, settings: settings)
                    }
                    if requestAiTitle && !parallelTitleLaunched && pendingTitle == nil && draft.stopReason != "refusal" && !questionForTitle.isEmpty {
                        scheduleParallelTitleGeneration(
                            sessionId: sessionId,
                            provisionalTitle: provisionalTitle,
                            settings: settings,
                            useAccount: useAccount,
                            apiProtocol: apiProtocol,
                            baseUrl: baseUrl,
                            secret: secret,
                            model: route.nonThinkingModel,
                            question: questionForTitle
                        )
                    }
                    if routeIndex == 0, let sIdxNow = sessionIndex(for: sessionId) {
                        studioStore.maybeAutoExtractCharacterMemories(
                            sessionId: sessionId,
                            messages: currentVisibleMessages(for: sIdxNow),
                            settings: settings,
                            force: false,
                            onToast: { [weak self] in self?.showToast($0) }
                        )
                    }
                    if !settings.ttsMuted && activeSessionId == sessionId && draft.stopReason != "refusal" && UIApplication.shared.applicationState == .active {
                        let spokenAnswer = draft.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !spokenAnswer.isEmpty {
                            onAutoReadAloudReply?(draft.id, spokenAnswer)
                        }
                    }
                    break
                } catch {
                    guard generationID == generation else { return }
                    switch recovery.recover(error, sent: submitted) {
                    case .retry:
                        if recovery.pending?.omitExtendedFor1M == true && !omitExtendedFor1M {
                            omitExtendedFor1M = true
                            sessionsRequiring1M.insert(sessionId)
                            if searchEnabled {
                                showToast(settings.locale == .enUS
                                    ? "Context exceeds 32K. Switched to 1M mode without web search."
                                    : "当前对话超过 32K，已切至长上下文模式（本轮暂不联网搜索，整理记忆后可恢复）")
                            }
                        }
                        continue
                    case .refresh(let ids):
                        if let previous = cachedPrepared {
                            do {
                                if let fresh = try await refreshSentFiles(
                                    ids, in: previous, sessionId: sessionId, context: attachmentContext,
                                    secret: secret, settings: settings, route: route, imageMemory: cachedImageMemory
                                ) {
                                    guard generationID == generation else { return }
                                    cachedPrepared = fresh
                                    continue
                                }
                            } catch {
                                AppLogStore.shared.record(.warn, source: "chat.files", message: ClientDiagnostics.failure(error))
                            }
                        }
                    case .stop:
                        break
                    }
                    guard generationID == generation else { return }
                    if attempt.canAdvance(error, hasNext: hasNextQuota), route.current(settings),
                       routes[routeIndex + 1].current(settings) {
                        temporaryImages.release()
                        routeIndex += 1
                        attempt = ChatQuotaAttempt()
                        cachedPrepared = nil
                        cachedRecalled = nil
                        cachedImageMemory = nil
                        recovery = StreamRecovery(maxRetries: 79, rememberCapabilities: true)
                        materializeLiveReply = nil
                        let target = settings.quotaLabel(routes[routeIndex].mode)
                        showToast(settings.locale == .enUS ? "Trying \(target) for this reply." : "本轮尝试使用 \(target)")
                        continue
                    }
                    if let detail = recovery.attachmentFailure(
                        error, current: cachedPrepared?.question.files ?? question.files, baseURL: baseUrl
                    ) {
                        if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                        showToast(detail)
                        setStreamError(sessionId: sessionId, assistantId: assistantId, message: detail)
                        break
                    }
                    let friendlyMsg = Self.friendlyStreamErrorMessage(error, locale: settings.locale, receivedContent: receivedContent)
                    AppLogStore.shared.record(.error, source: "chatStore.stream", message: ClientDiagnostics.failure(error))
                    if var partial = working, receivedContent {
                        partial.markStreamFailed(friendlyMsg)
                        commitReply(partial, sessionId: sessionId)
                    } else {
                        setStreamError(sessionId: sessionId, assistantId: assistantId, message: friendlyMsg)
                    }
                    break
                }
            }

            guard generationID == generation else { return }
            finishStream()
            settings.schedulePostReplyBalanceRefresh()
        }
    }

    private func finishStream() {
        generationID = nil
        streamingSessionId = nil
        streamingAssistantId = nil
        liveReply.message = nil
        isGenerating = false
        activeTask = nil
        listStore.sync(from: sessions)
        scheduleSave(immediate: true)
    }

    /// Offline deterministic streaming loop strictly for `-NUWA_UI_TEST_STRESS` real-device runs.
    private func runSimulatedStressStream(
        sessionId: UUID,
        assistantId: UUID,
        question: ChatMessage,
        thinkingEnabled: Bool
    ) {
        let generation = UUID()
        generationID = generation
        streamingSessionId = sessionId
        streamingAssistantId = assistantId
        isGenerating = true

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let sIdx = self.sessions.firstIndex(where: { $0.id == sessionId }),
                  let mIdx = self.sessions[sIdx].messages.firstIndex(where: { $0.id == assistantId })
            else {
                self.streamingSessionId = nil
                self.streamingAssistantId = nil
                self.isGenerating = false
                return
            }

            var draft = self.sessions[sIdx].messages[mIdx]
            draft.status = .streaming
            let startDate = Date()
            let thinkingId = UUID()
            let answerId = UUID()

            if thinkingEnabled {
                draft.blocks = [.thinking(id: thinkingId, text: "", signature: nil, startedAt: startDate, endedAt: nil, elapsedSeconds: 0)]
                self.liveReply.revision &+= 1
                self.liveReply.message = draft
                try? await Task.sleep(nanoseconds: 140_000_000)

                var reasoningText = ""
                for chunk in NuwaUITestMode.simulatedThinkingChunks(for: question.content) {
                    guard self.generationID == generation, !Task.isCancelled else { return }
                    reasoningText += chunk
                    let elapsed = Date().timeIntervalSince(startDate)
                    draft.reasoning = reasoningText
                    draft.thinkingSeconds = elapsed
                    draft.blocks = [.thinking(id: thinkingId, text: reasoningText, signature: nil, startedAt: startDate, endedAt: nil, elapsedSeconds: elapsed)]
                    self.liveReply.revision &+= 1
                    self.liveReply.message = draft
                    try? await Task.sleep(nanoseconds: 90_000_000)
                }

                let finishedThinking = Date()
                let totalThink = max(1.0, finishedThinking.timeIntervalSince(startDate))
                draft.thinkingSeconds = totalThink
                draft.blocks = [
                    .thinking(id: thinkingId, text: reasoningText, signature: nil, startedAt: startDate, endedAt: finishedThinking, elapsedSeconds: totalThink),
                    .text(id: answerId, text: "", citations: [], isTemplate: false),
                ]
            } else {
                draft.blocks = [.text(id: answerId, text: "", citations: [], isTemplate: false)]
            }

            var answerText = ""
            let isCharChat = self.studioStore.isCharacterSession(sessionId)
            let answerChunks: [String] = isCharChat
                ? NuwaUITestMode.simulatedCharacterChunks
                : NuwaUITestMode.simulatedAnswerChunks(for: question.content)
            for chunk in answerChunks {
                guard self.generationID == generation, !Task.isCancelled else { return }
                answerText += chunk
                draft.content = answerText
                if let textIdx = draft.blocks.lastIndex(where: { if case .text = $0 { return true }; return false }) {
                    draft.blocks[textIdx] = .text(id: answerId, text: answerText, citations: [], isTemplate: false)
                }
                self.liveReply.revision &+= 1
                self.liveReply.message = draft
                try? await Task.sleep(nanoseconds: 75_000_000)
            }

            guard self.generationID == generation, !Task.isCancelled else { return }
            let fallbackTitle = question.content.trimmingCharacters(in: .whitespacesAndNewlines)
            self.commitReply(
                NuwaUITestMode.finishedReply(draft),
                sessionId: sessionId,
                title: fallbackTitle.isEmpty ? "压测新对话" : String(fallbackTitle.prefix(24))
            )
            self.generationID = nil
            self.streamingSessionId = nil
            self.streamingAssistantId = nil
            self.liveReply.message = nil
            self.isGenerating = false
            self.activeTask = nil
            self.listStore.sync(from: self.sessions)
        }
    }

    /// 角色重试只有在正常结束、正文非空且没有模板块时才覆盖原文。
    private static func characterRetrySucceeded(_ reply: ChatMessage) -> Bool {
        guard reply.status == .done else { return false }
        guard !reply.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let stop = reply.stopReason ?? ""
        guard stop == "end_turn" || stop == "stop" || stop == "stop_sequence" else { return false }
        let hasTemplate = reply.blocks.contains { block in
            if case .text(_, _, _, let isTemplate) = block { return isTemplate }
            return false
        }
        return !hasTemplate
    }

    private func restoreCharacterRetry(_ messageId: UUID) {
        guard let original = characterRetryOriginals.removeValue(forKey: messageId) else { return }
        for index in sessions.indices {
            guard let mIdx = sessions[index].messages.firstIndex(where: { $0.id == messageId }) else { continue }
            var restored = original
            restored.parentId = sessions[index].messages[mIdx].parentId
            restored.selectedChildId = sessions[index].messages[mIdx].selectedChildId
            sessions[index].messages[mIdx] = restored
            sessions[index].updatedAt = Date()
            bumpSessionRevision(sessions[index].id)
            return
        }
    }

    private func sessionsMaskingCharacterRetries(_ source: [ChatSession]) -> [ChatSession] {
        guard !characterRetryOriginals.isEmpty else { return source }
        var next = source
        for index in next.indices {
            var session = next[index]
            var changed = false
            for mIdx in session.messages.indices {
                guard let original = characterRetryOriginals[session.messages[mIdx].id] else { continue }
                var kept = original
                kept.parentId = session.messages[mIdx].parentId
                kept.selectedChildId = session.messages[mIdx].selectedChildId
                session.messages[mIdx] = kept
                changed = true
            }
            if changed { next[index] = session }
        }
        return next
    }

    private func commitReply(_ reply: ChatMessage, sessionId: UUID, title: String? = nil) {
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
              let mIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == reply.id })
        else { return }
        var session = sessions[sIdx]
        var merged = reply
        merged.parentId = session.messages[mIdx].parentId
        merged.selectedChildId = session.messages[mIdx].selectedChildId
        if let original = characterRetryOriginals.removeValue(forKey: reply.id) {
            if Self.characterRetrySucceeded(merged) {
                if var spans = session.compactions {
                    let now = Date()
                    var stale = false
                    for spanIndex in spans.indices where spans[spanIndex].endMessageId == reply.id && spans[spanIndex].disabled != true {
                        spans[spanIndex].disabled = true
                        spans[spanIndex].updatedAt = now
                        stale = true
                    }
                    if stale {
                        session.compactions = spans
                        session.compactionsUpdatedAt = now
                    }
                }
            } else {
                var restored = original
                restored.parentId = merged.parentId
                restored.selectedChildId = merged.selectedChildId
                session.messages[mIdx] = restored
                session.updatedAt = Date()
                sessions[sIdx] = session
                bumpSessionRevision(sessionId)
                if let err = merged.errorMessage, !err.isEmpty { showToast(err) }
                return
            }
        }
        session.messages[mIdx] = merged
        session.updatedAt = Date()
        let firstUserForTitle = session.messages.first(where: { $0.role == .user })
        if let title, !manuallyRenamedSessions.contains(sessionId),
           ChatTitleGenerator.isProvisionalTitle(session.title, firstUserMessage: firstUserForTitle) {
            session.title = title
        }
        sessions[sIdx] = session
        bumpSessionRevision(sessionId)
    }

    private func setStreamError(sessionId: UUID, assistantId: UUID, message: String) {
        if characterRetryOriginals[assistantId] != nil {
            restoreCharacterRetry(assistantId)
            if !message.isEmpty { showToast(message) }
            return
        }
        if let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
           let mIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == assistantId }) {
            sessions[sIdx].messages[mIdx].markStreamFailed(message)
            bumpSessionRevision(sessionId)
        }
    }

    // MARK: - Context Compaction (Auto Pre-Send + Manual Batch Catch-Up + Edit / Restore)

    func cancelAllCompactions() {
        for id in Array(compactionTasks.keys) { stopCompaction(id) }
    }

    func cancelProviderWork(keeping generation: UUID) {
        imageMemory.cancel()
        fixedRules.cancel()
        prepareDraftTask?.cancel()
        prepareDraftTicket = nil
        prepareDraftTask = nil
        draftStore.preparingSend = false
        draftStore.cancelProviderWork(keeping: generation)
        stopGenerating()
        cancelAllCompactions()
        studioStore.cancelMemoryExtraction()
    }

    func stopCompaction(_ sessionId: UUID) {
        compactionTasks[sessionId]?.cancel()
    }

    /// 执行单会话上下文压缩批次（支持自动发送前压缩、手动全量追赶与仅重试失败分块）：通过 `SponsoredCompaction` 鉴权，对 >3 块的大会话先串行完成首段开篇锚点再放开 3 并发 Worker，每完成一块均经 `ContextCompaction.canCommit` 乐观校验后即时落盘，并支持超长块自动对半拆分与过载暂停队列。
    @discardableResult
    func compactSession(
        _ sessionId: UUID,
        source: CompactionSource = .manual,
        settings: SettingsStore,
        historyOverride: [ChatMessage]? = nil,
        purgeDisabled: Bool = false,
        retryFailedOnly: Bool = false,
        manualApproval: UUID? = nil
    ) async -> CompactionOutcome {
        guard compactionTasks[sessionId] == nil, !importingHistory else {
            return CompactionOutcome(status: .busy)
        }
        guard let session = sessions.first(where: { $0.id == sessionId }),
              session.hasLoadedMessages
        else { return CompactionOutcome(status: .empty) }

        var visible = historyOverride ?? session.visibleMessages()
        if visible.contains(where: { $0.files.contains(where: \.isImage) }) {
            let revision = sessionRevisions[sessionId]
            guard let catalog = try? await imageCatalog(session: sessionId, history: visible, settings: settings,
                                                       includeShared: false, checkAvailability: false),
                  sessionRevisions[sessionId] == revision, compactionTasks[sessionId] == nil else {
                return CompactionOutcome(status: .failed, errorMessage: ImageMemoryError.changed.localizedDescription)
            }
            visible = ImageMemoryPlan.excluding(catalog.blocked, from: visible)
        }
        if source == .auto, !settings.shouldAutoCompact(session, character: studioStore.isCharacterSession(sessionId)) {
            return CompactionOutcome(status: .empty)
        }
        guard let authorization = SponsoredCompaction(settings: settings, source: source, manualApproval: manualApproval) else {
            return CompactionOutcome(status: .failed, errorMessage: L10n.t("sponsoredCompactionNotice", locale: settings.locale))
        }
        let initialTargets: [CompactionTarget]
        if retryFailedOnly {
            initialTargets = session.compactionRetry?.targets(visible: visible, compactions: session.compactions) ?? []
        } else if source == .auto {
            initialTargets = ContextCompaction.selectAutoCompactionTargets(
                visibleMessages: visible,
                compactions: session.compactions,
                compactionsUpdatedAt: session.compactionsUpdatedAt
            )
        } else {
            initialTargets = ContextCompaction.selectBatchCompactionTargets(
                visibleMessages: visible,
                compactions: session.compactions
            )
        }
        guard !initialTargets.isEmpty else { return CompactionOutcome(status: .empty) }

        let initialRevision = sessionRevisions[sessionId]
        let batchID = String(UUID().uuidString.prefix(8))
        let locale = settings.locale
        let worker = SponsoredCompactionWorker(
            source: source, locale: locale, includeImageText: authorization.includeImageText,
            isAllowed: { await authorization.isAllowed(settings) },
            makeRequest: { authorization.request(prompt: $0, system: $1, limit: $2) }
        )

        compactingProgress[sessionId] = CompactionProgress(done: 0, total: initialTargets.count)

        let workerTask = Task<CompactionOutcome, Never> { @MainActor in
            self.beginNetworkKeepAlive()
            defer {
                self.endNetworkKeepAlive()
                self.compactionTasks.removeValue(forKey: sessionId)
                self.compactingProgress.removeValue(forKey: sessionId)
            }

            var queue = initialTargets.map { SponsoredCompactionWorker.Item($0) }
            var completed = 0
            var succeeded = 0
            var failed = 0
            var total = initialTargets.count
            var inFlight = 0
            var circuitBroken = false
            var queuePaused = false
            var expectedRevision = initialRevision
            var expectedSpans = session.compactions
            var acceptedIDs = Set<UUID>()
            var retry = CompactionRetryState(initialTargets)
            var changedDuringRun = false
            AppLogStore.shared.record(.info, source: "chat.compaction", message: "batch=\(batchID) begin blocks=\(total) mode=\(source.rawValue)")
            var firstError: (status: Int?, message: String)? = nil
            // Normal sessions (<= 3 chunks) run sequentially for 100% lossless summary chain continuity;
            // large archives (> 3 chunks) finish the opening Round 1..N anchor first before fanning out 3 workers.
            let baseConcurrency = initialTargets.count <= 3 ? 1 : ContextCompaction.batchCompactConcurrency
            var openingAnchorBarrier = initialTargets.count > 3 && initialTargets.first?.startRoundNumber == 1

            let branchSnapshot = visible
            await withTaskGroup(of: (CompactionTarget, SponsoredCompactionWorker.Result).self) { group in
                func enqueueUpToCapacity(liveSpans: [CompactionSpan]?) {
                    let allowedConcurrency = openingAnchorBarrier ? 1 : baseConcurrency
                    while !Task.isCancelled
                            && !circuitBroken && !queuePaused
                            && inFlight < allowedConcurrency
                            && !queue.isEmpty {
                        let item = queue.removeFirst().resolvingPrevious(in: branchSnapshot, spans: liveSpans)
                        inFlight += 1
                        group.addTask {
                            (item.target, await worker.run(item, visible: branchSnapshot, compactions: liveSpans))
                        }
                    }
                }

                enqueueUpToCapacity(liveSpans: expectedSpans)

                for await (target, result) in group {
                    inFlight = max(0, inFlight - 1)
                    guard authorization.isAllowed(settings) else {
                        changedDuringRun = true
                        circuitBroken = true
                        group.cancelAll()
                        continue
                    }
                    switch result {
                    case .success(let span):
                        if target.startRoundNumber == 1 {
                            openingAnchorBarrier = false
                        }
                        if !Task.isCancelled && !circuitBroken {
                            guard !self.importingHistory,
                                  let index = self.sessionIndex(for: sessionId),
                                  ContextCompaction.canCommit(
                                    target, currentRevision: self.sessionRevisions[sessionId], expectedRevision: expectedRevision,
                                    current: self.sessions[index], expectedSpans: expectedSpans
                                  ) else {
                                changedDuringRun = true
                                circuitBroken = true
                                firstError = (nil, CompactionRejection.changed.message(english: locale == .enUS))
                                group.cancelAll()
                                continue
                            }
                            acceptedIDs.insert(span.id)
                            retry.accept(target)
                            expectedSpans = ContextCompaction.upsertSpan(span, into: expectedSpans)
                            self.sessions[index].compactions = expectedSpans
                            self.sessions[index].compactionRetry = retry.unfinished.isEmpty ? nil : retry
                            self.sessions[index].compactionsUpdatedAt = Date()
                            expectedRevision = self.bumpSessionRevision(sessionId)
                            self.scheduleSave(immediate: true)
                            succeeded += 1
                            AppLogStore.shared.record(
                                .info, source: "chat.compaction",
                                message: "batch=\(batchID) accepted rounds=\(span.coveredRounds) original=\(span.originalTokensEstimate) summary=\(span.summaryTokensEstimate)"
                            )
                        }
                        completed += 1
                    case .split(let parts):
                        if !Task.isCancelled && !circuitBroken {
                            retry.split(target, into: parts.map(\.target))
                            queue.insert(contentsOf: parts, at: 0)
                            if parts.count > 1 {
                                total += (parts.count - 1)
                            }
                        }
                    case .circuitBreaker(let status, let message, let detail):
                        if firstError == nil {
                            firstError = (status, message)
                        }
                        if !circuitBroken {
                            circuitBroken = true
                            AppLogStore.shared.record(
                                .error,
                                source: "chat.compaction",
                                message: "batch=\(batchID) aborted http=\(status)",
                                detail: detail
                            )
                            group.cancelAll()
                        }
                        completed += 1
                    case .failed(let status, let message, let detail, let pause):
                        if target.startRoundNumber == 1 {
                            openingAnchorBarrier = false
                        }
                        // Stop starting more requests after overload or an uncertain result.
                        // In-flight successful chunks still count and are never replayed.
                        if pause { queuePaused = true }
                        if !Task.isCancelled && !circuitBroken {
                            failed += 1
                            if firstError == nil {
                                retry.rejection = CompactionRejection(rawValue: detail)?.rawValue
                                firstError = (status, message)
                            }
                            AppLogStore.shared.record(
                                .error,
                                source: "chat.compaction",
                                message: "batch=\(batchID) rejected rounds=\(target.rounds.count)",
                                detail: detail
                            )
                        }
                        completed += 1
                    case .cancelled:
                        completed += 1
                    }
                    if !Task.isCancelled && !circuitBroken {
                        self.compactingProgress[sessionId] = CompactionProgress(done: completed, total: total)
                    }
                    enqueueUpToCapacity(liveSpans: expectedSpans)
                }
            }

            let userAborted = Task.isCancelled && !circuitBroken
            if !changedDuringRun, !self.importingHistory, let i = self.sessionIndex(for: sessionId),
               self.sessionRevisions[sessionId] == expectedRevision, self.sessions[i].hasLoadedMessages,
               self.sessions[i].compactions == expectedSpans {
                retry.statusCode = firstError?.status
                self.sessions[i].compactionRetry = retry.unfinished.isEmpty ? nil : retry
                if purgeDisabled, !userAborted, !circuitBroken, retry.unfinished.isEmpty, let spans = expectedSpans {
                    self.sessions[i].compactions = ContextCompaction.replacingFullyCoveredDisabled(
                        in: spans, original: session.compactions, visible: visible, acceptedIDs: acceptedIDs
                    )
                }
                self.bumpSessionRevision(sessionId)
                self.scheduleSave(immediate: true)
            }
            AppLogStore.shared.record(
                .info, source: "chat.compaction",
                message: "batch=\(batchID) end accepted=\(succeeded) unfinished=\(total - succeeded) changed=\(changedDuringRun)"
            )
            if userAborted {
                return CompactionOutcome(status: .aborted, succeeded: succeeded, failed: failed, total: total)
            }
            if succeeded == total && failed == 0 && !circuitBroken {
                let includesAttachments = initialTargets.contains { target in
                    target.rounds.contains { !$0.question.files.isEmpty }
                }
                return CompactionOutcome(
                    status: .success, succeeded: succeeded, failed: 0, total: total,
                    hasAttachmentLimits: includesAttachments
                )
            }
            if succeeded > 0 {
                return CompactionOutcome(
                    status: .partial,
                    succeeded: succeeded,
                    failed: max(failed, total - succeeded),
                    total: total,
                    errorCode: firstError?.status,
                    errorMessage: firstError?.message
                )
            }
            return CompactionOutcome(
                status: .failed,
                succeeded: 0,
                failed: max(failed, total),
                total: total,
                errorCode: firstError?.status,
                errorMessage: firstError?.message
            )
        }

        compactionTasks[sessionId] = workerTask
        return await withTaskCancellationHandler {
            await workerTask.value
        } onCancel: {
            workerTask.cancel()
        }
    }

    private func extractNewRules(session: UUID, history: [ChatMessage], question: ChatMessage,
                                 reply: ChatMessage, route: ChatQuotaRoute, settings: SettingsStore) {
        guard settings.automaticRuleExtraction, route.mode == settings.authMode,
              !question.files.isEmpty || history.dropLast().last?.files.isEmpty == false,
              CharacterCreationService.isCompletedReplyForMemory(reply) else { return }
        fixedRules.schedule(session: session, question: question.id, route: route, store: self, settings: settings)
    }

    func saveFixedMemory(_ entry: FixedMemory, session: UUID, replacing original: FixedMemory? = nil) throws {
        guard !importingHistory, let index = sessionIndex(for: session), sessions[index].hasLoadedMessages else {
            throw FixedMemoryError.changed
        }
        try sessions[index].saveFixedMemory(entry, replacing: original)
        bumpSessionRevision(session)
        scheduleSave(immediate: true)
    }

    func removeFixedMemory(_ entry: FixedMemory, session: UUID) throws {
        guard !importingHistory, let index = sessionIndex(for: session), sessions[index].hasLoadedMessages else {
            throw FixedMemoryError.changed
        }
        try sessions[index].removeFixedMemory(entry)
        bumpSessionRevision(session)
        scheduleSave(immediate: true)
    }

    func clearFixedRules(for key: ImageMemoryKey) {
        fixedRules.cancel(key.session)
        guard let index = sessionIndex(for: key.session), sessions[index].hasLoadedMessages else { return }
        let previous = sessions[index].fixedMemoriesUpdatedAt
        sessions[index].discardFixedMemories(referencing: [key.message], file: key.attachment)
        if previous != sessions[index].fixedMemoriesUpdatedAt {
            bumpSessionRevision(key.session)
            scheduleSave(immediate: true)
        }
    }

    @discardableResult
    func removeImage(_ row: ImageMemoryRow, settings: SettingsStore) -> Bool {
        guard !row.external, row.owner == settings.imageMemoryOwner, !row.owner.isEmpty,
              !isGenerating, !importingHistory, !draftStore.preparingSend,
              activeSessionId == row.id.session, let index = sessionIndex(for: row.id.session),
              sessions[index].hasLoadedMessages,
              let original = ImageMemory.source(row.id, in: sessions[index].visibleMessages()),
              original.localFileName == row.file.localFileName,
              let message = sessions[index].messages.firstIndex(where: { $0.id == row.id.message }),
              let file = sessions[index].messages[message].files.firstIndex(where: { $0.id == row.id.attachment }) else {
            return false
        }
        imageMemory.cancel(row.id)
        clearFixedRules(for: row.id)
        stopCompaction(row.id.session)
        sessions[index].messages[message].files.remove(at: file)
        bumpSessionRevision(row.id.session)
        scheduleSave(immediate: true)
        if let name = original.localFileName {
            discardedDraftFiles.insert(name)
            Task { await retryHistoryCleanup() }
        }
        return true
    }

    func setAttachmentMemoryExcluded(
        _ excluded: Bool, sessionID: UUID?, messageID: UUID, fileIndex: Int, fileID: String
    ) {
        guard let sessionID, activeSessionId == sessionID, !importingHistory, !isGenerating, !draftStore.preparingSend,
              let s = sessions.firstIndex(where: { $0.id == sessionID }), sessions[s].hasLoadedMessages,
              let m = sessions[s].messages.firstIndex(where: { $0.id == messageID && $0.role == .user }),
              sessions[s].messages[m].files.indices.contains(fileIndex),
              sessions[s].messages[m].files[fileIndex].id == fileID else { return }
        stopCompaction(sessionID)
        imageMemory.cancel(ImageMemoryKey(session: sessionID, message: messageID, attachment: fileID))
        fixedRules.cancel(sessionID)
        sessions[s].messages[m].files[fileIndex].excludeFromMemory = excluded ? true : nil
        bumpSessionRevision(sessionID)
        scheduleSave(immediate: true)
        showToast(excluded ? "后续历史和压缩将跳过此附件，已经发送的内容和现有摘要会保留。" : "后续历史和压缩可再次使用此附件。")
    }

    func updateCompactionSummary(sessionId: UUID, spanId: UUID, summary: String, title: String? = nil) {
        let cleaned = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
              var list = sessions[sIdx].compactions,
              let spanIdx = list.firstIndex(where: { $0.id == spanId })
        else { return }
        let now = Date()
        if let title {
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTitle.isEmpty { list[spanIdx].title = trimmedTitle }
        }
        list[spanIdx].summary = cleaned
        list[spanIdx].summaryTokensEstimate = ContextCompaction.estimateTextTokens(cleaned)
        list[spanIdx].editedByUser = true
        list[spanIdx].updatedAt = now
        sessions[sIdx].compactions = list
        sessions[sIdx].compactionsUpdatedAt = now
        bumpSessionRevision(sessionId)
        scheduleSave(immediate: true)
    }

    func deleteCompactionSpan(sessionId: UUID, spanId: UUID) {
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        let res = ContextCompaction.disableSpan(id: spanId, in: sessions[sIdx].compactions)
        guard res.changed else { return }
        sessions[sIdx].compactions = res.spans
        sessions[sIdx].compactionsUpdatedAt = Date()
        bumpSessionRevision(sessionId)
        scheduleSave(immediate: true)
    }

    @discardableResult
    func clearSessionCompactions(_ sessionId: UUID) -> Int {
        stopCompaction(sessionId)
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionId }) else { return 0 }
        let res = ContextCompaction.disableAllSpans(in: sessions[sIdx].compactions)
        guard res.disabledCount > 0 || sessions[sIdx].compactionRetry != nil else { return 0 }
        sessions[sIdx].compactions = res.spans
        sessions[sIdx].compactionRetry = nil
        sessions[sIdx].autoCompact = false
        sessions[sIdx].compactionsUpdatedAt = Date()
        bumpSessionRevision(sessionId)
        scheduleSave(immediate: true)
        return res.disabledCount
    }

    @discardableResult
    func restoreDisabledCompactions(_ sessionId: UUID) -> Int {
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionId }) else { return 0 }
        let res = ContextCompaction.enableDisabledSpans(in: sessions[sIdx].compactions)
        guard res.enabledCount > 0 else { return 0 }
        stopCompaction(sessionId)
        sessions[sIdx].compactions = res.spans
        sessions[sIdx].compactionsUpdatedAt = Date()
        bumpSessionRevision(sessionId)
        scheduleSave(immediate: true)
        return res.enabledCount
    }

    /// 生成携带当前会话阶段记忆与近期原文衔接的新接力会话，自动继承原会话的角色/剧组绑定并将接力提示词预填至新会话草稿框。
    @discardableResult
    func startHandoffSession(_ sessionId: UUID) async -> Bool {
        guard !committingImport, !importingHistory, !isGenerating, !draftStore.preparingSend,
              activeSessionId == sessionId, requireResolvedRole(sessionId),
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
              sessions[sIdx].hasLoadedMessages
        else { return false }
        let handoffText = ContextCompaction.buildSessionHandoffText(
            visibleMessages: currentVisibleMessages(for: sIdx),
            compactions: sessions[sIdx].compactions
        )
        guard !handoffText.isEmpty else { return false }
        let revision = sessionRevisions[sessionId]
        do {
            guard let target = try await Self.stageHandoff(
                text: handoffText, source: sessionId, drafts: draftStore, studio: studioStore,
                isCurrent: {
                    self.activeSessionId == sessionId && self.sessionRevisions[sessionId] == revision
                        && !self.committingImport && !self.importingHistory && !self.isGenerating && !self.draftStore.preparingSend
                }
            ) else { return false }
            sessions.insert(target, at: 0)
            loadedSessionIds.insert(target.id)
            rebuildSessionIndexMap()
            bumpSessionRevision(target.id)
            activeSessionId = target.id
            listStore.sync(from: sessions)
            scheduleSave(immediate: true)
            return true
        } catch {
            showToast("接力会话未创建，请检查角色或项目和存储空间后重试")
            return false
        }
    }

    /// Keep the unrelated new-chat draft (including uploads in flight) under its
    /// original key. A handoff starts with just the text the user chose to carry.
    static func stageHandoff(
        text: String, source: UUID, drafts: DraftStore, studio: CharacterStudioStore, isCurrent: () -> Bool
    ) async throws -> ChatSession? {
        guard !text.isEmpty, studio.canResolveRole(for: source), isCurrent() else { return nil }
        var target = ChatSession()
        if let role = studio.activeBinding(for: source) {
            let binding = try await studio.persistBinding(target.id, from: role)
            guard isCurrent(), studio.canResolveRole(for: source), studio.activeBinding(for: source) == role else {
                studio.discardUnusedBinding(binding)
                return nil
            }
            if role.mode == .characterChat {
                target.title = studio.characterById(role.characterId)?.name ?? ""
                target.autoCompact = true
            }
            studio.publishBinding(binding, consumePending: false)
        }
        drafts.setText(text, for: target.id)
        return target
    }

    /// Lazily materializes an empty active session when the user configures per-session options
    /// (such as Auto-Compact) inside Session Settings before sending the first message.
    @discardableResult
    func ensureActiveSessionForSettings() -> UUID {
        if let existing = activeSessionId {
            return existing
        }
        let created = ChatSession(
            id: UUID(),
            title: "",
            messages: [],
            createdAt: Date(),
            updatedAt: Date(),
            isPinned: false
        )
        sessions.insert(created, at: 0)
        pendingSettingsSessionId = created.id
        loadedSessionIds.insert(created.id)
        rebuildSessionIndexMap()
        bumpSessionRevision(created.id)
        activeSessionId = created.id
        listStore.sync(from: sessions)
        scheduleSave(immediate: true)
        return created.id
    }

    func setSessionAutoCompact(_ sessionId: UUID, enabled: Bool, settings: SettingsStore? = nil) {
        if enabled, let settings, !settings.autoCompactEnabled {
            settings.autoCompactEnabled = true
        }
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
              sessions[sIdx].hasLoadedMessages
        else { return }
        if (sessions[sIdx].autoCompact == true) == enabled { return }
        sessions[sIdx].autoCompact = enabled
        bumpSessionRevision(sessionId)
        scheduleSave(immediate: true)
    }

    func disableAllAutoCompact(settings: SettingsStore) {
        settings.autoCompactEnabled = false
        for id in Array(compactionTasks.keys) { stopCompaction(id) }
        for idx in sessions.indices where sessions[idx].autoCompact == true {
            sessions[idx].autoCompact = false
            bumpSessionRevision(sessions[idx].id)
        }
        let message = settings.locale == .zhCN
            ? "已全局关闭所有对话的自动压缩" : "Auto compaction disabled for all chats"
        persistCompactionChanges(clearSpans: false, localChanged: 0, locale: settings.locale) { [weak self] _ in
            self?.showToast(message)
        }
    }

    func clearAllHistoryCompactions(settings: SettingsStore, completion: (@MainActor @Sendable (Int) -> Void)? = nil) {
        compactionWipeGeneration &+= 1
        settings.autoCompactEnabled = false
        for id in Array(compactionTasks.keys) { stopCompaction(id) }
        let now = Date()
        var memChanged = 0
        for idx in sessions.indices {
            let res = ContextCompaction.disableAllSpans(in: sessions[idx].compactions)
            if sessions[idx].autoCompact == true || res.disabledCount > 0 || sessions[idx].compactionRetry != nil {
                sessions[idx].autoCompact = false
                sessions[idx].compactionRetry = nil
                if res.disabledCount > 0 {
                    sessions[idx].compactions = res.spans
                    sessions[idx].compactionsUpdatedAt = now
                }
                bumpSessionRevision(sessions[idx].id)
                memChanged += 1
            }
        }
        persistCompactionChanges(clearSpans: true, localChanged: memChanged, locale: settings.locale, completion: completion)
    }

    private func persistCompactionChanges(
        clearSpans: Bool, localChanged: Int, locale: AppLocale,
        completion: (@MainActor @Sendable (Int) -> Void)?
    ) {
        guard !NuwaUITestMode.isStressTestEnabled else { completion?(localChanged); return }
        let url = Self.storageURL
        Self.persistenceQueue.async { [weak self] in
            let result = Result { try Self.persistence.updateAllCompactions(clearSpans: clearSpans, legacyURL: url) }
            Task { @MainActor [weak self] in
                switch result {
                case .success(let changed):
                    completion?(max(localChanged, changed))
                case .failure(let error):
                    AppLogStore.shared.record(.error, source: "chat.compaction.settings", message: ClientDiagnostics.failure(error))
                    self?.showToast(locale == .enUS
                        ? "Some chats could not be updated. Check device storage and retry."
                        : "部分对话未能更新，请检查设备存储空间后重试")
                }
            }
        }
        scheduleSave(immediate: true)
    }

    // MARK: - Import / Export / Share Link / Pending Migration / iCloud Auto-Backup

    private static func friendlyStreamErrorMessage(_ error: Error, locale: AppLocale, receivedContent: Bool = true) -> String {
        if let aiErr = error as? AIClientError {
            return aiErr.localizedDescription
        }
        let isEn = locale == .enUS
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                return isEn ? "No internet connection. Check Wi-Fi or cellular data and retry." : "网络未连接，请检查 Wi-Fi 或移动数据后重试"
            case .cannotFindHost, .dnsLookupFailed:
                return isEn ? "Unable to resolve server address. Check your network or DNS and retry." : "无法解析服务器域名，请检查网络、DNS 或代理设置后重试"
            case .timedOut:
                return isEn ? "Connection timed out. The server responded slowly—please retry." : "网络连接超时，服务端响应较慢，请稍后重试"
            case .cannotConnectToHost:
                return isEn ? "Unable to reach the server. Check your network or proxy settings." : "无法连接到服务器，请检查网络或代理设置后重试"
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot:
                return isEn ? "Secure TLS connection failed. Check your network or system clock." : "安全连接（TLS/SSL）建立失败，请检查网络环境或系统时间后重试"
            case .networkConnectionLost:
                if !receivedContent {
                    return isEn ? "Connection dropped before the server responded. Please retry." : "网络连接意外断开，未能收到服务端响应，请稍后重试"
                }
                return isEn ? "Connection dropped before the reply finished. Please retry." : "连接中途意外断开，未能完整接收回复，请稍后重试"
            default:
                break
            }
        }
        let desc = error.localizedDescription
        return desc.isEmpty
            ? (isEn ? "Network connection interrupted. Please retry." : "网络连接中断，请检查网络状况后重试")
            : desc
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                toastMessage = nil
            }
        }
    }

    /// 检查并自动消费网页一键迁移控制器写入 `UserDefaults` 的待导入导出包路径，导入成功后清理临时 ZIP 与持久化标记。
    func checkPendingMigration() {
        guard historyLoaded, !consumingPendingMigration, !importingHistory else { return }
        guard let pendingPath = UserDefaults.standard.string(forKey: MigrationWebViewController.keyPendingPath),
              !pendingPath.isEmpty
        else { return }

        consumingPendingMigration = true
        guard FileManager.default.fileExists(atPath: pendingPath) else {
            UserDefaults.standard.removeObject(forKey: MigrationWebViewController.keyPendingPath)
            UserDefaults.standard.removeObject(forKey: MigrationWebViewController.keyPendingName)
            consumingPendingMigration = false
            return
        }
        importFromFilePath(pendingPath) { [weak self] succeeded in
            if succeeded { try? FileManager.default.removeItem(atPath: pendingPath) }
            self?.consumingPendingMigration = false
        }
    }

    func exportSingleSessionZipURL(_ id: UUID) async throws -> URL {
        let session = try await sessionForSharing(id)
        let fileName = DeepSeekZipExporter.singleSessionFileName(title: session.title)
        return try await Task.detached(priority: .userInitiated) {
            try DeepSeekZipExporter.writeTemporaryZipFile(fileName: fileName, sessions: [session])
        }.value
    }

    func exportSelectedSessionsZipURL(_ ids: Set<UUID>) async throws -> URL {
        guard historyLoaded else { throw HistoryUnavailable() }
        if ids.count == 1, let single = ids.first {
            return try await exportSingleSessionZipURL(single)
        }
        let selected = sessions.filter { ids.contains($0.id) }
        guard !selected.isEmpty else { throw HistoryUnavailable() }
        let url = Self.storageURL
        let fileName = DeepSeekZipExporter.defaultFileName()
        return try await Task.detached(priority: .userInitiated) {
            try ChatHistoryPersistence.withSessionLoader(legacyURL: url, consistentSnapshot: true) { read in
                try DeepSeekZipExporter.writeTemporaryZipFile(fileName: fileName, sessions: selected) { record in
                    guard !record.hasLoadedMessages else { return record }
                    var session = try read(record.id)
                    session.applyMetadata(from: record)
                    return session
                }
            }
        }.value
    }

    func exportSelectedRoundsURL(
        sessionId: UUID,
        roundIndices: Set<Int>,
        asMarkdown: Bool,
        options: MarkdownExportOptions = MarkdownExportOptions()
    ) async throws -> URL {
        let session = try await sessionForSharing(sessionId)
        let allRounds = ContextCompaction.contextRounds(in: session.visibleMessages())
        let chosen = allRounds.enumerated().compactMap { idx, r in
            roundIndices.contains(idx) ? r : nil
        }
        guard !chosen.isEmpty else { throw HistoryUnavailable() }
        let cleanTitle = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeStem = (cleanTitle.isEmpty ? "精选对话" : cleanTitle)
            .replacingOccurrences(of: #"[\\/:*?"<>|\r\n\t]+"#, with: "_", options: .regularExpression)
            .prefix(32)

        return try await Task.detached(priority: .userInitiated) {
            if asMarkdown {
                // 自选轮次 Markdown 文档：文档头轮数取选中轮数，深度思考 / 时间行由设置传入的选项控制
                let md = DeepSeekZipExporter.markdownDocument(
                    title: cleanTitle.isEmpty ? "Nuwa 对话记录" : cleanTitle,
                    rounds: chosen,
                    options: options
                )
                let outURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("nuwa-\(safeStem)-\(chosen.count)rounds.md")
                try? FileManager.default.removeItem(at: outURL)
                try Data(md.utf8).write(to: outURL, options: [.atomic])
                return outURL
            } else {
                var msgs: [ChatMessage] = []
                var prevId: UUID? = nil
                for r in chosen {
                    let qId = UUID()
                    let aId = UUID()
                    let q = ChatMessage(
                        id: qId,
                        parentId: prevId,
                        selectedChildId: aId,
                        role: r.question.role,
                        content: r.question.content,
                        reasoning: r.question.reasoning,
                        thinkingSeconds: r.question.thinkingSeconds,
                        files: r.question.files,
                        blocks: r.question.blocks,
                        status: r.question.status,
                        stopReason: r.question.stopReason,
                        thinkingEnabled: r.question.thinkingEnabled,
                        searchEnabled: r.question.searchEnabled,
                        prefixEnabled: r.question.prefixEnabled,
                        latestReminder: r.question.latestReminder,
                        recalledMemory: r.question.recalledMemory,
                        usage: r.question.usage,
                        createdAt: r.question.createdAt,
                        errorMessage: r.question.errorMessage
                    )
                    let a = ChatMessage(
                        id: aId,
                        parentId: qId,
                        selectedChildId: nil,
                        role: r.reply.role,
                        content: r.reply.content,
                        reasoning: r.reply.reasoning,
                        thinkingSeconds: r.reply.thinkingSeconds,
                        files: r.reply.files,
                        blocks: r.reply.blocks,
                        status: r.reply.status,
                        stopReason: r.reply.stopReason,
                        thinkingEnabled: r.reply.thinkingEnabled,
                        searchEnabled: r.reply.searchEnabled,
                        prefixEnabled: r.reply.prefixEnabled,
                        latestReminder: r.reply.latestReminder,
                        recalledMemory: r.reply.recalledMemory,
                        usage: r.reply.usage,
                        createdAt: r.reply.createdAt,
                        errorMessage: r.reply.errorMessage,
                        replyEdit: r.reply.replyEdit
                    )
                    msgs.append(q)
                    msgs.append(a)
                    prevId = aId
                }
                if msgs.count >= 2 {
                    for idx in 0..<(msgs.count - 1) where msgs[idx].selectedChildId == nil {
                        msgs[idx].selectedChildId = msgs[idx + 1].id
                    }
                }
                let partial = ChatSession(
                    id: UUID(),
                    title: cleanTitle.isEmpty ? "精选对话" : cleanTitle,
                    rootMessageId: msgs.first?.id,
                    messages: msgs,
                    createdAt: session.createdAt,
                    updatedAt: Date()
                )
                let fileName = DeepSeekZipExporter.singleSessionFileName(title: partial.title)
                return try DeepSeekZipExporter.writeTemporaryZipFile(fileName: fileName, sessions: [partial])
            }
        }.value
    }

    func exportAllSessionsZipURL(includePrivateData: Bool = false) async throws -> URL {
        guard historyLoaded else { throw HistoryUnavailable() }
        let snapshot = persistenceSnapshot(sessions).sessions
        let url = Self.storageURL
        let fileName = DeepSeekZipExporter.defaultFileName()
        return try await Task.detached(priority: .userInitiated) {
            try ChatHistoryPersistence.withSessionLoader(legacyURL: url, consistentSnapshot: true) { read in
                try DeepSeekZipExporter.writeTemporaryZipFile(fileName: fileName, sessions: snapshot, includePrivateData: includePrivateData) { record in
                    guard !record.hasLoadedMessages else { return record }
                    var session = try read(record.id)
                    session.applyMetadata(from: record)
                    return session
                }
            }
        }.value
    }

    /// 导出单个会话为 Markdown 临时文档；`options` 由调用方在触发导出时从设置读取（深度思考 / 消息时间），缺省为契约默认值。
    func exportSingleSessionMarkdownURL(
        _ id: UUID,
        options: MarkdownExportOptions = MarkdownExportOptions()
    ) async throws -> URL {
        let session = try await sessionForSharing(id)
        let fileName = DeepSeekZipExporter.markdownFileName(singleTitle: session.title)
        return try await Task.detached(priority: .userInitiated) {
            try DeepSeekZipExporter.writeTemporaryMarkdownFile(fileName: fileName, sessions: [session], options: options)
        }.value
    }

    /// 导出选中的多个会话为单份 Markdown 临时文档（单个会话时委托单会话导出）；`options` 由调用方从设置读取。
    func exportSelectedSessionsMarkdownURL(
        _ ids: Set<UUID>,
        options: MarkdownExportOptions = MarkdownExportOptions()
    ) async throws -> URL {
        guard historyLoaded else { throw HistoryUnavailable() }
        if ids.count == 1, let single = ids.first {
            return try await exportSingleSessionMarkdownURL(single, options: options)
        }
        let selected = sessions.filter { ids.contains($0.id) }
        guard !selected.isEmpty else { throw HistoryUnavailable() }
        let url = Self.storageURL
        let fileName = DeepSeekZipExporter.markdownFileName(singleTitle: nil)
        return try await Task.detached(priority: .userInitiated) {
            try ChatHistoryPersistence.withSessionLoader(legacyURL: url, consistentSnapshot: true) { read in
                try DeepSeekZipExporter.writeTemporaryMarkdownFile(fileName: fileName, sessions: selected, options: options) { record in
                    guard !record.hasLoadedMessages else { return record }
                    var session = try read(record.id)
                    session.applyMetadata(from: record)
                    return session
                }
            }
        }.value
    }

    /// 导出全部会话为单份 Markdown 临时文档；`options` 由调用方在触发导出时从设置读取，`.zip` 备份路径不受影响。
    func exportAllSessionsMarkdownURL(options: MarkdownExportOptions = MarkdownExportOptions()) async throws -> URL {
        guard historyLoaded else { throw HistoryUnavailable() }
        let snapshot = persistenceSnapshot(sessions).sessions
        guard !snapshot.isEmpty else { throw HistoryUnavailable() }
        let url = Self.storageURL
        let fileName = DeepSeekZipExporter.markdownFileName(singleTitle: nil)
        return try await Task.detached(priority: .userInitiated) {
            try ChatHistoryPersistence.withSessionLoader(legacyURL: url, consistentSnapshot: true) { read in
                try DeepSeekZipExporter.writeTemporaryMarkdownFile(fileName: fileName, sessions: snapshot, options: options) { record in
                    guard !record.hasLoadedMessages else { return record }
                    var session = try read(record.id)
                    session.applyMetadata(from: record)
                    return session
                }
            }
        }.value
    }

    private func scheduleParallelTitleGeneration(
        sessionId: UUID,
        provisionalTitle: String,
        settings: SettingsStore,
        useAccount: Bool,
        apiProtocol: ApiProtocol,
        baseUrl: String,
        secret: String,
        model: String,
        question: String
    ) {
        guard !manuallyRenamedSessions.contains(sessionId), !secret.isEmpty, !question.isEmpty else { return }
        let locale = settings.locale
        titleTasks.replace(for: sessionId, generate: {
            await ChatTitleGenerator.generate(
                useAccount: useAccount,
                apiProtocol: apiProtocol,
                baseUrl: baseUrl,
                secret: secret,
                model: model,
                locale: locale,
                question: question
            )
        }, apply: { [weak self] generated in
            guard let self, let generated, !generated.isEmpty,
                  !self.manuallyRenamedSessions.contains(sessionId),
                  let idx = self.sessionIndex(for: sessionId) else { return }
            let currentTitle = self.sessions[idx].title.trimmingCharacters(in: .whitespacesAndNewlines)
            let firstUser = self.sessions[idx].messages.first(where: { $0.role == .user })
            let stillProvisional = currentTitle.isEmpty ||
                currentTitle == provisionalTitle ||
                ChatTitleGenerator.isProvisionalTitle(currentTitle, firstUserMessage: firstUser)
            guard stillProvisional else { return }
            guard generated != self.sessions[idx].title else { return }
            self.sessions[idx].title = generated
            self.listStore.sync(from: self.sessions)
            self.searchIndex.indexSessionTitleOnlyAsync(
                sessionId: sessionId,
                title: generated,
                updatedAt: self.sessions[idx].updatedAt.timeIntervalSince1970
            )
            self.scheduleSave()
        })
    }

    private enum ManualTitleResult: Sendable {
        case unavailable
        case noContent
        case generated(String?)
    }

    /// 用户手动触发「AI 生成标题」：依据首条用户输入需求调用当前激活渠道重新总结并写回会话概括标题。
    func regenerateSessionTitle(_ sessionId: UUID, settings: SettingsStore) {
        let locale = settings.locale
        guard !studioStore.isCharacterSession(sessionId) else { return }
        guard settings.hasActiveCredential else {
            showToast(L10n.t("aiTitleFailed", locale: locale))
            return
        }
        // A previous rename permits an explicit new request. A later rename cancels this exact task.
        guard !committingImport else { return }
        titleTasks.replace(for: sessionId, generate: { [weak self] () async -> ManualTitleResult in
            guard let self, let loaded = try? await self.sessionForSharing(sessionId),
                  !Task.isCancelled else { return .unavailable }
            let firstUser = loaded.visibleMessages().first(where: { $0.role == .user })
            let qText = firstUser.map(ChatTitleGenerator.questionSummary) ?? ""
            guard !qText.isEmpty else { return .noContent }
            self.showToast(L10n.t("aiGeneratingTitle", locale: locale))
            let useAccount = settings.isUsingDeepSeekAccount
            let apiProtocol = settings.effectiveProtocol
            let baseUrl = settings.effectiveBaseUrl
            let secret = settings.activeSecret
            let model = settings.effectiveModel(thinkingEnabled: false)
            let generated = await ChatTitleGenerator.generate(
                useAccount: useAccount,
                apiProtocol: apiProtocol,
                baseUrl: baseUrl,
                secret: secret,
                model: model,
                locale: locale,
                question: qText
            )
            return .generated(generated)
        }, apply: { [weak self] result in
            guard let self else { return }
            if case .noContent = result {
                self.showToast(L10n.t("aiTitleNoContent", locale: locale))
                return
            }
            guard case .generated(let title) = result else { return }
            guard let generated = title, !generated.isEmpty else {
                self.showToast(L10n.t("aiTitleFailed", locale: locale))
                return
            }
            guard let latestIdx = self.sessionIndex(for: sessionId) else { return }
            self.sessions[latestIdx].title = generated
            self.sessions[latestIdx].updatedAt = Date()
            self.listStore.sync(from: self.sessions)
            self.searchIndex.indexSessionTitleOnlyAsync(
                sessionId: sessionId,
                title: generated,
                updatedAt: self.sessions[latestIdx].updatedAt.timeIntervalSince1970
            )
            self.scheduleSave()
            self.showToast(L10n.t("aiTitleUpdated", locale: locale).replacingOccurrences(of: "{title}", with: generated))
        })
    }

    /// 统一本地文件导入入口：优先自动嗅探并分流 SillyTavern PNG/CHARX 角色卡与 Nuwa Studio 项目/世界书 JSON，其余文件走流式暂存缓冲池解析并以四态保护规则增量合并进聊天历史。
    func importFromFileWithOutcome(_ url: URL) async throws -> SessionImportOutcome {
        guard historyLoaded else { throw HistoryUnavailable() }
        guard !importingHistory else { throw HistoryImportInProgress() }
        importingHistory = true
        importProgress = ImportProgress(phase: .reading, sessions: 0, images: 0)
        defer {
            importingHistory = false
            importProgress = nil
        }
        // Auto-detect Nuwa Studio full backup / project / worldbook / SillyTavern PNG/CHARX/JSON cards first!
        let studioPayloadOrCard: (StudioPackagePayload?, ImportedCharacterDraft?) = await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else {
                return (nil, nil)
            }
            if CharacterCardImageCodec.isPngBytes(data),
               let cardDraft = CharacterCardImageCodec.parsePngCardBytes(data) {
                return (nil, cardDraft)
            }
            if CharacterCardImageCodec.isZipBytes(data),
               let charxDraft = CharacterCardImageCodec.parseCharxBytes(data) {
                return (nil, charxDraft)
            }
            let probe = DeepSeekZipImporter.probeArchiveData(data)
            if probe.kind == .json,
               let rawStr = String(data: data, encoding: .utf8),
               let studioPayload = StudioPackageCodec.importProjectOrWorldbookJson(rawStr) {
                return (studioPayload, nil)
            }
            return (nil, nil)
        }.value

        if let cardDraft = studioPayloadOrCard.1 {
            let avatarPath = cardDraft.avatarImageBytes.flatMap { CharacterStudioStore.saveAvatarImageData($0) }
            defer { studioStore.discardStagedAvatars([avatarPath]) }
            let card = CharacterCard(
                name: cardDraft.name,
                aliases: cardDraft.aliases,
                avatarPreset: .inkSword,
                avatarUri: avatarPath,
                persona: cardDraft.persona,
                openingGreeting: cardDraft.openingGreeting
            )
            try await studioStore.saveCharacter(
                card,
                embeddedWorldbook: cardDraft.embeddedWorldbook,
                embeddedWorldbookName: cardDraft.worldbookName
            )
            let loreNote = cardDraft.embeddedWorldbook.isEmpty ? "" : "（含 \(cardDraft.embeddedWorldbook.count) 条世界书）"
            return SessionImportOutcome(
                addedCount: 0,
                updatedCount: 0,
                branchedCount: 0,
                skippedCount: 0,
                focusSessionId: nil,
                studioSummary: "已导入角色卡「\(card.name)」\(loreNote)"
            )
        }
        if let studioPayload = studioPayloadOrCard.0 {
            try await studioStore.applyImportedStudioPayload(studioPayload)
            let groupCount = studioPayload.uniqueGroups.count
            let parts = [
                groupCount > 0 ? "\(groupCount) 个项目" : nil,
                studioPayload.characters.isEmpty ? nil : "\(studioPayload.characters.count) 个角色",
                studioPayload.worldbook.isEmpty ? nil : "\(studioPayload.worldbook.count) 条世界书",
            ].compactMap { $0 }
            return SessionImportOutcome(
                addedCount: 0,
                updatedCount: 0,
                branchedCount: 0,
                skippedCount: 0,
                focusSessionId: nil,
                studioSummary: "已导入创作数据：\(parts.joined(separator: "、"))"
            )
        }

        let parsed: ArchiveImportBatch = try await Task.detached(priority: .userInitiated) { [weak self] in
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let probe = DeepSeekZipImporter.probeArchiveData(data)
            do {
                switch probe.kind {
                case .empty:
                    throw DeepSeekZipError.emptyFile
                case .htmlOrXml:
                    throw DeepSeekZipError.htmlOrErrorPage
                case .rar:
                    throw DeepSeekZipError.unsupportedArchiveFormat("RAR")
                case .sevenZip:
                    throw DeepSeekZipError.unsupportedArchiveFormat("7z")
                case .zip, .zipWithPreamble:
                    return try DeepSeekZipImporter.prepareArchive(data) { sessionsCount, imagesCount in
                        Task { @MainActor [weak self] in
                            self?.importProgress = ImportProgress(phase: .reading, sessions: sessionsCount, images: imagesCount)
                        }
                    }
                case .json:
                    let direct = DeepSeekZipImporter.parseDirectJsonData(data)
                    guard !direct.isEmpty else { throw DeepSeekZipError.noSessionsFound }
                    return ArchiveImportBatch(records: direct)
                case .unknown:
                    throw DeepSeekZipError.invalidArchive
                }
            } catch {
                let category = ClientDiagnostics.failure(error)
                Task { @MainActor in
                    AppLogStore.shared.record(.error, source: "import.file", message: "bytes=\(data.count) \(category)")
                }
                throw error
            }
        }.value
        let current = importProgress
        importProgress = ImportProgress(
            phase: .merging,
            sessions: max(parsed.records.count, current?.sessions ?? 0),
            images: current?.images ?? 0
        )
        return try await commitImportedSessions(parsed.records, staging: parsed.staging)
    }

    func importFromFilePath(_ path: String, onFinished: ((Bool) -> Void)? = nil) {
        Task {
            var succeeded = false
            defer { onFinished?(succeeded) }
            do {
                let outcome = try await importFromFileWithOutcome(URL(fileURLWithPath: path))
                if UserDefaults.standard.string(forKey: MigrationWebViewController.keyPendingPath) == path {
                    UserDefaults.standard.removeObject(forKey: MigrationWebViewController.keyPendingPath)
                    UserDefaults.standard.removeObject(forKey: MigrationWebViewController.keyPendingName)
                }
                showToast(Self.importSummaryToast(for: outcome, singleShare: false))
                succeeded = true
            } catch {
                AppLogStore.shared.record(.error, source: "migration.import", message: ClientDiagnostics.failure(error))
                showToast("导入失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Incoming External Files (Share Extension App Group, WeChat "Open In", iOS Proximity AirDrop .nuwa)

    /// Unified URL entrypoint for `NuwaApp.onOpenURL`: handles `nuwa://share?token=...` from the
    /// Share Extension (including Row 1 Siri Share Suggestions) as well as direct `.zip`/`.json`/`.nuwa` file URLs.
    func handleIncomingURL(_ url: URL, settings: SettingsStore) {
        if url.scheme?.lowercased() == NuwaShareGroup.urlScheme {
            if let token = NuwaShareGroup.token(from: url) {
                consumeAppGroupShare(token: token, settings: settings)
            }
            return
        }
        if url.isFileURL {
            handleIncomingFileURL(url)
        }
    }

    /// 按时间升序扫描并依次消费 App Group `ShareInbox` 中由系统分享扩展投递的所有待处理交接事务。
    func consumePendingAppGroupShares(settings: SettingsStore) {
        guard historyLoaded, !processingShareImport, !importingHistory else { return }
        NuwaShareGroup.cleanupStaleInboxEntries()
        guard let inbox = NuwaShareGroup.shareInboxURL,
              let entries = try? FileManager.default.contentsOfDirectory(
                at: inbox,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
              )
        else { return }
        let sorted = entries.sorted { lhs, rhs in
            let d1 = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let d2 = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return d1.timeIntervalSinceReferenceDate < d2.timeIntervalSinceReferenceDate
        }
        for folder in sorted {
            if processingShareImport { break }
            consumeAppGroupShare(token: folder.lastPathComponent, settings: settings)
        }
    }

    private func consumeAppGroupShare(token: String, settings: SettingsStore) {
        guard historyLoaded, !processingShareImport, !importingHistory, !consumedShareTokens.contains(token),
              let handoff = NuwaShareGroup.handoff(forToken: token) else { return }
        let manifest = handoff.manifest
        let fileURLs = handoff.files
        consumedShareTokens.insert(token)
        ShareSuggestionDonor.donateUsage(mode: manifest.mode)

        switch manifest.mode {
        case .import:
            if !fileURLs.isEmpty {
                processingShareImport = true
                Task { [weak self] in
                    guard let self else { return }
                    defer {
                        self.processingShareImport = false
                        self.consumePendingAppGroupShares(settings: settings)
                    }
                    var totalAdded = 0
                    var totalUpdated = 0
                    var totalBranched = 0
                    var totalSkipped = 0
                    var lastFocus: UUID?
                    var recovery: String?
                    var lastError: Error?
                    for fileURL in fileURLs {
                        do {
                            let outcome = try await self.importFromFileWithOutcome(fileURL)
                            totalAdded += outcome.addedCount
                            totalUpdated += outcome.updatedCount
                            totalBranched += outcome.branchedCount
                            totalSkipped += outcome.skippedCount
                            recovery = outcome.archiveRecovery ?? recovery
                            if let focus = outcome.focusSessionId { lastFocus = focus }
                        } catch {
                            lastError = error
                            AppLogStore.shared.record(.error, source: "shareExt.import", message: ClientDiagnostics.failure(error))
                        }
                    }
                    let combined = SessionImportOutcome(
                        addedCount: totalAdded,
                        updatedCount: totalUpdated,
                        branchedCount: totalBranched,
                        skippedCount: totalSkipped,
                        focusSessionId: lastFocus,
                        archiveRecovery: lastError == nil ? recovery : "有备份文件导入失败"
                    )
                    let singleNuwa = fileURLs.count == 1
                        && fileURLs[0].pathExtension.lowercased() == NuwaShareTypes.sessionExtension
                    if lastError == nil {
                        NuwaShareGroup.removeHandoff(forToken: token)
                    } else {
                        self.consumedShareTokens.remove(token)
                    }
                    if combined.importedCount > 0 || lastError == nil {
                        if (singleNuwa || combined.importedCount == 1), let focusId = combined.focusSessionId {
                            self.activeSessionId = focusId
                        }
                        self.showToast(Self.importSummaryToast(for: combined, singleShare: singleNuwa || combined.importedCount == 1))
                    } else if let lastError {
                        self.showToast("导入失败：\(lastError.localizedDescription)")
                    }
                }
            } else if let text = manifest.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                processingShareImport = true
                Task { [weak self] in
                    guard let self else { return }
                    defer {
                        self.processingShareImport = false
                        self.consumePendingAppGroupShares(settings: settings)
                    }
                    do {
                        let result = try await self.importFromLink(text)
                        NuwaShareGroup.removeHandoff(forToken: token)
                        switch result {
                        case .share(let session):
                            self.showToast("已导入「\(session.title)」")
                        case .archive(let outcome):
                            self.showToast(Self.importSummaryToast(for: outcome, singleShare: false))
                        }
                    } catch {
                        self.consumedShareTokens.remove(token)
                        self.showToast("导入失败：\(error.localizedDescription)")
                    }
                }
            } else {
                NuwaShareGroup.removeHandoff(forToken: handoff.manifest.token)
                showToast("未找到可导入的对话备份文件")
            }

        case .chat:
            shareToChatFocusToken += 1
            guard settings.hasChatCredential else {
                NuwaShareGroup.removeHandoff(forToken: handoff.manifest.token)
                showToast("请先登录账号或配置 API Key 后再添加到对话")
                return
            }
            let targetSession = activeSessionId
            if let text = manifest.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                let existingText = draftStore.draft(for: targetSession).text
                let mergedText = existingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? text
                    : "\(existingText)\n\(text)"
                draftStore.setText(mergedText, for: targetSession)
            }
            guard !fileURLs.isEmpty else {
                NuwaShareGroup.removeHandoff(forToken: handoff.manifest.token)
                if !(manifest.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    showToast("已添加到当前对话")
                }
                return
            }
            let currentCount = draftStore.draft(for: targetSession).attachments.count
            let remainingSlots = max(0, AttachmentStore.maxCount - currentCount)
            guard remainingSlots > 0 else {
                NuwaShareGroup.removeHandoff(forToken: handoff.manifest.token)
                showToast("上传文件最多支持 \(AttachmentStore.maxCount) 个")
                return
            }
            let selection = AttachmentRequestContext(settings: settings)
            draftStore.readFiles(for: targetSession) { [weak self] token in
                defer { NuwaShareGroup.removeHandoff(forToken: handoff.manifest.token) }
                var added = 0
                var skipped = 0
                var hadZip = false
                for fileURL in fileURLs {
                    guard added < remainingSlots else { skipped += 1; continue }
                    let name = fileURL.lastPathComponent
                    let zip = name.lowercased().hasSuffix(".zip")
                    do {
                        let bytes = zip
                            ? try Data(contentsOf: fileURL, options: .mappedIfSafe)
                            : try selection.policy.read(fileURL, name: name, isImage: AttachmentStore.isImageName(name))
                        let files: [DeepSeekZipImporter.ExtractedChatFile]
                        if zip || DeepSeekZipImporter.isZipData(bytes) {
                            hadZip = true
                            let extracted = try DeepSeekZipImporter.extractFilesForChat(
                                bytes, maxFiles: remainingSlots - added, policy: selection.policy
                            )
                            files = extracted.files
                            skipped += extracted.skippedUnsupported + extracted.skippedOversized + extracted.truncatedByLimit
                        } else {
                            files = [.init(fileName: name, data: bytes, isImage: AttachmentStore.isImageName(name))]
                        }
                        guard let saved = await self?.stageSelectedFiles(
                            files, token: token, sessionId: targetSession, selection: selection, settings: settings
                        ) else { return }
                        added += saved
                        skipped += files.count - saved
                    } catch {
                        skipped += 1
                    }
                }
                await self?.summarizeFileSelection(added: added, skipped: skipped, zip: hadZip)
            }

        case .ask:
            if let first = fileURLs.first {
                handleIncomingFileURL(first)
            }
            NuwaShareGroup.removeHandoff(forToken: handoff.manifest.token)
        }
    }

    /// Handles files opened into Nuwa via iOS `onOpenURL` (e.g. WeChat "用其他应用打开" `.zip`/`.json`,
    /// or iOS proximity AirDrop / 碰一碰 `.nuwa` session share).
    func handleIncomingFileURL(_ url: URL) {
        guard url.isFileURL else { return }
        let fileName = url.lastPathComponent.isEmpty ? "file.zip" : url.lastPathComponent
        let ext = (fileName as NSString).pathExtension.lowercased()

        // Copy synchronously while iOS grants temporary security-scoped access.
        let accessed = url.startAccessingSecurityScopedResource()
        let tempDir = NuwaShareTypes.incomingTempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stagedURL = tempDir.appendingPathComponent(fileName)
        let copySucceeded: Bool
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: stagedURL.path) {
                try FileManager.default.removeItem(at: stagedURL)
            }
            try FileManager.default.copyItem(at: url, to: stagedURL)
            copySucceeded = true
        } catch {
            AppLogStore.shared.record(.error, source: "incoming.copy", message: ClientDiagnostics.failure(error))
            try? FileManager.default.removeItem(at: tempDir)
            copySucceeded = false
        }
        if accessed {
            url.stopAccessingSecurityScopedResource()
        }
        if copySucceeded && url.path.contains("/Documents/Inbox/") {
            try? FileManager.default.removeItem(at: url)
        }
        guard copySucceeded else {
            showToast("无法读取外部传入的文件")
            return
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            let data = (try? Data(contentsOf: stagedURL, options: .mappedIfSafe)) ?? Data()
            let fileSize = data.count
            let isZipMagic = DeepSeekZipImporter.isZipData(data)

            let kind: IncomingFileRequest.Kind
            if ext == NuwaShareTypes.sessionExtension {
                kind = .nuwaSession
            } else if ext == "zip" || isZipMagic {
                kind = .zipArchive
            } else {
                kind = .jsonDocument
            }

            var isLikelyBackup = false
            var backupSessionCount = 0
            var extractableFileCount = 1

            if kind == .nuwaSession || kind == .zipArchive {
                let inspection = DeepSeekZipImporter.inspectZipData(data)
                isLikelyBackup = inspection.isNuwaOrDeepSeekBackup
                backupSessionCount = inspection.backupSessionCount
                extractableFileCount = inspection.extractableFileCount
            } else if kind == .jsonDocument {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let archive = try? decoder.decode(NuwaBackupArchive.self, from: data), !archive.sessions.isEmpty {
                    isLikelyBackup = true
                    backupSessionCount = archive.sessions.count
                }
            }

            let request = IncomingFileRequest(
                localURL: stagedURL,
                tempDirectory: tempDir,
                fileName: fileName,
                fileSize: fileSize,
                kind: kind,
                isLikelyBackup: isLikelyBackup,
                backupSessionCount: backupSessionCount,
                extractableFileCount: extractableFileCount
            )

            await MainActor.run { [weak self] in
                guard let self else {
                    request.cleanup()
                    return
                }
                if request.kind == .nuwaSession {
                    if self.historyLoaded {
                        self.runIncomingArchiveImport(request, autoSwitch: true)
                    } else {
                        self.pendingAutoImports.append(request)
                    }
                } else {
                    self.pendingIncomingFile?.cleanup()
                    self.pendingIncomingFile = request
                }
            }
        }
    }

    func consumePendingAutoImports() {
        guard historyLoaded, !pendingAutoImports.isEmpty else { return }
        let queued = pendingAutoImports
        pendingAutoImports.removeAll()
        Task {
            for request in queued {
                await executeIncomingArchiveImport(request, autoSwitch: true)
            }
        }
    }

    func dismissPendingIncomingFile() {
        pendingIncomingFile?.cleanup()
        pendingIncomingFile = nil
    }

    func importPendingIncomingFile(_ request: IncomingFileRequest) {
        if pendingIncomingFile?.id == request.id {
            pendingIncomingFile = nil
        }
        runIncomingArchiveImport(request, autoSwitch: request.backupSessionCount == 1)
    }

    /// Await each local copy before opening another provider file. A share of many
    /// large documents must not hold the entire selection in memory at once.
    private func stageSelectedFiles(
        _ files: [DeepSeekZipImporter.ExtractedChatFile], token: UUID, sessionId: UUID?,
        selection: AttachmentRequestContext, settings: SettingsStore
    ) async -> Int? {
        var saved = 0
        for item in files {
            guard draftStore.isReading(token) else { return nil }
            let copy = draftStore.addFile(
                data: item.data, fileName: item.fileName, isImage: item.isImage, selectedContext: selection,
                for: sessionId, settings: settings, onToast: { [weak self] in self?.showToast($0) }
            )
            if await copy?.value == true { saved += 1 }
        }
        return draftStore.isReading(token) ? saved : nil
    }

    private func summarizeFileSelection(added: Int, skipped: Int, zip: Bool) {
        guard added > 0 else {
            showToast(zip ? "压缩包内没有可直接用于对话的文档、代码或图片" : "无法读取分享的文件，请检查格式和大小")
            return
        }
        let prefix = zip ? "已解压并添加" : "已添加"
        let suffix = skipped > 0 ? "（跳过 \(skipped) 个不支持或超限项）" : ""
        showToast("\(prefix) \(added) 个文件到对话\(suffix)")
    }

    func attachIncomingFileToChat(_ request: IncomingFileRequest, settings: SettingsStore) {
        attachIncomingFileToChat(request, settings: settings, sessionId: activeSessionId)
    }

    private func attachIncomingFileToChat(_ request: IncomingFileRequest, settings: SettingsStore, sessionId: UUID?) {
        if pendingIncomingFile?.id == request.id { pendingIncomingFile = nil }
        guard settings.hasChatCredential else {
            request.cleanup()
            showToast("请先登录账号或配置 API Key 后再添加到对话")
            return
        }
        let remainingSlots = max(0, AttachmentStore.maxCount - draftStore.draft(for: sessionId).attachments.count)
        guard remainingSlots > 0 else {
            request.cleanup()
            showToast("上传文件最多支持 \(AttachmentStore.maxCount) 个")
            return
        }
        let selection = AttachmentRequestContext(settings: settings)
        draftStore.readFiles(for: sessionId) { [weak self] token in
            defer { request.cleanup() }
            do {
                if request.kind == .jsonDocument {
                    let data = try selection.policy.read(request.localURL, name: request.fileName, isImage: false)
                    _ = await self?.stageSelectedFiles(
                        [.init(fileName: request.fileName, data: data, isImage: false)],
                        token: token, sessionId: sessionId, selection: selection, settings: settings
                    )
                    return
                }
                let data = try Data(contentsOf: request.localURL, options: .mappedIfSafe)
                let extracted = try DeepSeekZipImporter.extractFilesForChat(data, maxFiles: remainingSlots, policy: selection.policy)
                guard let saved = await self?.stageSelectedFiles(
                    extracted.files, token: token, sessionId: sessionId, selection: selection, settings: settings
                ) else { return }
                let skipped = extracted.skippedUnsupported + extracted.skippedOversized + extracted.truncatedByLimit
                    + extracted.files.count - saved
                await self?.summarizeFileSelection(added: saved, skipped: skipped, zip: true)
            } catch {
                let reason = (error as? AttachmentDeliveryError)?.localizedDescription
                    ?? (request.kind == .jsonDocument ? "无法读取文件，请重新选择" : "无法解压该压缩包（可能已加密或已损坏）")
                await MainActor.run { [weak self] in
                    AppLogStore.shared.record(.error, source: "attachment.read", message: ClientDiagnostics.failure(error))
                    self?.showToast(reason)
                }
            }
        }
    }

    private func runIncomingArchiveImport(_ request: IncomingFileRequest, autoSwitch: Bool) {
        Task {
            await executeIncomingArchiveImport(request, autoSwitch: autoSwitch)
        }
    }

    private func executeIncomingArchiveImport(_ request: IncomingFileRequest, autoSwitch: Bool) async {
        defer { request.cleanup() }
        if !historyLoaded { await initialHistoryLoad.wait() }
        guard !Task.isCancelled else { return }
        do {
            let outcome = try await importFromFileWithOutcome(request.localURL)
            if autoSwitch, let focusId = outcome.focusSessionId {
                activeSessionId = focusId
            }
            showToast(Self.importSummaryToast(for: outcome, singleShare: request.kind == .nuwaSession || autoSwitch))
        } catch {
            AppLogStore.shared.record(.error, source: "incoming.import", message: ClientDiagnostics.failure(error))
            showToast("导入失败：\(error.localizedDescription)")
        }
    }

    func handlePickedAttachmentZipURL(_ url: URL, settings: SettingsStore) {
        let fileName = url.lastPathComponent.isEmpty ? "archive.zip" : url.lastPathComponent
        let accessed = url.startAccessingSecurityScopedResource()
        let tempDir = NuwaShareTypes.incomingTempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stagedURL = tempDir.appendingPathComponent(fileName)
        let copied: Bool
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: stagedURL)
            copied = true
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            copied = false
        }
        if accessed { url.stopAccessingSecurityScopedResource() }
        guard copied else {
            showToast("无法读取压缩包：\(fileName)")
            return
        }
        let targetSession = activeSessionId
        draftStore.readFiles(for: targetSession) { [weak self] token in
            let data = (try? Data(contentsOf: stagedURL, options: .mappedIfSafe)) ?? Data()
            let inspection = DeepSeekZipImporter.inspectZipData(data)
            let request = IncomingFileRequest(
                localURL: stagedURL,
                tempDirectory: tempDir,
                fileName: fileName,
                fileSize: data.count,
                kind: .zipArchive,
                isLikelyBackup: inspection.isNuwaOrDeepSeekBackup,
                backupSessionCount: inspection.backupSessionCount,
                extractableFileCount: inspection.extractableFileCount
            )
            await MainActor.run { [weak self] in
                guard let self, self.draftStore.isReading(token) else {
                    request.cleanup()
                    return
                }
                if request.isLikelyBackup {
                    self.pendingIncomingFile?.cleanup()
                    self.pendingIncomingFile = request
                } else {
                    self.attachIncomingFileToChat(request, settings: settings, sessionId: targetSession)
                }
            }
        }
    }

    static func importSummaryToast(for outcome: SessionImportOutcome, singleShare: Bool) -> String {
        if let recovery = outcome.archiveRecovery {
            return "仅部分恢复，" + recovery + "。已导入 \(outcome.importedCount) 个会话，请重新获取完整备份。"
        }
        if let studioMsg = outcome.studioSummary, !studioMsg.isEmpty {
            return studioMsg
        }
        if outcome.importedCount == 0 {
            return "本地已是最新记录，未覆盖任何对话"
        }
        if singleShare && outcome.importedCount == 1 {
            if outcome.branchedCount > 0 {
                return "存在历史分叉，已保留「N分支·」与「D分支·」"
            }
            if outcome.updatedCount > 0 {
                return "已同步更新该对话的新增记录"
            }
            return "已接收并导入分享对话"
        }
        if outcome.branchedCount > 0 {
            return "已导入 \(outcome.importedCount) 个对话（含 \(outcome.branchedCount) 个分叉分支）"
        }
        return outcome.importedCount == 1 ? "已导入 1 个对话" : "已导入 \(outcome.importedCount) 个对话"
    }

    enum LinkImportResult {
        case share(ChatSession)
        case archive(SessionImportOutcome)
    }

    func importFromLink(
        _ input: String,
        onStage: (@MainActor @Sendable (String) -> Void)? = nil
    ) async throws -> LinkImportResult {
        guard historyLoaded else { throw HistoryUnavailable() }
        guard !importingHistory else { throw HistoryImportInProgress() }
        importingHistory = true
        defer {
            importingHistory = false
            importProgress = nil
        }
        do {
            let payload = try await ShareLinkImporter.importFromLink(input: input, onStage: onStage)
            switch payload {
            case .share(let session):
                stopGenerating()
                let outcome = try await commitImportedSessions([session])
                activeSessionId = outcome.focusSessionId ?? session.id
                return .share(session)
            case .archiveFile(let archiveURL, _):
                defer { try? FileManager.default.removeItem(at: archiveURL) }
                importProgress = ImportProgress(phase: .reading, sessions: 0, images: 0)
                let parsed: ArchiveImportBatch = try await Task.detached(priority: .userInitiated) { [weak self] in
                    let mappedData = try Data(contentsOf: archiveURL, options: [.mappedIfSafe])
                    return try DeepSeekZipImporter.prepareArchive(mappedData) { sessionsCount, imagesCount in
                        Task { @MainActor [weak self] in
                            self?.importProgress = ImportProgress(phase: .reading, sessions: sessionsCount, images: imagesCount)
                        }
                    }
                }.value
                let current = importProgress
                importProgress = ImportProgress(
                    phase: .merging,
                    sessions: max(parsed.records.count, current?.sessions ?? 0),
                    images: current?.images ?? 0
                )
                let outcome = try await commitImportedSessions(parsed.records, staging: parsed.staging)
                return .archive(outcome)
            }
        } catch {
            AppLogStore.shared.record(.error, source: "shareLink.import", message: ClientDiagnostics.failure(error))
            throw error
        }
    }

    func cancelCloudBackup() {
        cloudBackupGeneration = UUID()
        cloudBackupTask?.cancel()
        cloudBackupTask = nil
        lastIcloudBackupAt = nil
    }

    /// 在后台低优先级任务中将当前会话全集（含未加载会话的一致性读快照）流式打包更新至 iCloud Ubiquity `Documents/deepseek_data-latest.zip`（1 小时节流；写入失败时自动关闭开关并提示用户）。
    func maybeAutoBackupToIcloud(settings: SettingsStore) {
        guard settings.icloudAutoBackup, !sessions.isEmpty, historyLoaded, cloudBackupTask == nil else { return }
        if let last = lastIcloudBackupAt, Date().timeIntervalSince(last) < 3600 { return }
        let snapshot = persistenceSnapshot(sessions).sessions
        let url = Self.storageURL
        let generation = UUID()
        cloudBackupGeneration = generation
        let writer = Task.detached(priority: .utility) {
            (try? ChatHistoryPersistence.withSessionLoader(legacyURL: url, consistentSnapshot: true) { read in
                DeepSeekZipExporter.writeIcloudSnapshotFile(sessions: snapshot) { record in
                    guard !record.hasLoadedMessages else { return record }
                    var session = try read(record.id)
                    session.applyMetadata(from: record)
                    return session
                }
            }) ?? false
        }
        cloudBackupTask = writer
        Task { @MainActor [weak self] in
            let success = await writer.value
            guard let self, self.cloudBackupGeneration == generation else { return }
            self.cloudBackupTask = nil
            if success {
                self.lastIcloudBackupAt = Date()
            } else if settings.icloudAutoBackup {
                settings.icloudAutoBackup = false
                self.showToast("iCloud 快照未写入，已关闭自动备份。请检查云盘和可用空间，或保存本机备份。")
            }
        }
    }

    private func reconcileImportFiles() async {
        let url = Self.storageURL
        do {
            let pending = try await onPersistenceQueue { try $0.pendingCleanup(legacyURL: url) }
            let queued = Set(pendingHistoryCleanup.map(\.id))
            pendingHistoryCleanup.append(contentsOf: pending.filter { !queued.contains($0.id) })
            await retryHistoryCleanup()
        } catch {
            showToast("附件清理记录暂时不可读，将在下次打开应用时重试")
        }
    }

    /// 在持久化队列上执行带文件预写清理日志保护的导入合并事务，并将变更集安全回写至主线程会话列表（不覆盖事务期间并发完成的无关会话回复，同时自动卸载非当前会话消息体）。
    private func commitImportedSessions(
        _ incoming: [ChatSession], staging prepared: ArchiveImportStaging.Prepared? = nil
    ) async throws -> SessionImportOutcome {
        try Task.checkCancellation()
        guard !committingImport else { throw HistoryImportInProgress() }
        if !pendingHistoryCleanup.isEmpty {
            await retryHistoryCleanup()
            let targetIDs = Set(incoming.map(\.id))
            if pendingHistoryCleanup.contains(where: { !$0.sessionIDs.isDisjoint(with: targetIDs) }) {
                throw HistoryImportInProgress()
            }
        }
        // A cleanup of an earlier import must finish before testing whether
        // its content-addressed files can safely be reused.
        while cleaningHistory {
            await withCheckedContinuation { cleanupWaiters.append($0) }
            try Task.checkCancellation()
        }
        guard !committingImport else { throw HistoryImportInProgress() }
        if isGenerating, let streamSid = streamingSessionId, incoming.contains(where: { $0.id == streamSid }) { stopGenerating() }
        committingImport = true
        saveWorkItem?.cancel()
        saveWorkItem = nil
        saveToken = nil
        let targetURL = Self.storageURL
        let saveSnapshot = persistenceSnapshot(sessions)
        let snapshot = saveSnapshot.sessions
        let selected = activeSessionId
        let baseRevisions = sessionRevisions
        let importRevBase = nextRevision
        nextRevision &+= UInt64(max(1, incoming.count + snapshot.count + 4))
        defer {
            committingImport = false
            if prepared != nil { Task { await self.reconcileImportFiles() } }
            if saveDeferredByImport {
                saveDeferredByImport = false
                scheduleSave(immediate: true)
            }
            triggerSearchIndexBackfill()
        }
        do {
            let (changes, outcome, savedRevMap) = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<([ChatSession], SessionImportOutcome, [UUID: UInt64]), Error>) in
                Self.persistenceQueue.async {
                    continuation.resume(with: Result {
                        let staging = try prepared?.open()
                        // Tree comparison checks local image bytes, so publish staged
                        // files for the comparison as well as for the SQLite transaction.
                        func mergeAndSave() throws -> ([ChatSession], SessionImportOutcome, [UUID: UInt64]) {
                            let merged = try ChatHistoryPersistence.withSessionLoader(legacyURL: targetURL) { read in
                                try Self.mergeSessions(incoming, into: snapshot, staging: staging, read: read)
                            }
                            var nextRevs = baseRevisions
                            var revCursor = importRevBase
                            for id in merged.changed {
                                nextRevs[id] = revCursor
                                revCursor &+= 1
                            }
                            try Self.persistence.save(
                                merged.sessions,
                                revisions: nextRevs,
                                forcedDirtyIDs: merged.changed.union(saveSnapshot.checkpointed),
                                legacyURL: targetURL,
                                archivePayload: staging.map { source in { try source.payload(for: $0) } }
                            )
                            Self.persistence.retainSavedRevision(for: selected)
                            let changes = merged.sessions.compactMap { record -> ChatSession? in
                                guard merged.changed.contains(record.id) else { return nil }
                                return record.id == selected ? record : record.metadataOnly
                            }
                            return (changes, merged.outcome, nextRevs)
                        }
                        if let staging {
                            return try staging.withJournaledFiles(
                                to: AttachmentStore.filesDirectory, persistence: Self.persistence,
                                legacyURL: targetURL, commit: mergeAndSave
                            )
                        }
                        return try mergeAndSave()
                    })
                }
            }
            // An unrelated reply can finish during the transaction. Do not overwrite it.
            var current = sessions
            let indices = Dictionary(current.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            for record in changes {
                if let index = indices[record.id] {
                    current[index] = record
                } else {
                    current.append(record)
                }
                if let rev = savedRevMap[record.id] {
                    sessionRevisions[record.id] = rev
                    persistedRevisions[record.id] = rev
                }
                invalidateTimelineCache(for: record.id)
            }
            sessions = current
            rebuildSessionIndexMap()
            listStore.sync(from: sessions)
            let changedIDs = Set(changes.map(\.id))
            studioStore.allowImportedSessions(changedIDs)
            let cleanRevs = baseRevisions.filter { !changedIDs.contains($0.key) && !saveSnapshot.checkpointed.contains($0.key) }
            for s in snapshot where s.hasLoadedMessages && !changedIDs.contains(s.id) {
                if let rev = cleanRevs[s.id] {
                    persistedRevisions[s.id] = rev
                }
            }
            evictSavedSessions(savedRevisions: cleanRevs)
            if activeSession?.hasLoadedMessages == false { loadActiveSessionIfNeeded() }
            if !changes.isEmpty { ShareSuggestionDonor.donateUsage(mode: .import) }
            return outcome
        } catch {
            saveDeferredByImport = true
            throw error
        }
    }

    private nonisolated static func withBranchPrefix(_ title: String, prefix: String) -> String {
        var base = title
        if base.hasPrefix("N分支·") || base.hasPrefix("D分支·") {
            base = String(base.dropFirst(4))
        }
        let clean = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(prefix)\(clean.isEmpty ? "未命名对话" : clean)"
    }

    /// Protected incremental merge with 1:1 parity to Android `db.ts` (`mergeStaging`):
    /// Given identical session ID:
    /// 1. Local == Incoming -> skip without overwriting.
    /// 2. Local newer than Incoming (local strictly ahead, incoming has no extra) -> skip without overwriting.
    /// 3. Local behind Incoming (incoming has extra and local has no unique branch) -> import the extra messages.
    /// 4. Partially overlapping / diverged (both sides have distinct messages) -> do NOT merge; preserve local as
    ///    `N分支·` and create independent incoming branch with new ID as `D分支·`.
    nonisolated static func mergeSessions(
        _ incoming: [ChatSession], into sessions: [ChatSession], staging: ArchiveImportStaging? = nil,
        read: (UUID) throws -> ChatSession
    ) throws -> (sessions: [ChatSession], outcome: SessionImportOutcome, changed: Set<UUID>) {
        var changed = Set<UUID>()
        func materialize(_ record: ChatSession) throws -> ChatSession {
            if record.hasLoadedMessages { return record }
            if changed.contains(record.id), let staging, staging.contains(record.id) {
                return try staging.materialize(record)
            }
            var session = try read(record.id)
            session.applyMetadata(from: record)
            return session
        }
        var merged = sessions
        var existingById = Dictionary(merged.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var addedCount = 0
        var updatedCount = 0
        var branchedCount = 0
        var skippedCount = 0
        var focusSessionId: UUID?
        for record in incoming {
            try autoreleasepool {
                guard let idx = existingById[record.id] else {
                    existingById[record.id] = merged.count
                    merged.append(record)
                    addedCount += 1
                    focusSessionId = record.id
                    changed.insert(record.id)
                    return
                }

                let existing = try materialize(merged[idx])
                // Only conflicting IDs need their bodies for tree comparison. Never
                // give the original local ID a discarded or divergent payload.
                let item = try staging?.materialize(record) ?? record
                staging?.discard(record.id)
                switch SessionTreeMerge.compare(local: existing, incoming: item) {
                case .identical, .localAhead:
                    skippedCount += 1
                    focusSessionId = focusSessionId ?? existing.id
                    return
                case .divergent:
                    break
                case .extended(let updated):
                    merged[idx] = try staging?.append(updated) ?? updated
                    updatedCount += 1
                    focusSessionId = existing.id
                    changed.insert(existing.id)
                    return
                }

                // Rule 4. A branch ID is scoped to its parent. Avoid scanning
                // all chats or silently merging two unrelated copies of a template.
                var attempt = 0
                var branchID: UUID
                while true {
                    branchID = DeepSeekZipImporter.archiveBranchID(item, attempt: attempt)
                    attempt += 1
                    guard let branchIndex = existingById[branchID] else {
                        // A future staged row already owns this key.
                        if staging?.contains(branchID) == true { continue }
                        break
                    }
                    let candidate = try materialize(merged[branchIndex])
                    guard candidate.id == branchID else { throw DeepSeekZipError.incompleteBackup }
                    switch SessionTreeMerge.compare(local: candidate, incoming: item) {
                    case .identical, .localAhead:
                        skippedCount += 1
                        focusSessionId = focusSessionId ?? branchID
                        return
                    case .divergent, .extended:
                        continue
                    }
                }

                merged[idx].title = Self.withBranchPrefix(existing.title, prefix: "N分支·")
                var incomingBranched = ChatSession(
                    id: branchID,
                    title: Self.withBranchPrefix(item.title, prefix: "D分支·"),
                    rootMessageId: item.rootMessageId,
                    messages: item.messages,
                    compactions: item.compactions,
                    compactionsUpdatedAt: item.compactionsUpdatedAt,
                    autoCompact: item.autoCompact,
                    createdAt: item.createdAt,
                    updatedAt: item.updatedAt,
                    isPinned: item.isPinned,
                    pinnedAt: item.pinnedAt
                )
                incomingBranched.archiveAutoCompact = item.archiveAutoCompact
                incomingBranched.fixedMemories = item.fixedMemories
                incomingBranched.fixedMemoriesUpdatedAt = item.fixedMemoriesUpdatedAt
                incomingBranched.archiveCompactionsUpdatedAtMS = item.archiveCompactionsUpdatedAtMS
                existingById[incomingBranched.id] = merged.count
                merged.append(try staging?.append(incomingBranched) ?? incomingBranched)
                branchedCount += 1
                focusSessionId = incomingBranched.id
                changed.insert(existing.id)
                changed.insert(incomingBranched.id)
            }
        }
        let outcome = SessionImportOutcome(
            addedCount: addedCount,
            updatedCount: updatedCount,
            branchedCount: branchedCount,
            skippedCount: skippedCount,
            focusSessionId: focusSessionId,
            archiveRecovery: staging?.recoveryNote
        )
        return (merged, outcome, changed)
    }

    // MARK: - Background Serial Disk Persistence (Never Blocks Main Thread!)

    func flushPendingSave() {
        scheduleSave(immediate: true)
        studioStore.flushWal()
    }

    private func persistenceSnapshot(_ source: [ChatSession]) -> (sessions: [ChatSession], checkpointed: Set<UUID>) {
        let masked = sessionsMaskingCharacterRetries(source)
        guard isGenerating, generationID != nil, let sid = streamingSessionId,
              let aid = streamingAssistantId,
              characterRetryOriginals[aid] == nil,
              let reply = materializeLiveReply?() ?? liveReply.message
        else { return (masked, []) }
        return StreamCheckpoint.overlay(masked, sessionID: sid, assistantID: aid, reply: reply)
    }

    /// 调度防抖（0.25s）或立即执行的后台串行 SQLite 保存任务（自动叠加正在流式生成消息的最新内存检查点，失败时按 0.5s/1.5s/4s 退避自动重试，成功后触发增量搜索建索引与非活跃会话内存卸载）。
    private func scheduleSave(immediate: Bool = false) {
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        guard historyLoaded else { return }
        if committingImport {
            saveDeferredByImport = true
            return
        }
        saveWorkItem?.cancel()
        let (sessionsToSave, forcedDirty) = persistenceSnapshot(sessions)
        var revisionsToSave = sessionRevisions
        for id in loadedSessionIds where revisionsToSave[id] == nil {
            if let sIdx = sessionIndex(for: id), sessionsToSave[sIdx].hasLoadedMessages {
                let rev = bumpSessionRevision(id)
                revisionsToSave[id] = rev
            }
        }
        let snapshot = sessionsToSave
        let revSnapshot = revisionsToSave
        let dirtySnapshot = forcedDirty
        let inherited = pendingBranchImages
        let targetURL = Self.storageURL
        let selected = activeSessionId
        let token = UUID()
        saveToken = token
        let work = DispatchWorkItem { [weak self] in
            let result = Result {
                try Self.persistence.save(
                    snapshot,
                    revisions: revSnapshot,
                    forcedDirtyIDs: dirtySnapshot,
                    inheritedImages: inherited,
                    legacyURL: targetURL
                )
                Self.persistence.retainSavedRevision(for: selected)
            }
            Task { @MainActor [weak self] in
                if self?.saveToken == token {
                    self?.saveWorkItem = nil
                    self?.saveToken = nil
                }
                switch result {
                case .success:
                    for id in inherited.keys { self?.pendingBranchImages.removeValue(forKey: id) }
                    self?.walNeedsCheckpoint = true
                    self?.saveRetryAttempt = 0
                    self?.saveRetryTask?.cancel()
                    self?.saveRetryTask = nil
                    self?.markPersistedAndEvict(
                        snapshot: snapshot,
                        savedRevisions: revSnapshot,
                        checkpointedIDs: dirtySnapshot
                    )
                case .failure(let error):
                    AppLogStore.shared.record(.error, source: "chatStore.save", message: ClientDiagnostics.failure(error))
                    self?.scheduleSaveRetryAfterFailure()
                }
            }
        }
        saveWorkItem = work
        if immediate {
            Self.persistenceQueue.async(execute: work)
        } else {
            Self.persistenceQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }

    private func scheduleSaveRetryAfterFailure() {
        let delays: [UInt64] = [500_000_000, 1_500_000_000, 4_000_000_000]
        if saveRetryAttempt >= 2 {
            showToast("本地对话保存异常，正在自动重试（请检查手机存储空间）")
        }
        guard saveRetryAttempt < delays.count else { return }
        let waitNs = delays[saveRetryAttempt]
        saveRetryAttempt += 1
        saveRetryTask?.cancel()
        saveRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled, let self, self.hasUnpersistedDirtySessions else { return }
            self.scheduleSave(immediate: true)
        }
    }

    private func markPersistedAndEvict(
        snapshot: [ChatSession],
        savedRevisions: [UUID: UInt64],
        checkpointedIDs: Set<UUID> = []
    ) {
        for s in snapshot where s.hasLoadedMessages && !checkpointedIDs.contains(s.id) {
            if let rev = savedRevisions[s.id], sessionRevisions[s.id] == rev {
                if persistedRevisions[s.id] != rev {
                    searchIndex.indexSessionIncrementalAsync(s)
                }
                persistedRevisions[s.id] = rev
            }
        }
        let evictable = checkpointedIDs.isEmpty
            ? savedRevisions
            : savedRevisions.filter { !checkpointedIDs.contains($0.key) }
        evictSavedSessions(savedRevisions: evictable)
    }

    /// Low-priority background backfill for legacy sessions not yet present in `nuwa_search_index.sqlite3`.
    /// Automatically yields while AI streaming (`isGenerating`) is active so frame pacing is unaffected.
    private func triggerSearchIndexBackfill() {
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        searchBackfillTask?.cancel()
        let indexStore = searchIndex
        let sessionMeta = sessions.map { ($0.id, $0.updatedAt.timeIntervalSince1970) }
        searchBackfillTask = Task.detached(priority: .background) { [weak self] in
            let pageSize = 400
            for start in stride(from: 0, to: sessionMeta.count, by: pageSize) {
                guard !Task.isCancelled else { return }
                let page = sessionMeta[start..<min(start + pageSize, sessionMeta.count)]
                let indexed = indexStore.getIndexedTimestampsSync(for: page.map { $0.0 })
                let pending = page.compactMap { (id, updatedAt) -> UUID? in
                    guard let previous = indexed[id] else { return id }
                    return previous + 0.5 < updatedAt ? id : nil
                }
                let burst = 12
                for low in stride(from: 0, to: pending.count, by: burst) {
                    while await MainActor.run(body: { [weak self] in self?.isGenerating == true }) {
                        if Task.isCancelled { return }
                        try? await Task.sleep(nanoseconds: 600_000_000)
                    }
                    guard !Task.isCancelled else { return }
                    let ids = pending[low..<min(low + burst, pending.count)]
                    do {
                        try indexStore.backfillSessionsSync(ids)
                    } catch {
                        // Retry individually only after this transaction has rolled back.
                        // A bad index row must not prevent the rest of the burst from landing.
                        for i in ids.indices {
                            guard !Task.isCancelled else { return }
                            _ = try? indexStore.backfillSessionsSync(ids[i...i])
                        }
                    }
                    try? await Task.sleep(nanoseconds: 35_000_000)
                }
            }
        }
    }

    private func evictSavedSessions(savedRevisions: [UUID: UInt64]) {
        guard !loadedSessionIds.isEmpty else { return }
        var toEvict: [(Int, UUID)] = []
        for id in loadedSessionIds where id != activeSessionId && id != streamingSessionId {
            if let savedRev = savedRevisions[id],
               (sessionRevisions[id] ?? 0) == savedRev,
               let idx = sessionIndex(for: id),
               sessions[idx].hasLoadedMessages {
                toEvict.append((idx, id))
            }
        }
        guard !toEvict.isEmpty else { return }
        var next = sessions
        for (idx, id) in toEvict {
            next[idx] = next[idx].metadataOnly
            loadedSessionIds.remove(id)
            invalidateTimelineCache(for: id)
        }
        sessions = next
    }

    /// 全局停用之后到达的旧 `loadSession` 快照不得把活跃压缩区间和自动压缩开关复活写回内存（保留原摘要正文并置为 `disabled = true`，与 `clearAllHistoryCompactions` / `updateAllCompactions(clearSpans: true)` 一致）。
    nonisolated static func strippingResurrectedCompactions(_ session: ChatSession) -> ChatSession {
        var copy = session
        let res = ContextCompaction.disableAllSpans(in: copy.compactions)
        if res.disabledCount > 0 {
            copy.compactions = res.spans
            copy.compactionsUpdatedAt = Date()
        }
        copy.autoCompact = false
        copy.compactionRetry = nil
        return copy
    }

    /// 当会话异步加载跨越全局停用代际时，同步停用迟到快照中的压缩跨度并基于变换后的会话重建 `ActiveTimeline`，避免缓存含旧活跃摘要的时间线。
    nonisolated static func reconcilingLoadedSession(
        _ session: ChatSession,
        timeline: ActiveTimeline,
        version: UInt64,
        wipedDuringLoad: Bool
    ) -> (session: ChatSession, timeline: ActiveTimeline) {
        guard wipedDuringLoad else { return (session, timeline) }
        let disabled = strippingResurrectedCompactions(session)
        return (disabled, buildTimeline(for: disabled, version: version))
    }

    /// 切换活跃会话时先立即卸载其它干净已落盘会话释放内存、刷盘非活跃脏会话，再按需从串行持久化队列异步加载目标会话完整消息体并预构建 `ActiveTimeline`。
    private func loadActiveSessionIfNeeded() {
        sessionLoadTask?.cancel()
        activeSessionLoadFailed = false

        // Immediately evict clean non-active sessions BEFORE loading the next one so switching
        // through long conversations never holds 2 giant histories in RAM or queues a redundant write.
        evictCleanNonActiveSessions()

        if !NuwaUITestMode.isStressTestEnabled {
            let hasDirtyNonActive = loadedSessionIds.contains { id in
                guard id != activeSessionId && id != streamingSessionId else { return false }
                let curRev = sessionRevisions[id] ?? 0
                return curRev == 0 || persistedRevisions[id] != curRev
            }
            if hasDirtyNonActive {
                scheduleSave(immediate: true)
            }
        }
        guard let record = activeSession, !record.hasLoadedMessages else { return }
        let capturedWipeGeneration = compactionWipeGeneration
        if NuwaUITestMode.isStressTestEnabled && ScaleHistoryFixture.storeURL == nil {
            let loadRev = nextRevision
            nextRevision &+= 1
            let capturedRecord = record
            sessionLoadTask = Task { [weak self] in
                let loaded = await Task.detached(priority: .userInitiated) {
                    let session = NuwaUITestMode.materializeSession(from: capturedRecord)
                    return (session, Self.buildTimeline(for: session, version: loadRev))
                }.value
                guard !Task.isCancelled, let self, self.activeSessionId == capturedRecord.id,
                      let index = self.sessionIndex(for: capturedRecord.id),
                      !self.sessions[index].hasLoadedMessages
                else { return }
                self.sessionRevisions[capturedRecord.id] = loadRev
                let reconciled = Self.reconcilingLoadedSession(
                    loaded.0,
                    timeline: loaded.1,
                    version: loadRev,
                    wipedDuringLoad: self.compactionWipeGeneration != capturedWipeGeneration
                )
                self.sessions[index] = reconciled.session
                self.loadedSessionIds.insert(capturedRecord.id)
                self.cacheTimeline(reconciled.timeline)
            }
            return
        }
        let url = Self.storageURL
        let loadRev = nextRevision
        nextRevision &+= 1
        sessionLoadTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await withCheckedContinuation {
                (continuation: CheckedContinuation<Result<(ChatSession, ActiveTimeline), Error>, Never>) in
                Self.persistenceQueue.async {
                    let loaded = Result<(ChatSession, ActiveTimeline), Error> {
                        let session = try Self.persistence.loadSession(record.id, revision: loadRev, legacyURL: url)
                        return (session, Self.buildTimeline(for: session, version: loadRev))
                    }
                    continuation.resume(returning: loaded)
                }
            }
            guard !Task.isCancelled, let self, self.activeSessionId == record.id,
                  let index = self.sessionIndex(for: record.id),
                  !self.sessions[index].hasLoadedMessages
            else { return }
            switch result {
            case .success((var session, let timeline)):
                session.applyMetadata(from: self.sessions[index])
                let reconciled = Self.reconcilingLoadedSession(
                    session,
                    timeline: timeline,
                    version: loadRev,
                    wipedDuringLoad: self.compactionWipeGeneration != capturedWipeGeneration
                )
                self.sessionRevisions[record.id] = loadRev
                self.persistedRevisions[record.id] = loadRev
                self.sessions[index] = reconciled.session
                self.loadedSessionIds.insert(record.id)
                self.cacheTimeline(reconciled.timeline)
            case .failure(let error):
                AppLogStore.shared.record(.error, source: "chatStore.loadSession", message: ClientDiagnostics.failure(error))
                self.activeSessionLoadFailed = true
            }
        }
    }

    /// 应用启动期异步初始化会话目录：清理中断的导入暂存区、加载轻量 `session_catalog` 目录元数据、等待角色工坊绑定就绪后重放上次残留的 `history_cleanup` 任务，最后开放 UI、消费待自动导入项并启动后台 FTS 索引回填。
    private func loadAsync() {
        if NuwaUITestMode.isStressTestEnabled && ScaleHistoryFixture.storeURL == nil {
            Task.detached(priority: .userInitiated) { [weak self] in
                let seeded = NuwaUITestMode.buildStressSessions()
                let listSnapshot = SessionListStore.buildSnapshot(from: seeded)
                let loadedIds = Set(seeded.lazy.filter(\.hasLoadedMessages).map(\.id))
                let firstTimeline = seeded.first.map { Self.buildTimeline(for: $0, version: 1) }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.sessions = seeded
                    self.recentSessionIndices.removeAll()
                    self.loadedSessionIds = loadedIds
                    if let first = seeded.first {
                        self.recentSessionIndices[first.id] = 0
                        self.sessionRevisions[first.id] = 1
                        self.nextRevision = 2
                    }
                    if seeded.count > 1 {
                        self.recentSessionIndices[seeded[1].id] = 1
                        self.sessionRevisions[seeded[1].id] = 2
                        self.nextRevision = 3
                    }
                    self.listStore.applySnapshot(listSnapshot)
                    self.historyLoaded = true
                    if let first = seeded.first {
                        self.activeSessionId = first.id
                        if let firstTimeline {
                            self.cacheTimeline(firstTimeline)
                        }
                    }
                }
            }
            return
        }
        let targetURL = Self.storageURL
        let scaleTrace = ScaleHistoryFixture.storeURL == nil ? nil : ScaleStartupTrace()
        Self.persistenceQueue.async { [weak self] in
            var trace = scaleTrace
            trace?.finish("queue")
            let history = Result { () -> ([ChatSession], SessionListSnapshot, Set<UUID>, [HistoryCleanup]) in
                let readySessions: [ChatSession]
                if scaleTrace != nil {
                    trace?.catalogWorkers = Self.persistence.catalogDecoding.rawValue
                    try ScaleHistoryFixture.prepareIfNeeded(at: targetURL) { trace?.finish($0) }
                    readySessions = try Self.persistence.load(legacyURL: targetURL) { trace?.finish($0) }
                } else {
                    ArchiveImportStaging.prepareForLaunch()
                    readySessions = try Self.persistence.load(legacyURL: targetURL)
                }
                if ScaleHistoryFixture.storeURL != nil, readySessions.count != ScaleHistoryFixture.sessionCount {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let listSnapshot = SessionListStore.buildSnapshot(from: readySessions)
                trace?.finish("list_snapshot")
                var loadedIds = Set<UUID>()
                for s in readySessions where s.hasLoadedMessages {
                    loadedIds.insert(s.id)
                }
                trace?.finish("loaded_ids")
                let pending = try Self.persistence.pendingCleanup(legacyURL: targetURL)
                trace?.finish("cleanup_read")
                return (readySessions, listSnapshot, loadedIds, pending)
            }
            let queuedTrace = trace
            Task { @MainActor [weak self] in
                guard let self else { return }
                var trace = queuedTrace
                trace?.finish("main_queue")
                switch history {
                case .success(let (readySessions, listSnapshot, loadedIds, pending)):
                    self.sessions = readySessions
                    self.recentSessionIndices.removeAll()
                    self.loadedSessionIds = loadedIds
                    await self.studioStore.waitForInitialLoad()
                    self.pendingHistoryCleanup = pending
                    for work in pending { self.studioStore.forgetSessions(work.sessionIDs) }
                    await self.retryHistoryCleanup()
                    self.listStore.applySnapshot(listSnapshot)
                    if var trace {
                        trace.finish("publish")
                        self.scaleStartupReport = trace.summary
                    }
                    self.historyLoaded = true
                    if ScaleHistoryFixture.storeURL != nil { return }
                    self.consumePendingAutoImports()
                    self.triggerSearchIndexBackfill()
                case .failure(let error):
                    AppLogStore.shared.record(.error, source: "chatStore.load", message: ClientDiagnostics.failure(error))
                    self.historyLoadFailed = true
                }
            }
        }
    }
    // MARK: - Character Studio & Creation Director Actions

    func openCharacterSession(_ characterId: String) {
        guard studioStore.characterById(characterId) != nil else { return }
        if let existingId = listStore.characterSessionId(for: characterId, studio: studioStore) {
            selectSession(existingId)
            return
        }
        if activeSessionId == nil,
           let pending = studioStore.pendingNewSessionBinding,
           pending.mode == .characterChat,
           pending.characterId == characterId,
           (pending.groupId ?? "").isEmpty {
            return
        }
        createNewSession(silentIfAlreadyNew: true)
        studioStore.setPendingCharacterChat(characterId: characterId)
    }

    func startNewCreationSession(groupId: String) {
        guard let group = studioStore.groupById(groupId) else { return }
        createNewSession(silentIfAlreadyNew: true)
        studioStore.setPendingCreationSession(groupId: groupId)
        showToast("已新建「\(group.name)」创作主会话")
    }

    func insertCharacterMentionToDraft(_ characterName: String) {
        let cur = draftStore.draft(for: activeSessionId).text
        let mention = "@\(characterName) "
        if cur.contains("@\(characterName)") { return }
        let next = (cur.isEmpty || cur.hasSuffix(" ") || cur.hasSuffix("\n")) ? "\(cur)\(mention)" : "\(cur) \(mention)"
        draftStore.setText(next, for: activeSessionId)
    }

    func extractCharacterMemoriesFromActiveSession(
        characterId: String,
        invocation: CharacterInvocationRecord? = nil,
        settings: SettingsStore
    ) {
        guard let activeSessionId, let sIdx = sessionIndex(for: activeSessionId),
              let card = studioStore.characterById(characterId) else { return }
        let messages = currentVisibleMessages(for: sIdx)
        let transcript: String
        if let invocation {
            guard studioStore.activeBinding(for: activeSessionId)?.mode == .creationSession, invocation.status == .done,
                  invocation.sessionId == activeSessionId.uuidString, invocation.characterId == card.id,
                  !invocation.characterReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  messages.contains(where: {
                      $0.id.uuidString == invocation.assistantMessageId && CharacterCreationService.isCompletedReplyForMemory($0)
                  }) else { return }
            transcript = "【情境】\(invocation.promptToCharacter)\n【\(invocation.characterName)回应】\(invocation.characterReply)"
        } else {
            // The user can explicitly choose a card and extract from an ordinary conversation.
            let msgs = CharacterCreationService.memoryMessages(messages)
            transcript = msgs.suffix(16).map { m in
                let speaker = m.role == .user ? "【用户】" : "【\(card.name)】"
                return "\(speaker)\n\(m.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines))"
            }.joined(separator: "\n\n")
        }
        studioStore.extractCharacterMemories(
            characterId: characterId,
            transcript: transcript,
            sourceSessionId: activeSessionId.uuidString,
            settings: settings,
            onToast: { [weak self] in self?.showToast($0) }
        )
    }

    /// 执行群像剧场双阶段导演编排回合：Pass 1 以导演统筹身份（携带全员设定摘要与机密标注世界书）流式规划并遮罩 `<call_character>` XML 标签 -> Stage 2 按剧组名册匹配角色并串行调用知识隔离的 `invokeCharacterDialogue` 实时持久化调用卡片 -> Pass 2 汇总角色原声演绎与首轮联网检索证据流式合成最终叙事正文。
    private func executeCreationDirectorTurn(
        generation: UUID,
        sourceDraft: DraftEntry?,
        mayExtractRules: Bool,
        sessionId: UUID,
        assistantId: UUID,
        currentHistory: [ChatMessage],
        currentQuestion: ChatMessage,
        rawQuestionText: String,
        latestReminder: String?,
        wantsTitle: Bool,
        settings: SettingsStore,
        group: CreationGroup,
        cast: [CharacterCard],
        groupLore: [WorldbookEntry],
        omitExtendedFor1M: Bool,
        imageCap: Int,
        fileStyle: OpenAIFileBlockStyle,
        openAISearchMode: OpenAISearchMode,
        openAIIncludeThinking: Bool,
        searchEnabled: Bool,
        searchReference: SearchReference?,
        route: ChatQuotaRoute,
        hasNextQuota: Bool,
        imageMemoryPlan: ImageMemoryPlan?
    ) async throws {
        var switchingQuota = false
        var quotaAttempt = ChatQuotaAttempt()
        defer {
            if !switchingQuota, generationID == generation {
                // A binding or actor edit may invalidate this turn without an explicit stop.
                if let index = sessionIndex(for: sessionId),
                   let pending = sessions[index].messages.first(where: { $0.id == assistantId }),
                   pending.isStreaming {
                    studioStore.stopInvocations(for: assistantId)
                    var stopped = materializeLiveReply?() ?? pending
                    stopped.status = .stopped
                    stopped.prefixEnabled = false
                    commitReply(stopped, sessionId: sessionId)
                }
                generationID = nil
                streamingSessionId = nil
                streamingAssistantId = nil
                liveReply.message = nil
                isGenerating = false
                activeTask = nil
                listStore.sync(from: sessions)
                scheduleSave(immediate: true)
                settings.schedulePostReplyBalanceRefresh()
            }
        }

        guard let initSIdx = sessionIndex(for: sessionId),
              let initMIdx = sessions[initSIdx].messages.firstIndex(where: { $0.id == assistantId })
        else { return }
        let initialDraft = sessions[initSIdx].messages[initMIdx]

        // Keep the director, its character calls and synthesis on one route even
        // if the user changes providers while the first response is streaming.
        let llmConfig = route.characterConfig
        let useAccount = route.context.useAccount
        let apiProtocol = route.context.apiProtocol
        let baseUrl = route.context.baseURL
        let secret = route.secret
        let model = route.context.model
        let thinkingEnabled = settings.thinkingEnabled

        let recentTailText = currentHistory.suffix(4).map {
            let ft = $0.fullTextContent
            return ft.isEmpty ? $0.content : ft
        }.joined(separator: "\n")

        let db = studioStore.knowledgeDb
        let provider = settings.providerGeneration
        let attachmentContext = route.context
        @MainActor func validDirector() -> Bool {
            generationID == generation && settings.providerGeneration == provider
                && route.current(settings)
                && studioStore.activeBinding(for: sessionId)?.groupId == group.id
                && studioStore.groupById(group.id) == group
                && studioStore.cast(for: group) == cast
        }
        func refreshDirectorFiles(_ ids: Set<String>, _ request: AIClient.StreamParams) async throws -> DirectorContext.Prepared? {
            guard validDirector() else { throw CancellationError() }
            return try await refreshSentFiles(
                ids, in: (request.history, request.question), sessionId: sessionId,
                context: attachmentContext, secret: secret, settings: settings, route: route, imageMemory: request.imageMemory,
                originalDocumentQuery: request.originalDocumentQuery
            )
        }
        func recordOptions(_ request: AIClient.StreamParams) {
            if request.omitExtendedFor1M && !omitExtendedFor1M {
                sessionsRequiring1M.insert(sessionId)
            }
            if searchEnabled && !request.searchEnabled {
                showToast(settings.locale == .enUS
                    ? "Web search was unavailable for this turn."
                    : "本轮请求未能使用联网搜索")
            }
        }
        let directorRetrieval = await Task.detached(priority: .userInitiated) {
            db.retrieveKnowledge(
                queryText: rawQuestionText,
                recentContextText: recentTailText,
                groupEntries: groupLore,
                forCharacter: nil
            )
        }.value
        guard generationID == generation else { return }

        let directorSysPrompt = CharacterCreationService.buildCreationDirectorSystemPrompt(
            baseSystemPrompt: settings.systemPrompt,
            group: group,
            cast: cast,
            pinnedDirectorLore: directorRetrieval.pinnedLore
        )
        let directorPrefix = CharacterCreationService.buildDirectorTurnKnowledgePrefix(directorRetrieval)
        var qPass1 = currentQuestion
        if !directorPrefix.isEmpty {
            qPass1.content = qPass1.content.isEmpty ? directorPrefix : "\(directorPrefix)\n\n\(qPass1.content)"
        }

        let sessionCompactions = sessions.first(where: { $0.id == sessionId })?.compactions
        var reportedHistoryOmission = false
        var evidence = DirectorEvidence()
        var pass1RawText = ""
        var pass1Thinking = ""
        var thinkingStartDate: Date?
        var thinkingElapsed: Double?
        var pendingTitle: String?
        var lastUsage: MessageTokenUsage? = initialDraft.usage
        let requestVersion = ContextCompaction.projectionVersion(sessionCompactions)
        var lastStopReason: String?
        var lastPublishAt: TimeInterval = 0
        let thinkBlockId = UUID()
        let textBlockId = UUID()

        func makeLiveSnapshot(visibleText: String, status: ReplyStatus = .streaming) -> ChatMessage {
            var blocks = initialDraft.blocks
            if !pass1Thinking.isEmpty {
                blocks.append(
                    .thinking(
                        id: thinkBlockId,
                        text: pass1Thinking,
                        signature: evidence.signature.isEmpty ? nil : evidence.signature,
                        startedAt: thinkingStartDate,
                        endedAt: (!visibleText.isEmpty || status != .streaming) ? Date() : nil,
                        elapsedSeconds: thinkingElapsed
                    )
                )
            }
            blocks.append(contentsOf: evidence.tools)
            if !visibleText.isEmpty {
                blocks.append(.text(id: textBlockId, text: visibleText, citations: evidence.citations, isTemplate: false))
            }
            var snap = initialDraft
            // A partial director turn cannot continue via the ordinary chat prefix path,
            // which has no record of the outstanding role calls or synthesis stage.
            snap.prefixEnabled = false
            snap.content = visibleText
            snap.reasoning = pass1Thinking
            snap.thinkingSeconds = thinkingElapsed
            snap.blocks = blocks
            snap.usage = lastUsage
            snap.stopReason = lastStopReason
            snap.status = status
            return snap
        }

        materializeLiveReply = {
            makeLiveSnapshot(visibleText: CharacterCreationService.visibleDirectorStreamPrefix(pass1RawText))
        }
        func failDirector(_ error: Error, visibleText: String, restoringDraft: Bool = false) {
            let attachmentError = restoringDraft
                ? AttachmentDeliveryError.rejection(error, current: currentQuestion.files) : nil
            if let attachmentError {
                if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                showToast(attachmentError.localizedDescription)
            }
            let refused = (error as? StudioResponseError) == .refused
            if refused {
                pass1Thinking = ""
                evidence = DirectorEvidence()
                lastStopReason = "refusal"
            }
            var failed = makeLiveSnapshot(visibleText: refused ? "" : visibleText, status: .error)
            failed.errorMessage = attachmentError?.localizedDescription
                ?? Self.friendlyStreamErrorMessage(error, locale: settings.locale, receivedContent: !visibleText.isEmpty)
            liveReply.message = nil
            commitReply(failed, sessionId: sessionId)
        }
        let requestAiTitle = wantsTitle && ChatTitleGenerator.effectiveAutoGenerateTitle(
            preference: settings.autoGenerateTitle, isUsingDeepSeekAccount: useAccount)
        let pass1Params = AIClient.StreamParams(
            history: currentHistory,
            compactions: sessionCompactions,
            question: qPass1,
            prefixReply: nil,
            useAccount: useAccount,
            apiProtocol: apiProtocol,
            baseUrl: baseUrl,
            secret: secret,
            model: model,
            customSystemPrompt: directorSysPrompt,
            thinkingEnabled: thinkingEnabled,
            searchEnabled: searchEnabled,
            wantsTitle: requestAiTitle,
            latestReminder: latestReminder,
            omitExtendedFor1M: omitExtendedFor1M,
            rejectedFileIds: [],
            imageCap: imageCap,
            openAIFileBlockStyle: fileStyle,
            openAISearchMode: openAISearchMode,
            openAIIncludeThinking: openAIIncludeThinking,
            maxOutputTokens: settings.maxOutputTokens, imageMemory: imageMemoryPlan, markUnsent: hasNextQuota,
            originalDocumentQuery: rawQuestionText,
            fixedMemories: session(withId: sessionId)?.fixedMemories ?? [],
            searchReference: searchReference,
            allowAutomaticLinkReading: false
        )

        let accepted: AIClient.StreamParams
        let plan: (preText: String, calls: [ParsedCharacterCall])
        do {
            for hit in imageMemoryPlan?.hits ?? [] where hit.row.external {
                try await verifySharedImage(hit.row, session: sessionId, settings: settings)
            }
            guard validDirector() else { throw CancellationError() }
            accepted = try await CharacterCreationService.receiveDirectorResponse(
                pass1Params, validate: validDirector, refresh: refreshDirectorFiles
            ) { ev in
                guard generationID == generation else { throw CancellationError() }
                quotaAttempt.observe(ev)
                evidence.observe(ev)
                switch ev {
                case .blockStart(_, let block):
                    if case .thinking(_, let t, _, _, _, _) = block {
                        if thinkingStartDate == nil { thinkingStartDate = Date() }
                        if !t.isEmpty { pass1Thinking += t }
                    } else if case .text(_, let t, _, _) = block, !t.isEmpty {
                        pass1RawText += t
                    }
                case .thinkingDelta(_, let t):
                    if thinkingStartDate == nil { thinkingStartDate = Date() }
                    pass1Thinking += t
                case .blockStop:
                    if let start = thinkingStartDate, thinkingElapsed == nil, !pass1Thinking.isEmpty {
                        thinkingElapsed = max(0.1, Date().timeIntervalSince(start))
                    }
                case .textDelta(_, let t):
                    pass1RawText += t
                case .messageDelta(let stop, let title):
                    if let stop, !stop.isEmpty { lastStopReason = stop }
                    if let title, !title.isEmpty { pendingTitle = title }
                case .historyAttachmentsOmitted(let count):
                    if !reportedHistoryOmission {
                        reportOmittedHistory(count, in: sessionId, locale: settings.locale)
                        reportedHistoryOmission = true
                    }
                    return
                case .usage(let iTok, let oTok, let cTok):
                    lastUsage = MessageTokenUsage(
                        inputTokens: iTok ?? lastUsage?.inputTokens,
                        outputTokens: oTok ?? lastUsage?.outputTokens,
                        cachedInputTokens: cTok ?? lastUsage?.cachedInputTokens,
                        lastRequestInputTokens: iTok ?? lastUsage?.lastRequestInputTokens,
                        compactionVersion: requestVersion
                    )
                default:
                    break
                }

                let now = CACurrentMediaTime()
                if now - lastPublishAt >= 0.032 {
                    lastPublishAt = now
                    let safeVisible = CharacterCreationService.visibleDirectorStreamPrefix(pass1RawText)
                    liveReply.revision &+= 1
                    liveReply.message = makeLiveSnapshot(visibleText: safeVisible)
                }
            }
            quotaAttempt.finishStage()
            recordOptions(accepted)
            plan = try CharacterCreationService.completedDirectorPlan(pass1RawText)
        } catch is CancellationError {
            return
        } catch {
            guard validDirector(), !Task.isCancelled else { return }
            if quotaAttempt.canAdvance(error, hasNext: hasNextQuota) {
                switchingQuota = true
                throw error
            }
            failDirector(error, visibleText: CharacterCreationService.visibleDirectorStreamPrefix(pass1RawText),
                         restoringDraft: pass1RawText.isEmpty && pass1Thinking.isEmpty)
            return
        }

        guard validDirector(), !Task.isCancelled else { return }
        let (preNarrative, parsedCalls) = plan

        if parsedCalls.isEmpty {
            let cleanDirect = preNarrative
            let fallbackTitle = rawQuestionText.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            let provisionalTitle = fallbackTitle.isEmpty ? group.name : String(fallbackTitle.prefix(24))
            let finalTitle = pendingTitle ?? (wantsTitle ? provisionalTitle : nil)
            let doneDraft = makeLiveSnapshot(visibleText: cleanDirect, status: .done)
            liveReply.message = nil
            commitReply(doneDraft, sessionId: sessionId, title: finalTitle)
            if mayExtractRules {
                extractNewRules(session: sessionId, history: currentHistory, question: currentQuestion,
                                reply: doneDraft, route: route, settings: settings)
            }
            if requestAiTitle && useAccount && pendingTitle == nil && lastStopReason != "refusal" && !rawQuestionText.isEmpty {
                scheduleParallelTitleGeneration(
                    sessionId: sessionId,
                    provisionalTitle: provisionalTitle,
                    settings: settings,
                    useAccount: useAccount,
                    apiProtocol: apiProtocol,
                    baseUrl: baseUrl,
                    secret: secret,
                    model: route.nonThinkingModel,
                    question: rawQuestionText
                )
            }
            if !settings.ttsMuted && activeSessionId == sessionId && lastStopReason != "refusal" && !cleanDirect.isEmpty
                && UIApplication.shared.applicationState == .active {
                onAutoReadAloudReply?(doneDraft.id, cleanDirect)
            }
            return
        }

        liveReply.revision &+= 1
        liveReply.message = makeLiveSnapshot(visibleText: preNarrative)

        // Stage 2: Execute Isolated Character Dialogue API calls
        var completedResponses: [(CharacterCard, String)] = []
        var liveRecords: [CharacterInvocationRecord] = []
        let msgIdStr = assistantId.uuidString
        let sidStr = sessionId.uuidString

        let savedCalls: [String: [CharacterInvocationRecord]]
        do {
            savedCalls = try await Task.detached(priority: .userInitiated) {
                try db.loadCharacterCalls(sessionId: sidStr)
            }.value
        } catch {
            guard validDirector(), !Task.isCancelled else { return }
            AppLogStore.shared.record(.error, source: "studio.invocations", message: ClientDiagnostics.failure(error))
            failDirector(error, visibleText: preNarrative)
            return
        }
        guard validDirector(), !Task.isCancelled else { return }
        var previous = savedCalls
        for message in accepted.history where message.role == .assistant {
            let key = message.id.uuidString
            if let latest = studioStore.invocationsByMessageId[key] { previous[key] = latest }
        }
        let matchedCast = parsedCalls.compactMap { CharacterCreationService.matchCharacterInCast($0.characterName, cast: cast) }
        guard matchedCast.count == parsedCalls.count else {
            failDirector(StudioResponseError.characterUnavailable, visibleText: preNarrative)
            return
        }
        for (seqIdx, call) in parsedCalls.enumerated() {
            guard validDirector(), !Task.isCancelled else { return }
            let matchedChar = matchedCast[seqIdx]
            guard studioStore.activeBinding(for: sessionId)?.groupId == group.id,
                  studioStore.groupById(group.id) == group,
                  studioStore.characterById(matchedChar.id) == matchedChar else {
                failDirector(StudioResponseError.characterUnavailable, visibleText: preNarrative)
                return
            }

            var record = CharacterInvocationRecord(
                sessionId: sidStr,
                assistantMessageId: msgIdStr,
                characterId: matchedChar.id,
                characterName: matchedChar.name,
                avatarPreset: matchedChar.avatarPreset,
                avatarUri: matchedChar.avatarUri,
                injectedKnowledge: call.injectedKnowledge,
                promptToCharacter: call.promptToCharacter,
                characterReply: "",
                status: .streaming,
                seqOrder: seqIdx
            )
            liveRecords.append(record)
            let recPos = liveRecords.count - 1
            studioStore.publishInvocations(messageId: msgIdStr, records: liveRecords)

            do {
                let outcome = try await CharacterCreationService.invokeCharacterDialogue(
                    knowledgeDb: db,
                    config: llmConfig,
                    character: matchedChar,
                    group: group,
                    groupWorldbook: groupLore,
                    injectedKnowledge: call.injectedKnowledge,
                    promptToCharacter: call.promptToCharacter,
                    dialogueHistory: DirectorContext.dialogue(
                        session: sessionId, character: matchedChar.id, visible: accepted.history, calls: previous
                    )
                ) { [weak self] partial in
                    Task { @MainActor [weak self] in
                        guard let self, self.generationID == generation,
                              self.studioStore.activeBinding(for: sessionId)?.groupId == group.id,
                              self.studioStore.characterById(matchedChar.id) == matchedChar else { return }
                        var curList = self.studioStore.invocationsByMessageId[msgIdStr] ?? []
                        guard recPos < curList.count, curList[recPos].status == .streaming else { return }
                        curList[recPos].characterReply = partial
                        self.studioStore.publishInvocations(messageId: msgIdStr, records: curList)
                    }
                }
                guard validDirector(), !Task.isCancelled else { return }
                record.characterReply = outcome.replyText
                record.recalledMemoriesUsed = outcome.retrieval.pinnedMemories.count + outcome.retrieval.recalledMemories.count
                record.triggeredLoreTitles = outcome.retrieval.allMatchedLoreTitles
                record.status = .done
                record.elapsedMs = outcome.elapsedMs
                liveRecords[recPos] = record
                studioStore.publishInvocations(messageId: msgIdStr, records: liveRecords, persist: record)
                completedResponses.append((matchedChar, outcome.replyText))
            } catch is CancellationError {
                return
            } catch {
                guard validDirector(), !Task.isCancelled else { return }
                record.characterReply = "角色调用未完成，请重试"
                record.status = .error
                liveRecords[recPos] = record
                studioStore.publishInvocations(messageId: msgIdStr, records: liveRecords, persist: record)
                failDirector(error, visibleText: preNarrative)
                return
            }
        }

        guard validDirector(), !Task.isCancelled else { return }

        // Pass 2: Director Final Narrative Synthesis
        let feedbackBlock = completedResponses.map { c, r in
            "<character_response name=\"\(c.name)\">\n\(r)\n</character_response>"
        }.joined(separator: "\n\n")
        var synthesisPrompt = accepted.question.content + "\n\n"
        synthesisPrompt += evidence.synthesisSources
        if !preNarrative.isEmpty {
            synthesisPrompt += "【你已写出的开场铺垫（请自然续接其后，不要重复抄写这段开场）】\n\(preNarrative)\n\n"
        }
        synthesisPrompt += "【角色对话接口真实返回结果】\n\(feedbackBlock)\n\n"
        synthesisPrompt += "请综合以上角色真实回应中的语气、口癖、神态动作与态度立场，直接输出完整连贯的最终正文内容（严禁再输出任何 `<call_character>` 或 `<character_response>` XML 标签）。"

        let firstUsage = lastUsage
        var secondUsage = MessageTokenUsage(compactionVersion: requestVersion)
        lastStopReason = nil
        let opening = preNarrative.isEmpty ? "" : "\(preNarrative)\n\n"
        var pass2Buf = ""

        materializeLiveReply = {
            makeLiveSnapshot(visibleText: opening + CharacterCreationService.visibleDirectorStreamPrefix(pass2Buf))
        }
        var pass2Params = DirectorContext.synthesis(
            from: accepted, prompt: synthesisPrompt, model: llmConfig.modelNonThinking
        )
        pass2Params.wantsTitle = wantsTitle && (pendingTitle ?? "").isEmpty

        let finalAnswer: String
        do {
            let finalRequest = try await CharacterCreationService.receiveDirectorResponse(
                pass2Params, validate: validDirector, refresh: refreshDirectorFiles
            ) { ev in
                guard generationID == generation else { throw CancellationError() }
                evidence.observe(ev)
                switch ev {
                case .blockStart(_, let block):
                    if case .text(_, let t, _, _) = block, !t.isEmpty { pass2Buf += t }
                case .textDelta(_, let t):
                    pass2Buf += t
                case .messageDelta(let stop, let title):
                    if let stop, !stop.isEmpty { lastStopReason = stop }
                    if let title, !title.isEmpty { pendingTitle = title }
                case .historyAttachmentsOmitted(let count):
                    if !reportedHistoryOmission {
                        reportOmittedHistory(count, in: sessionId, locale: settings.locale)
                        reportedHistoryOmission = true
                    }
                    return
                case .usage(let iTok, let oTok, let cTok):
                    if let iTok, iTok > 0 { secondUsage.inputTokens = iTok }
                    if let oTok, oTok > 0 { secondUsage.outputTokens = oTok }
                    if let cTok, cTok >= 0 { secondUsage.cachedInputTokens = cTok }
                    lastUsage = .combined(first: firstUsage, last: secondUsage)
                default:
                    break
                }
                let now = CACurrentMediaTime()
                if now - lastPublishAt >= 0.032 {
                    lastPublishAt = now
                    let clean = opening + CharacterCreationService.visibleDirectorStreamPrefix(pass2Buf)
                    liveReply.revision &+= 1
                    liveReply.message = makeLiveSnapshot(visibleText: clean)
                }
            }
            if !pass2Params.omitExtendedFor1M && finalRequest.omitExtendedFor1M {
                sessionsRequiring1M.insert(sessionId)
            }
            finalAnswer = opening + (try CharacterCreationService.completedNarrative(pass2Buf))
        } catch is CancellationError {
            return
        } catch {
            guard validDirector(), !Task.isCancelled else { return }
            failDirector(error, visibleText: opening + CharacterCreationService.visibleDirectorStreamPrefix(pass2Buf))
            return
        }

        guard validDirector(), !Task.isCancelled else { return }
        let fallbackTitle = rawQuestionText.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        let provisionalTitle = fallbackTitle.isEmpty ? group.name : String(fallbackTitle.prefix(24))
        let finalTitle = pendingTitle ?? (wantsTitle ? provisionalTitle : nil)
        let doneDraft = makeLiveSnapshot(visibleText: finalAnswer, status: .done)
        liveReply.message = nil
        commitReply(doneDraft, sessionId: sessionId, title: finalTitle)
        if mayExtractRules {
            extractNewRules(session: sessionId, history: currentHistory, question: currentQuestion,
                            reply: doneDraft, route: route, settings: settings)
        }
        if requestAiTitle && useAccount && pendingTitle == nil && lastStopReason != "refusal" && !rawQuestionText.isEmpty {
            scheduleParallelTitleGeneration(
                sessionId: sessionId,
                provisionalTitle: provisionalTitle,
                settings: settings,
                useAccount: useAccount,
                apiProtocol: apiProtocol,
                baseUrl: baseUrl,
                secret: secret,
                model: route.nonThinkingModel,
                question: rawQuestionText
            )
        }
        if !settings.ttsMuted && activeSessionId == sessionId && lastStopReason != "refusal" && !finalAnswer.isEmpty
            && UIApplication.shared.applicationState == .active {
            onAutoReadAloudReply?(doneDraft.id, finalAnswer)
        }
    }
}

private struct HistoryUnavailable: LocalizedError {
    var errorDescription: String? { "本地对话记录尚不可用，请稍后重试。" }
}

private struct HistoryImportInProgress: LocalizedError {
    var errorDescription: String? { "正在导入历史对话，请稍候。" }
}
