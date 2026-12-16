import Foundation
import SwiftUI
import UIKit

/// Created synchronously when the picker confirms a batch, before any iCloud
/// transfer. The callbacks keep the original draft and provider for the batch.
struct PhotoSelection: Sendable {
    let receive: @MainActor @Sendable (Data, String, String?) async -> Void
    let failed: @MainActor @Sendable (String) -> Void
    let finish: @MainActor @Sendable () -> Void
}

/// Isolated per-session draft store so typing in the composer NEVER invalidates
/// ChatView, MessageList, or SessionDrawerView (zero keystroke frame drops!).
@MainActor
final class DraftStore: ObservableObject {
    @Published var drafts: [String: DraftEntry] = [:]
    @Published var preparingSend = false
    @Published private var fileReads: [UUID: String] = [:]

    // Reserve the draft synchronously, before a provider read or local copy starts.
    // Otherwise a quick Send can consume just the text while files are still being read.
    func readFiles(for sessionId: UUID?, _ operation: @escaping @Sendable (UUID) async -> Void) {
        let token = beginFileRead(for: sessionId)
        Task.detached(priority: .userInitiated) {
            await operation(token)
            await self.finishFileRead(token)
        }
    }

    func beginFileRead(for sessionId: UUID?) -> UUID {
        let token = UUID()
        fileReads[token] = key(for: sessionId)
        return token
    }

    func isReading(_ token: UUID) -> Bool { fileReads[token] != nil }
    func finishFileRead(_ token: UUID) { fileReads.removeValue(forKey: token) }
    func hasPendingFiles(for sessionId: UUID?) -> Bool { fileReads.values.contains(key(for: sessionId)) }

    func beginPhotoSelection(
        for sessionId: UUID?,
        onToast: @escaping (String) -> Void,
        save: @escaping @MainActor (Data, String, String?) -> Task<Bool, Never>?
    ) -> PhotoSelection {
        let token = beginFileRead(for: sessionId)
        let draftKey = key(for: sessionId)
        let reject: @MainActor @Sendable (String) -> Void = { [self] name in
            guard isReading(token) else { return }
            let reason = "照片「\(name)」读取失败，请移除后重新选择"
            var draft = draft(for: sessionId)
            if draft.attachments.count < AttachmentStore.maxCount {
                let file = FileAttachment(name: name, size: 0, isImage: true)
                draft.attachments.append(DraftAttachment(id: file.id, file: file, status: .failed(reason)))
                drafts[draftKey] = draft
            }
            onToast(reason)
        }
        return PhotoSelection(receive: { [self] data, name, assetId in
            guard isReading(token) else { return }
            if let assetId, draft(for: sessionId).attachments.contains(where: { $0.sourcePhotoAssetId == assetId }) {
                return
            }
            guard let task = save(data, name, assetId), await task.value else {
                if let assetId, draft(for: sessionId).attachments.contains(where: { $0.sourcePhotoAssetId == assetId }) {
                    return
                }
                reject(name)
                return
            }
        }, failed: reject, finish: { [self] in finishFileRead(token) })
    }

    func invalidateFileReads(for ids: Set<UUID>, clearAll: Bool) {
        let removed = Set(ids.map(\.uuidString))
        fileReads = fileReads.filter { !clearAll && !removed.contains($0.value) }
    }

    func restoreIfUnchanged(_ draft: DraftEntry, for sessionId: UUID) {
        let draftKey = key(for: sessionId)
        guard !hasPendingFiles(for: sessionId), (drafts[draftKey] ?? DraftEntry()) == DraftEntry() else { return }
        drafts[draftKey] = draft
    }

    private func key(for sessionId: UUID?) -> String {
        sessionId?.uuidString ?? "new"
    }

    func draft(for sessionId: UUID?) -> DraftEntry {
        drafts[key(for: sessionId)] ?? DraftEntry()
    }

    func setText(_ text: String, for sessionId: UUID?) {
        let k = key(for: sessionId)
        var entry = drafts[k] ?? DraftEntry()
        if entry.text == text { return }
        entry.text = text
        drafts[k] = entry
    }

    func canSend(for sessionId: UUID?, isBusy: Bool) -> Bool {
        guard !isBusy, !preparingSend, !hasPendingFiles(for: sessionId) else { return false }
        let d = draft(for: sessionId)
        let hasText = !d.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasFiles = !d.attachments.isEmpty
        guard hasText || hasFiles else { return false }
        return d.attachments.allSatisfy { $0.status == .done }
    }

    func consumeDraft(for sessionId: UUID?) -> DraftEntry {
        let k = key(for: sessionId)
        let current = drafts[k] ?? DraftEntry()
        drafts[k] = DraftEntry()
        return current
    }

    func removeDraft(for sessionId: UUID?) {
        let draftKey = key(for: sessionId)
        fileReads = fileReads.filter { $0.value != draftKey }
        drafts.removeValue(forKey: draftKey)
    }

    func clearAll() {
        fileReads.removeAll()
        drafts.removeAll()
    }

    @discardableResult
    func addFile(
        data: Data,
        fileName: String,
        isImage: Bool,
        sourcePhotoAssetId: String? = nil,
        selectedContext: AttachmentRequestContext? = nil,
        for sessionId: UUID?,
        settings: SettingsStore,
        onToast: @escaping (String) -> Void
    ) -> Task<Bool, Never>? {
        let k = key(for: sessionId)
        let entry = drafts[k] ?? DraftEntry()
        guard entry.attachments.count < AttachmentStore.maxCount else {
            onToast("上传文件最多支持 \(AttachmentStore.maxCount) 个")
            return nil
        }
        let policy = AttachmentPolicy(settings: settings)
        do {
            try policy.validate(name: fileName, isImage: isImage, bytes: data.count)
        } catch {
            onToast(error.localizedDescription)
            return nil
        }

        let isOpenAIMode = !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == .openai
        let openAICap = isOpenAIMode ? AIClient.openAIFileCapability(for: settings.effectiveBaseUrl) : .unknown
        if isOpenAIMode && !isImage && openAICap == .unsupported && !AIClient.canInlineTextFile(name: fileName, size: data.count) {
            onToast(AIClientError.openAIFilesUnsupported.localizedDescription)
            return nil
        }

        let token = beginFileRead(for: sessionId)
        let expectedContext = selectedContext ?? AttachmentRequestContext(settings: settings)
        return Task.detached(priority: .userInitiated) {
            do {
                let file: FileAttachment = try autoreleasepool {
                    let (saved, _) = try AttachmentStore.saveLocally(data: data, originalName: fileName, isImage: isImage)
                    return saved
                }
                let added = await MainActor.run { () -> Bool in
                    guard self.isReading(token) else { return false }
                    defer { self.finishFileRead(token) }
                    var current = self.drafts[k] ?? DraftEntry()
                    guard current.attachments.count < AttachmentStore.maxCount else {
                        onToast("上传文件最多支持 \(AttachmentStore.maxCount) 个")
                        return false
                    }
                    let activePolicy = AttachmentPolicy(settings: settings)
                    do { try activePolicy.validateForDelivery(name: file.name, isImage: file.isImage, bytes: file.size) }
                    catch { onToast(error.localizedDescription); return false }
                    let isOpenAIMode = !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == .openai
                    let openAICap = isOpenAIMode ? AIClient.openAIFileCapability(for: settings.effectiveBaseUrl) : .unknown
                    if let assetId = sourcePhotoAssetId,
                       current.attachments.contains(where: { $0.sourcePhotoAssetId == assetId }) {
                        return false
                    }
                    guard AttachmentRequestContext(settings: settings) == expectedContext else {
                        let reason = "当前渠道已改变，请确认后重试上传"
                        current.attachments.append(DraftAttachment(id: file.id, file: file, status: .failed(reason), sourcePhotoAssetId: sourcePhotoAssetId))
                        self.drafts[k] = current
                        onToast(reason)
                        return true
                    }
                    let isGeminiMode = !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == .gemini
                    // OpenAI / Gemini 模式下本地就绪判断：
                    // - Gemini 原生协议通过 inlineData / 纯文本直传，不走 /files 上传；
                    // - OpenAI 已确认不支持 /files 或未知端点的图片走本地内联。
                    let shouldLocalReady = isGeminiMode || (isOpenAIMode && (
                        openAICap == .unsupported || (openAICap == .unknown && isImage)
                    ))
                    if shouldLocalReady {
                        current.attachments.append(DraftAttachment(id: file.id, file: file, status: .done, sourcePhotoAssetId: sourcePhotoAssetId))
                        self.drafts[k] = current
                    } else {
                        current.attachments.append(DraftAttachment(id: file.id, file: file, status: .uploading, sourcePhotoAssetId: sourcePhotoAssetId))
                        self.drafts[k] = current
                        self.uploadAttachment(fileId: file.id, file: file, draftKey: k, settings: settings, onToast: onToast)
                    }
                    return true
                }
                if !added, let copy = AttachmentStore.localURL(for: file) {
                    // Only a just-created UUID copy which was never published.
                    try? FileManager.default.removeItem(at: copy)
                }
                return added
            } catch {
                await MainActor.run {
                    self.finishFileRead(token)
                    AppLogStore.shared.record(.error, source: "attachment.save", message: ClientDiagnostics.failure(error))
                    onToast("读取附件失败：\(error.localizedDescription)")
                }
                return false
            }
        }
    }

    func retryAttachment(
        fileId: String,
        for sessionId: UUID?,
        settings: SettingsStore,
        onToast: @escaping (String) -> Void
    ) {
        let k = key(for: sessionId)
        guard var entry = drafts[k],
              let idx = entry.attachments.firstIndex(where: { $0.id == fileId })
        else { return }
        let file = entry.attachments[idx].file
        do { try AttachmentPolicy(settings: settings).validateForDelivery(name: file.name, isImage: file.isImage, bytes: file.size) }
        catch { onToast(error.localizedDescription); return }
        guard let url = AttachmentStore.localURL(for: file), FileManager.default.isReadableFile(atPath: url.path) else {
            onToast("附件「\(file.name)」原件不可用，请重新选择")
            return
        }
        if !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == .gemini {
            entry.attachments[idx].status = .done
            drafts[k] = entry
            return
        }
        let isOpenAIMode = !settings.isUsingDeepSeekAccount && settings.effectiveProtocol == .openai
        if isOpenAIMode {
            // 用户手动重试时清空该端点的 unsupported 缓存，便于服务端刚上线 /files 时立即重探
            if AIClient.openAIFileCapability(for: settings.effectiveBaseUrl) == .unsupported {
                AIClient.clearOpenAIFileCapability(for: settings.effectiveBaseUrl)
            }
        }
        entry.attachments[idx].status = .uploading
        drafts[k] = entry
        uploadAttachment(fileId: fileId, file: file, draftKey: k, settings: settings, onToast: onToast)
    }

    func removeAttachment(fileId: String, for sessionId: UUID?) {
        let k = key(for: sessionId)
        guard var entry = drafts[k] else { return }
        entry.attachments.removeAll { $0.id == fileId }
        drafts[k] = entry
    }

    private func uploadAttachment(
        fileId: String,
        file: FileAttachment,
        draftKey k: String,
        settings: SettingsStore,
        onToast: @escaping (String) -> Void
    ) {
        let secret = settings.activeSecret
        let useAccount = settings.isUsingDeepSeekAccount
        let apiProtocol = settings.effectiveProtocol
        let isOpenAIMode = !useAccount && apiProtocol == .openai
        let baseUrl = settings.effectiveBaseUrl
        let purpose = AttachmentStore.uploadPurpose(fileName: file.name, isImage: file.isImage)
        let scope = AIClient.providerScope(apiProtocol: apiProtocol, useAccount: useAccount, baseUrl: baseUrl, secret: secret)
        let localURL = AttachmentStore.localURL(for: file)

        Task {
            do {
                let serverId = try await AIClient.uploadFile(
                    fileURL: localURL,
                    fileName: file.name,
                    mimeType: file.mimeType,
                    purpose: purpose,
                    secret: secret,
                    useAccount: useAccount,
                    baseUrl: baseUrl,
                    apiProtocol: apiProtocol
                )
                guard var entry = drafts[k],
                      let idx = entry.attachments.firstIndex(where: { $0.id == fileId })
                else { return }
                entry.attachments[idx].file.serverId = serverId
                entry.attachments[idx].file.serverIdScope = scope
                entry.attachments[idx].status = .done
                drafts[k] = entry
            } catch {
                guard var entry = drafts[k],
                      let idx = entry.attachments.firstIndex(where: { $0.id == fileId })
                else { return }
                if isOpenAIMode && AIClient.isOpenAIFilesEndpointUnsupportedError(error) {
                    AIClient.setOpenAIFileCapability(.unsupported, for: baseUrl)
                    if file.isImage || AIClient.canInlineTextFile(name: file.name, size: file.size) {
                        entry.attachments[idx].file.serverId = nil
                        entry.attachments[idx].file.serverIdScope = nil
                        entry.attachments[idx].status = .done
                        drafts[k] = entry
                        return
                    }
                    let msg = AIClientError.openAIFilesUnsupported.localizedDescription
                    entry.attachments[idx].status = .failed(msg)
                    drafts[k] = entry
                    onToast(msg)
                    return
                }
                entry.attachments[idx].status = .failed(error.localizedDescription)
                drafts[k] = entry
                let desc = error.localizedDescription
                AppLogStore.shared.record(.error, source: "attachment.upload", message: ClientDiagnostics.failure(error))
                onToast(desc.hasPrefix("附件上传失败") || desc.hasPrefix("上传失败") ? desc : "附件上传失败：\(desc)")
            }
        }
    }
}

/// Lightweight sidebar metadata (mirrors Android SessionSummary) — NEVER changes during streaming deltas!
struct SessionSummaryItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let updatedAt: Date
    let isPinned: Bool
    let pinnedAt: Date?
}

/// Pre-grouped sidebar bucket computed once per list mutation using O(1)-amortized monotonic month tracking
/// (zero per-render `DateFormatter` storms across 50,000+ historical sessions).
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

/// Zero-copy contiguous index range pointing into `SessionListStore.summaries`,
/// replacing a duplicate 50,000-element `SessionSummaryItem` array (~4.5 MB saved on 4GB devices).
struct SessionBucketSlice: Identifiable, Equatable, Sendable {
    let kind: SessionBucket.Kind
    let range: Range<Int>
    var id: String { kind.id }
    var count: Int { range.count }
}

struct SessionListSnapshot: Sendable {
    let summaries: [SessionSummaryItem]
    let slices: [SessionBucketSlice]
}

/// Isolated sidebar list store so streaming tokens NEVER trigger sidebar re-sorts or date grouping!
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
        if sessions.count <= 512 {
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

@MainActor
final class LiveReplyStore: ObservableObject {
    @Published var message: ChatMessage?
    var revision: Int = 0
}

struct ImportProgress: Equatable {
    enum Phase: Equatable {
        case reading
        case merging
    }
    let phase: Phase
    let sessions: Int
    let images: Int
}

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

@MainActor
final class ChatStore: ObservableObject {
    @Published private(set) var sessions: [ChatSession] = []
    @Published private(set) var activeSessionId: UUID? {
        didSet {
            guard oldValue != activeSessionId else { return }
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
    @Published private(set) var importingHistory = false
    @Published private(set) var importProgress: ImportProgress?
    @Published var toastMessage: String?
    @Published var pendingIncomingFile: IncomingFileRequest?
    @Published var shareToChatFocusToken = 0
    @Published private(set) var pendingJumpMessageId: UUID?
    @Published private(set) var pendingJumpQuery: String?
    @Published private(set) var pendingJumpToken: Int = 0
    @Published private(set) var historyLoaded = false
    private(set) var scaleStartupReport: String?
    @Published private(set) var historyLoadFailed = false

    /// Wired by `ChatView` so settled assistant replies auto-speak when `!settings.ttsMuted`.
    var onAutoReadAloudReply: ((UUID, String) -> Void)?

    /// Dedicated isolated sub-stores so typing and streaming NEVER cause whole-app redraws.
    let draftStore = DraftStore()
    let listStore = SessionListStore()
    let liveReply = LiveReplyStore()
    let studioStore = CharacterStudioStore()

    private var activeTask: Task<Void, Never>?
    private var generationID: UUID? {
        didSet { if generationID != oldValue { materializeLiveReply = nil } }
    }
    // Capture the complete buffers lazily, so an ordinary save never falls behind
    // the last checkpoint or forces a copy of a long response on each SSE event.
    private var materializeLiveReply: (@MainActor () -> ChatMessage)?
    private var pendingHistoryCleanup: [HistoryCleanup] = []
    private var cleaningHistory = false
    private var deletingHistory = false
    private var queuedDeletions = Set<UUID>()
    private var streamingAssistantId: UUID?
    private var compactionTasks: [UUID: Task<CompactionOutcome, Never>] = [:]
    private var toastTask: Task<Void, Never>?
    private var saveWorkItem: DispatchWorkItem?
    private var saveToken: UUID?
    private var saveRetryTask: Task<Void, Never>?
    private var saveRetryAttempt = 0
    private var walNeedsCheckpoint = false
    private var lastIcloudBackupAt: Date?
    private var manuallyRenamedSessions: Set<UUID> = []
    private var pendingSettingsSessionId: UUID?
    private var sessionsRequiring1M: Set<UUID> = []
    private var rejectedHistoryImageOrder: [String] = []
    private var rejectedHistoryImageIds: Set<String> = []
    private static let rejectedHistoryImagesStorageKey = "nuwa_rejected_history_images"
    private static let maxStoredRejectedHistoryImages = 500
    private var consumingPendingMigration = false
    private var pendingAutoImports: [IncomingFileRequest] = []
    private var consumedShareTokens = Set<String>()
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

    private static var storageURL: URL {
        if let url = ScaleHistoryFixture.storeURL { return url }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Nuwa", isDirectory: true)
        return dir.appendingPathComponent("sessions.json")
    }

    init() {
        studioStore.onWriteFailure = { [weak self] message in self?.showToast(message) }
        loadRejectedHistoryImages()
        loadAsync()
    }

    // MARK: - Background Stream Keep-Alive

    func handleSceneInactive() {
        guard !NuwaUITestMode.isStressTestEnabled, historyLoaded else { return }
        let hasLive = isGenerating && (materializeLiveReply != nil || liveReply.message != nil)
        if hasLive || saveWorkItem != nil || hasUnpersistedDirtySessions {
            scheduleSave(immediate: true)
        }
    }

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

    func handleForegroundActive() {
        if historyLoaded, !pendingHistoryCleanup.isEmpty {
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

    private func loadRejectedHistoryImages() {
        guard let stored = UserDefaults.standard.stringArray(forKey: Self.rejectedHistoryImagesStorageKey) else {
            return
        }
        var seen: Set<String> = []
        var ordered: [String] = []
        for id in stored where !id.isEmpty && seen.insert(id).inserted {
            ordered.append(id)
        }
        if ordered.count > Self.maxStoredRejectedHistoryImages {
            ordered = Array(ordered.suffix(Self.maxStoredRejectedHistoryImages))
            seen = Set(ordered)
        }
        rejectedHistoryImageOrder = ordered
        rejectedHistoryImageIds = seen
    }

    @discardableResult
    private func markRejectedHistoryImage(_ fileId: String) -> Bool {
        guard !fileId.isEmpty, rejectedHistoryImageIds.insert(fileId).inserted else {
            return false
        }
        rejectedHistoryImageOrder.append(fileId)
        if rejectedHistoryImageOrder.count > Self.maxStoredRejectedHistoryImages {
            rejectedHistoryImageOrder = Array(rejectedHistoryImageOrder.suffix(Self.maxStoredRejectedHistoryImages))
            rejectedHistoryImageIds = Set(rejectedHistoryImageOrder)
        }
        UserDefaults.standard.set(rejectedHistoryImageOrder, forKey: Self.rejectedHistoryImagesStorageKey)
        return true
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

    func handleMemoryWarning() {
        evictCleanNonActiveSessions()
        clearTimelineCache(keepingActive: activeSessionId != nil)
    }

    private func evictCleanNonActiveSessions() {
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        guard !loadedSessionIds.isEmpty else { return }
        var toEvict: [(Int, UUID)] = []
        for id in loadedSessionIds where id != activeSessionId && id != streamingSessionId {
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

    func matchingSessionIDs(query: String) async -> Set<UUID> {
        let hits = await searchSessions(query: query)
        return Set(hits.keys)
    }

    /// UI path. Preserve every matching title without building a dictionary
    /// of snippets for rows that are not visible. Reject stale catalog offsets.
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
                        let combined = m.reasoning.isEmpty
                            ? m.content
                            : (m.content.isEmpty ? m.reasoning : "\(m.content)\n\(m.reasoning)")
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
            if let role = studioStore.activeBinding(for: id) {
                let binding = try await studioStore.persistBinding(branched.id, from: role)
                guard !committingImport, !importingHistory, sessionIndex(for: id) != nil,
                      studioStore.activeBinding(for: id) == role else {
                    studioStore.discardUnusedBinding(binding)
                    return nil
                }
                studioStore.publishBinding(binding, consumePending: false)
            }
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

    private func beginDeletion(ids: Set<UUID>, clearAll: Bool) {
        guard historyLoaded, !committingImport, !importingHistory else { return }
        deletingHistory = true
        committingImport = true
        importingHistory = true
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
        if clearAll {
            for session in sessions where session.hasLoadedMessages {
                for message in session.messages { names.formUnion(message.files.compactMap(\.localFileName)) }
            }
            for draft in draftsBefore.values {
                names.formUnion(draft.attachments.compactMap { $0.file.localFileName })
            }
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

    private func onPersistenceQueue<T: Sendable>(
        _ operation: @escaping @Sendable (ChatHistoryPersistence) throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.persistenceQueue.async {
                continuation.resume(with: Result { try operation(Self.persistence) })
            }
        }
    }

    private func retryHistoryCleanup() async {
        guard !cleaningHistory, !NuwaUITestMode.isStressTestEnabled else { return }
        cleaningHistory = true
        defer { cleaningHistory = false }
        let url = Self.storageURL
        let index = searchIndex
        while let work = pendingHistoryCleanup.first {
            let removed = work.sessionIDs.subtracting(sessions.map(\.id))
            let clearAll = work.clearAll && sessions.isEmpty
            var remaining: [String] = []
            do { try await studioStore.removePersistedSessions(removed, clearAll: clearAll) }
            catch { remaining.append("角色记录") }
            do {
                try await Task.detached(priority: .utility) {
                    try index.removeCommittedSessions(removed, clearAll: clearAll)
                }.value
            } catch { remaining.append("搜索索引") }
            if !work.localFileNames.isEmpty {
                var keep = Set(draftStore.drafts.values.flatMap { $0.attachments.compactMap { $0.file.localFileName } })
                for session in sessions where session.hasLoadedMessages {
                    for message in session.messages { keep.formUnion(message.files.compactMap(\.localFileName)) }
                }
                do {
                    // A later import can have reused a name while cleanup was pending.
                    // Include evicted sessions, which only have metadata in memory.
                    if sessions.contains(where: { !$0.hasLoadedMessages }) {
                        let persisted = try await onPersistenceQueue { try $0.referencedLocalFiles(legacyURL: url) }
                        keep.formUnion(persisted)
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
            showToast("对话已删除，\(remaining.joined(separator: "、"))待清理，将在下次打开时重试")
            return
        }
    }

    func stopGenerating() {
        guard isGenerating else { return }
        let targetSid = streamingSessionId ?? activeSessionId
        if let sid = targetSid {
            stopCompaction(sid)
        }
        let receivedReply = materializeLiveReply?() ?? liveReply.message
        generationID = nil
        let targetAid = streamingAssistantId
        if let targetAid { studioStore.stopInvocations(for: targetAid) }
        streamingSessionId = nil
        streamingAssistantId = nil
        activeTask?.cancel()
        activeTask = nil
        isGenerating = false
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

    private func requireResolvedRole(_ id: UUID?) -> Bool {
        guard studioStore.canResolveRole(for: id) else {
            studioStore.loadAsync()
            showToast("角色或项目绑定读取失败，请稍后重试")
            return false
        }
        return true
    }

    func sendCurrentDraft(settings: SettingsStore) {
        guard historyLoaded, activeSession?.hasLoadedMessages != false else { return }
        if warnIfOtherSessionGenerating(locale: settings.locale) { return }
        let targetId = activeSessionId
        guard draftStore.canSend(for: targetId, isBusy: importingHistory || isGenerating) else { return }
        guard requireResolvedRole(targetId) else { return }
        let original = draftStore.draft(for: targetId)
        let newConversation = targetId == nil || (targetId == pendingSettingsSessionId && activeSession?.messages.isEmpty == true)
        if newConversation && !requireResolvedRole(nil) { return }
        let pending = newConversation ? studioStore.pendingNewSessionBinding : nil
        let originalBinding = studioStore.activeBinding(for: targetId)
        let context = AttachmentRequestContext(settings: settings)
        let secret = settings.activeSecret
        draftStore.preparingSend = true
        Task { @MainActor in
            defer { draftStore.preparingSend = false }
            do {
                let prepared = try await AIClient.prepareDraft(original, context: context, secret: secret)
                @MainActor func isCurrent() -> Bool {
                    activeSessionId == targetId && !importingHistory && !isGenerating
                        && (targetId == nil || activeSession?.hasLoadedMessages == true)
                        && !draftStore.hasPendingFiles(for: targetId)
                        && draftStore.draft(for: targetId) == original
                        && AttachmentRequestContext(settings: settings) == context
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
                _ = draftStore.consumeDraft(for: targetId)
                appendPreparedDraft(prepared, sessionId: sid, index: index, settings: settings)
            } catch {
                AppLogStore.shared.record(.warn, source: "chat.draft", message: ClientDiagnostics.failure(error))
                let detail = (error as? AttachmentDeliveryError)?.localizedDescription ?? "准备发送失败，请检查存储空间和网络"
                showToast("\(detail)。草稿已保留")
            }
        }
    }

    private func appendPreparedDraft(_ draft: DraftEntry, sessionId: UUID, index sIdx: Int, settings: SettingsStore) {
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
            searchEnabled: settings.searchEnabled,
            latestReminder: LocationCatalog.createLatestReminder(locale: settings.locale, location: settings.location),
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
            sourceDraft: draft
        )
    }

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
        let history = Array(path.prefix(idx))

        let editedUser = ChatMessage(role: .user, content: trimmed, files: original.files)
        let assistantMsg = ChatMessage(
            role: .assistant,
            content: "",
            status: .pending,
            thinkingEnabled: settings.thinkingEnabled,
            searchEnabled: settings.searchEnabled,
            latestReminder: LocationCatalog.createLatestReminder(locale: settings.locale, location: settings.location),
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
            settings: settings
        )
    }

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
        let history = Array(path.prefix(targetIdx - 1))
        let assistantMsg = ChatMessage(
            role: .assistant,
            content: "",
            status: .pending,
            thinkingEnabled: settings.thinkingEnabled,
            searchEnabled: settings.searchEnabled,
            latestReminder: LocationCatalog.createLatestReminder(locale: settings.locale, location: settings.location),
            model: settings.effectiveModel,
            billingSource: ReplyBilling.resolveBillingSource(settings)
        )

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
            settings: settings
        )
    }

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
            latestReminder: prefixSnapshot.latestReminder,
            settings: settings
        )
    }

    func selectVersion(messageId: UUID) {
        guard !committingImport, !isActiveSessionGenerating,
              let sessionId = activeSessionId,
              let sIdx = sessions.firstIndex(where: { $0.id == sessionId })
        else { return }
        sessions[sIdx].selectVersion(messageId: messageId)
        bumpSessionRevision(sessionId)
        scheduleSave()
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

    private func prepareFilesForRequest(
        sessionId: UUID,
        history: [ChatMessage],
        question: ChatMessage,
        settings: SettingsStore
    ) async throws -> (history: [ChatMessage], question: ChatMessage) {
        let secret = settings.activeSecret
        let useAccount = settings.isUsingDeepSeekAccount
        let apiProtocol = settings.effectiveProtocol
        let isOpenAIMode = !useAccount && apiProtocol == .openai
        let baseUrl = settings.effectiveBaseUrl
        let context = AttachmentRequestContext(settings: settings)
        let currentScope = context.scope
        func verifyRoute() throws {
            guard AttachmentRequestContext(settings: settings) == context else {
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
        let liveHistory = history.map { liveById[$0.id] ?? $0 }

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
            if isOpenAIMode && openAICap == .unknown && file.isImage {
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
                if error is AttachmentDeliveryError { throw error }
                throw AttachmentDeliveryError(fileName: file.name, reason: "上传失败，请确认当前渠道和网络后重试")
            }
        }

        let latestCap = isOpenAIMode ? AIClient.openAIFileCapability(for: baseUrl) : .deepseekFlat
        if !isOpenAIMode || latestCap == .deepseekFlat || latestCap == .openaiNested {
            let activeCompactions = sessions.first(where: { $0.id == sessionId })?.compactions
            let projectedHistory = ContextCompaction.projectContextItems(history: liveHistory, compactions: activeCompactions)
            var imageBudget = max(0, AIClient.maxRequestImages - liveQuestion.files.filter(\.isImage).count)
            for item in projectedHistory.reversed() {
                let itemFiles: [FileAttachment]
                switch item {
                case .round(let msg, _):
                    itemFiles = msg.files
                case .compaction(_, let carriedFiles):
                    itemFiles = carriedFiles
                }
                for file in itemFiles.reversed() {
                    if isOpenAIMode && AIClient.openAIFileCapability(for: baseUrl) == .unsupported {
                        break
                    }
                    if file.isImage {
                        if imageBudget <= 0 { continue }
                        imageBudget -= 1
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
        sessionId: UUID, context: AttachmentRequestContext, secret: String, settings: SettingsStore
    ) async throws -> (history: [ChatMessage], question: ChatMessage)? {
        guard let idx = sessionIndex(for: sessionId) else { return nil }
        let projected = ContextCompaction.projectContextItems(history: prepared.history, compactions: sessions[idx].compactions)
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
            guard AttachmentRequestContext(settings: settings) == context else { return nil }
            let fresh = try await AIClient.uploadStoredFile(file, context: context, secret: secret)
            for reference in prepared.question.files + historyFiles
            where reference.serverId == file.serverId && reference.serverIdScope == context.scope
                && reference.localFileName == file.localFileName {
                replacements[AttachmentUploadKey(reference)] = fresh
            }
        }
        try Task.checkCancellation()
        guard AttachmentRequestContext(settings: settings) == context, sessionIndex(for: sessionId) != nil else { return nil }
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

    private func streamReply(
        sessionId: UUID,
        assistantId: UUID,
        history: [ChatMessage],
        question: ChatMessage,
        prefixReply: ChatMessage?,
        latestReminder: String?,
        settings: SettingsStore,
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
        let model = settings.effectiveModel
        let attachmentContext = AttachmentRequestContext(settings: settings)
        let expectedRole = studioStore.activeBinding(for: sessionId)
        let billingSource = ReplyBilling.resolveBillingSource(settings)
        let customSystemPrompt = settings.systemPrompt
        let thinkingEnabled = prefixReply?.thinkingEnabled ?? settings.thinkingEnabled
        let searchEnabled = prefixReply?.searchEnabled ?? settings.searchEnabled
        let initialWantsTitle = sessions.first(where: { $0.id == sessionId })?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true

        if NuwaUITestMode.isStressTestEnabled {
            runSimulatedStressStream(
                sessionId: sessionId,
                assistantId: assistantId,
                question: question,
                thinkingEnabled: thinkingEnabled
            )
            return
        }

        streamingSessionId = sessionId
        streamingAssistantId = assistantId

        activeTask = Task {
            beginNetworkKeepAlive()
            defer { endNetworkKeepAlive() }
            let supportsReplyHaptics = UIDevice.current.userInterfaceIdiom == .phone
            var lastReplyHaptic: TimeInterval?
            var replyHaptics: UIImpactFeedbackGenerator?
            var omitExtendedFor1M = !searchEnabled && sessionsRequiring1M.contains(sessionId)
            var fileRetryAttempt = 0
            var skippedBadImages = 0
            var imageCap = AIClient.maxRequestImages
            var cachedPrepared: (history: [ChatMessage], question: ChatMessage)?
            var cachedRecalled: RecalledMemoryResult?
            var didPreSendPrepare = false
            var openAIFileStyleOverride: OpenAIFileBlockStyle?
            var openAIFormatRetried = false
            var openAIForceInlineFallback = false
            var openAISearchModeOverride: OpenAISearchMode?
            var triedOpenAISearchModes: Set<OpenAISearchMode> = []
            var openAIDisableThinking = false
            let isOpenAIMode = !useAccount && apiProtocol == .openai
            let maxFileRetries = 1
            let maxSkippedBadImages = 60

            for _ in 0..<80 {
                guard generationID == generation else { return }
                guard AttachmentRequestContext(settings: settings) == attachmentContext else {
                    if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                    setStreamError(sessionId: sessionId, assistantId: assistantId, message: "当前渠道已切换，请确认后重新发送")
                    break
                }
                var receivedContent = false
                var working: ChatMessage?
                let currentOpenAIFileStyle: OpenAIFileBlockStyle = openAIFileStyleOverride
                    ?? (AIClient.openAIFileCapability(for: baseUrl) == .openaiNested ? .openaiNested : .deepseekFlat)
                let activeOpenAISearchMode: OpenAISearchMode = (isOpenAIMode && searchEnabled && !omitExtendedFor1M)
                    ? (openAISearchModeOverride ?? AIClient.openAISearchMode(for: baseUrl, model: model))
                    : .none
                let activeOpenAIIncludeThinking: Bool = isOpenAIMode
                    && !openAIDisableThinking
                    && AIClient.shouldIncludeOpenAIThinking(for: baseUrl, model: model)
                do {
                    let prepared: (history: [ChatMessage], question: ChatMessage)
                    if let existingPrepared = cachedPrepared {
                        prepared = existingPrepared
                    } else {
                        let fresh = try await prepareFilesForRequest(
                            sessionId: sessionId,
                            history: history,
                            question: question,
                            settings: settings
                        )
                        guard generationID == generation, !Task.isCancelled else { return }
                        guard AttachmentRequestContext(settings: settings) == attachmentContext else {
                            throw AttachmentDeliveryError(fileName: question.files.first?.name ?? "本轮", reason: "当前渠道已改变")
                        }
                        cachedPrepared = fresh
                        prepared = fresh
                    }
                    guard generationID == generation else { return }

                    if !didPreSendPrepare {
                        didPreSendPrepare = true
                        if prefixReply == nil {
                            let currentSession = sessions.first(where: { $0.id == sessionId })
                            let initialCompactions = currentSession?.compactions
                            let isCharBound = studioStore.bindingsBySessionId[sessionId.uuidString]?.mode == .characterChat
                            let autoCompactEnabled = isCharBound || (settings.autoCompactEnabled && currentSession?.autoCompact == true)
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
                                if outcome.status == .failed {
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
                            let latestSession = sessions.first(where: { $0.id == sessionId })
                            let latestCompactions = latestSession?.compactions
                            let queryText = prepared.question.content
                            let historySnapshot = prepared.history
                            let recalled = await Task.detached(priority: .userInitiated) {
                                ContextCompaction.recallRelevantHistory(
                                    queryText: queryText,
                                    history: historySnapshot,
                                    compactions: latestCompactions
                                )
                            }.value
                            guard generationID == generation else { return }
                            if let recalled {
                                cachedRecalled = recalled
                                if let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
                                   let mIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == assistantId }) {
                                    sessions[sIdx].messages[mIdx].recalledMemory = RecalledMemory(
                                        roundNumbers: recalled.roundNumbers,
                                        spanTitles: recalled.spanTitles,
                                        blockText: recalled.blockText
                                    )
                                    bumpSessionRevision(sessionId)
                                    scheduleSave()
                                }
                            }
                        }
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
                                    guard AttachmentRequestContext(settings: settings) == attachmentContext else {
                                        throw AttachmentDeliveryError(fileName: question.files.first?.name ?? "本轮", reason: "当前渠道已改变，请确认后重新发送")
                                    }
                                    await executeCreationDirectorTurn(
                                        generation: generation,
                                        sourceDraft: sourceDraft,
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
                                        imageCap: imageCap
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

                    if !searchEnabled {
                        let hasUrlInQuestion = prepared.question.content.range(of: "https?://", options: [.regularExpression, .caseInsensitive]) != nil
                        if !hasUrlInQuestion {
                            let historySnapshot = prepared.history
                            let questionText = requestQuestion.content
                            let compactionsUpdatedAt = latestSessionForStats?.compactionsUpdatedAt
                            let isCurrently1M = sessionsRequiring1M.contains(sessionId)
                            let check1M = await Task.detached(priority: .userInitiated) { () -> (estimatedTokens: Int, shouldRelease: Bool) in
                                let stats = ContextCompaction.inspectContextStats(
                                    visibleMessages: historySnapshot,
                                    compactions: sessionCompactions,
                                    compactionsUpdatedAt: compactionsUpdatedAt
                                )
                                let qTok = ContextCompaction.estimateTextTokens(questionText)
                                let release: Bool
                                if isCurrently1M {
                                    let projected = ContextCompaction.projectContextItems(history: historySnapshot, compactions: sessionCompactions)
                                    release = ContextCompaction.shouldRelease1MMode(
                                        effectiveTokens: stats.effectiveTokens,
                                        questionTokens: qTok,
                                        projectedItems: projected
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

                    guard AttachmentRequestContext(settings: settings) == attachmentContext else {
                        throw AttachmentDeliveryError(fileName: question.files.first?.name ?? "本轮", reason: "当前渠道已改变，请确认后重新发送")
                    }
                    let wantsTitle = initialWantsTitle && !manuallyRenamedSessions.contains(sessionId)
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
                        searchEnabled: searchEnabled,
                        wantsTitle: wantsTitle,
                        latestReminder: latestReminder,
                        omitExtendedFor1M: omitExtendedFor1M,
                        rejectedFileIds: rejectedHistoryImageIds,
                        imageCap: imageCap,
                        openAIFileBlockStyle: currentOpenAIFileStyle,
                        openAIForceInlineFallback: openAIForceInlineFallback,
                        openAISearchMode: activeOpenAISearchMode,
                        openAIIncludeThinking: activeOpenAIIncludeThinking
                    )

                    guard let initSIdx = sessions.firstIndex(where: { $0.id == sessionId }),
                          let initMIdx = sessions[initSIdx].messages.firstIndex(where: { $0.id == assistantId })
                    else { break }
                    var draft = sessions[initSIdx].messages[initMIdx]
                    let requestVersion = ContextCompaction.projectionVersion(sessionCompactions)
                    if draft.model == nil { draft.model = model }
                    if draft.billingSource == nil { draft.billingSource = billingSource }
                    var pendingTitle: String?
                    var blockIndexMap: [Int: Int] = [:]
                    var liveBlockTexts: [Int: String] = [:]
                    var liveContentBuffer = draft.content
                    var liveReasoningBuffer = draft.reasoning
                    // Adaptive smooth display buffers: prevent bursty SSE jumps while keeping O(1) append cost.
                    var displayedContentBuffer = draft.content
                    var displayedReasoningBuffer = draft.reasoning
                    var displayedBlockTexts: [Int: String] = [:]
                    var pendingContentQueue = ""
                    var pendingReasoningQueue = ""
                    var pendingBlockQueues: [Int: String] = [:]
                    var lastThinkingElapsedUptime: TimeInterval = 0
                    var lastCheckpointUptime = ProcessInfo.processInfo.systemUptime
                    var lastCheckpointChars = liveContentBuffer.count + liveReasoningBuffer.count
                    var pendingFlush: Task<Void, Never>?
                    defer { pendingFlush?.cancel() }

                    @MainActor
                    func materializeDraft() -> ChatMessage {
                        draft.content = liveContentBuffer
                        draft.reasoning = liveReasoningBuffer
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
                        let queuedCount = queue.count
                        let step: Int
                        if queuedCount <= minChars {
                            step = queuedCount
                        } else if queuedCount > 240 {
                            step = max(minChars, queuedCount / 2)
                        } else {
                            step = max(minChars, Int(ceil(Double(queuedCount) / 3.2)))
                        }
                        let endIdx = queue.index(queue.startIndex, offsetBy: min(step, queuedCount))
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
                            displayedContentBuffer = liveContentBuffer
                            displayedReasoningBuffer = liveReasoningBuffer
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
                        let flushNs: UInt64
                        if byteCount > 18_000 {
                            flushNs = ChatMemoryBudget.isConstrainedDevice ? 72_000_000 : 48_000_000
                        } else if byteCount > 6_000 {
                            flushNs = ChatMemoryBudget.isConstrainedDevice ? 54_000_000 : 38_000_000
                        } else {
                            flushNs = ChatMemoryBudget.isConstrainedDevice ? 42_000_000 : 30_000_000
                        }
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
                        for try await event in AIClient.streamChat(params) {
                            guard generationID == generation else { return }
                            draft.status = .streaming
                            var forceImmediateFlush = false

                            switch event {
                            case .blockStart(let streamIdx, let block):
                                receivedContent = true
                                let localIdx = draft.blocks.count
                                blockIndexMap[streamIdx] = localIdx
                                draft.blocks.append(block)
                                switch block {
                                case .text(_, let initialText, _, _):
                                    liveBlockTexts[localIdx] = initialText
                                    displayedBlockTexts[localIdx] = initialText
                                case .thinking(_, let initialText, _, _, _, _):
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
                                liveContentBuffer += delta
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
                                liveReasoningBuffer += delta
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
                                        displayedReasoningBuffer = liveReasoningBuffer
                                        pendingReasoningQueue.removeAll(keepingCapacity: false)
                                        forceImmediateFlush = true
                                    case .text(let id, let existing, let cites, let isTemplate):
                                        draft.blocks[localIdx] = .text(
                                            id: id,
                                            text: finalBlockText ?? existing,
                                            citations: cites,
                                            isTemplate: isTemplate
                                        )
                                        displayedContentBuffer = liveContentBuffer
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
                                let totalChars = liveContentBuffer.count + liveReasoningBuffer.count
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
                    let fallbackTitle = question.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    commitReply(draft, sessionId: sessionId, title: pendingTitle ?? (fallbackTitle.isEmpty ? "新对话" : String(fallbackTitle.prefix(24))))
                    if let sIdxNow = sessionIndex(for: sessionId) {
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
                } catch AIClientError.openAISearchParamRejected where !receivedContent && isOpenAIMode && activeOpenAISearchMode != .none {
                    triedOpenAISearchModes.insert(activeOpenAISearchMode)
                    let nextMode = AIClient.nextOpenAISearchFallback(
                        current: activeOpenAISearchMode,
                        tried: triedOpenAISearchModes,
                        baseUrl: baseUrl
                    )
                    if nextMode == .none {
                        AIClient.setOpenAISearchMode(.none, for: baseUrl, model: model)
                    }
                    openAISearchModeOverride = nextMode
                    continue
                } catch AIClientError.openAIThinkingParamRejected where !receivedContent && isOpenAIMode && activeOpenAIIncludeThinking && !openAIDisableThinking {
                    AIClient.markOpenAIThinkingUnsupported(for: baseUrl, model: model)
                    openAIDisableThinking = true
                    continue
                } catch AIClientError.openAIFileBlockRejected(let message) where !receivedContent && isOpenAIMode {
                    if !openAIFormatRetried && currentOpenAIFileStyle == .deepseekFlat && !AIClient.isDeepSeekHost(baseUrl) {
                        openAIFormatRetried = true
                        openAIFileStyleOverride = .openaiNested
                        continue
                    }
                    AIClient.setOpenAIFileCapability(.unsupported, for: baseUrl)
                    let unsupportedFile = (cachedPrepared?.question.files ?? []).first {
                        !$0.isImage && !AIClient.canInlineTextFile(name: $0.name, size: $0.size)
                    }
                    if !openAIForceInlineFallback && unsupportedFile == nil {
                        openAIForceInlineFallback = true
                        continue
                    }
                    if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                    let fallbackErr: AIClientError = AIClient.isDeepSeekHost(baseUrl)
                        ? .openAIModelFileUnsupported(message)
                        : .openAIFilesUnsupported
                    let detail = unsupportedFile.map {
                        AttachmentDeliveryError(fileName: $0.name, reason: "当前模型不接受该文件，请切换渠道或移除附件").localizedDescription
                    } ?? fallbackErr.localizedDescription
                    setStreamError(sessionId: sessionId, assistantId: assistantId, message: detail)
                    break
                } catch let err as AIClientError where !receivedContent && !omitExtendedFor1M && err.is32kInputLimit {
                    omitExtendedFor1M = true
                    sessionsRequiring1M.insert(sessionId)
                    if searchEnabled {
                        showToast(
                            settings.locale == .enUS
                                ? "Context exceeds 32K; switched to 1M mode without web search"
                                : "当前对话超过 32K，已切至长上下文模式（本轮暂不联网搜索，整理记忆后可恢复）"
                        )
                    }
                    continue
                } catch AIClientError.tooManyImages(let reportedCap, let message) where !receivedContent {
                    if reportedCap > 0 && reportedCap < imageCap {
                        imageCap = reportedCap
                        continue
                    }
                    if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                    let error = AIClientError.tooManyImages(maxImages: reportedCap, message: message)
                    setStreamError(sessionId: sessionId, assistantId: assistantId, message: error.localizedDescription)
                    break
                } catch AIClientError.unsupportedImage(let historyFileIds, let message) where !receivedContent {
                    if !historyFileIds.isEmpty && skippedBadImages < maxSkippedBadImages {
                        var added = 0
                        for fileId in historyFileIds {
                            if markRejectedHistoryImage(fileId) {
                                added += 1
                            }
                        }
                        if added > 0 {
                            skippedBadImages += added
                            continue
                        }
                    }
                    let error = AIClientError.unsupportedImage(historyFileIds: historyFileIds, message: message)
                    setStreamError(sessionId: sessionId, assistantId: assistantId, message: error.localizedDescription)
                    break
                } catch AIClientError.invalidatedFiles(let targetIds, _) where !receivedContent {
                    guard generationID == generation else { return }
                    if fileRetryAttempt < maxFileRetries, let previous = cachedPrepared {
                        fileRetryAttempt += 1
                        do {
                            if let refreshed = try await refreshSentFiles(
                                targetIds, in: previous, sessionId: sessionId, context: attachmentContext,
                                secret: secret, settings: settings
                            ) {
                                guard generationID == generation else { return }
                                cachedPrepared = refreshed
                                continue
                            }
                        } catch {
                            guard generationID == generation else { return }
                            AppLogStore.shared.record(.warn, source: "chat.files", message: ClientDiagnostics.failure(error))
                        }
                    }
                    if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                    let error = AIClientError.invalidatedFiles(targetIds, message: "")
                    let detail = AttachmentDeliveryError.rejection(error, current: cachedPrepared?.question.files ?? question.files)
                    setStreamError(sessionId: sessionId, assistantId: assistantId, message: detail?.localizedDescription ?? error.localizedDescription)
                    break
                } catch {
                    guard generationID == generation else { return }
                    if !receivedContent, let refusal = AttachmentDeliveryError.rejection(error, current: question.files) {
                        if let sourceDraft { draftStore.restoreIfUnchanged(sourceDraft, for: sessionId) }
                        showToast(refusal.localizedDescription)
                        setStreamError(sessionId: sessionId, assistantId: assistantId, message: refusal.localizedDescription)
                        break
                    }
                    // 计费安全：模型 POST 已发出后若网络中断或切后台断连，无法确认服务端是否受理，
                    // 绝不静默重发第二次；统一落为错误状态由用户主动决定是否重试。
                    let friendlyMsg = Self.friendlyStreamErrorMessage(error, locale: settings.locale, receivedContent: receivedContent)
                    AppLogStore.shared.record(.error, source: "chatStore.stream", message: ClientDiagnostics.failure(error))
                    if var partial = working, receivedContent {
                        partial.status = .error
                        partial.errorMessage = friendlyMsg
                        commitReply(partial, sessionId: sessionId)
                    } else {
                        setStreamError(sessionId: sessionId, assistantId: assistantId, message: friendlyMsg)
                    }
                    break
                }
            }

            guard generationID == generation else { return }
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
                ? ["先别急，我刚把咖啡端过来。\n\n", "你刚才说的那件事我记下了，今晚一起核对。"]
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
            draft.status = .done
            let fallbackTitle = question.content.trimmingCharacters(in: .whitespacesAndNewlines)
            self.commitReply(
                draft,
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

    private func commitReply(_ reply: ChatMessage, sessionId: UUID, title: String? = nil) {
        guard let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
              let mIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == reply.id })
        else { return }
        var session = sessions[sIdx]
        var merged = reply
        merged.parentId = session.messages[mIdx].parentId
        merged.selectedChildId = session.messages[mIdx].selectedChildId
        session.messages[mIdx] = merged
        session.updatedAt = Date()
        if let title, !manuallyRenamedSessions.contains(sessionId),
           session.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            session.title = title
        }
        sessions[sIdx] = session
        bumpSessionRevision(sessionId)
    }

    private func setStreamError(sessionId: UUID, assistantId: UUID, message: String) {
        if let sIdx = sessions.firstIndex(where: { $0.id == sessionId }),
           let mIdx = sessions[sIdx].messages.firstIndex(where: { $0.id == assistantId }) {
            sessions[sIdx].messages[mIdx].status = .error
            sessions[sIdx].messages[mIdx].errorMessage = message
            bumpSessionRevision(sessionId)
        }
    }

    // MARK: - Context Compaction (Auto Pre-Send + Manual Batch Catch-Up + Edit / Restore)

    func stopCompaction(_ sessionId: UUID) {
        compactionTasks[sessionId]?.cancel()
    }

    private nonisolated static func describeCompactionError(
        _ error: Error,
        locale: AppLocale
    ) -> (status: Int?, message: String) {
        if let reason = error as? CompactionRejection {
            return (nil, reason.message(english: locale == .enUS))
        }
        if let apiError = error as? AIClientError {
            switch apiError {
            case .httpError(let code, _):
                if code == 401 || code == 402 {
                    return (
                        code,
                        L10n.t("compactErrorQuota", locale: locale)
                            .replacingOccurrences(of: "{status}", with: String(code))
                    )
                }
                if code == 429 {
                    return (429, L10n.t("compactErrorRateLimit", locale: locale))
                }
                if code == 400 || code == 413 {
                    return (
                        code,
                        L10n.t("compactErrorTooLarge", locale: locale)
                            .replacingOccurrences(of: "{status}", with: String(code))
                    )
                }
                if code >= 500 {
                    return (
                        code,
                        L10n.t("compactErrorServerBusy", locale: locale)
                            .replacingOccurrences(of: "{status}", with: String(code))
                    )
                }
                return (code, L10n.t("compactMemoryFailed", locale: locale))
            case .interruptedStream:
                return (nil, L10n.t("compactErrorInterrupted", locale: locale))
            default:
                return (nil, apiError.localizedDescription)
            }
        }
        if error is URLError {
            return (nil, L10n.t("compactErrorNetwork", locale: locale))
        }
        let desc = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return (nil, desc.isEmpty ? L10n.t("compactMemoryFailed", locale: locale) : desc)
    }

    private nonisolated static func compactionTransientInfo(_ error: Error) -> (retryable: Bool, isRateLimit: Bool) {
        if let apiError = error as? AIClientError {
            switch apiError {
            case .httpError(let code, _):
                if code == 429 { return (true, true) }
                if code >= 500 && code < 600 { return (true, false) }
                return (false, false)
            case .interruptedStream, .streamError:
                return (true, false)
            default:
                return (false, false)
            }
        }
        if error is URLError {
            return (true, false)
        }
        return (false, false)
    }

    @discardableResult
    func compactSession(
        _ sessionId: UUID,
        source: CompactionSource = .manual,
        settings: SettingsStore,
        historyOverride: [ChatMessage]? = nil,
        purgeDisabled: Bool = false,
        retryFailedOnly: Bool = false
    ) async -> CompactionOutcome {
        guard compactionTasks[sessionId] == nil, !importingHistory else {
            return CompactionOutcome(status: .busy)
        }
        guard let session = sessions.first(where: { $0.id == sessionId }),
              session.hasLoadedMessages
        else { return CompactionOutcome(status: .empty) }

        let visible = historyOverride ?? session.visibleMessages()
        if source == .auto,
           !settings.autoCompactEnabled || session.autoCompact != true {
            return CompactionOutcome(status: .empty)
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
        let model = SettingsStore.rankAIModel
        let compactionSecret = settings.activeRankAISecret
        let locale = settings.locale

        compactingProgress[sessionId] = CompactionProgress(done: 0, total: initialTargets.count)

        enum ChunkResult {
            case success(CompactionSpan)
            case split([CompactionTarget])
            case circuitBreaker(status: Int, message: String, detail: String)
            case failed(status: Int?, message: String, detail: String)
            case cancelled
        }

        let workerTask = Task<CompactionOutcome, Never> { @MainActor in
            self.beginNetworkKeepAlive()
            defer {
                self.endNetworkKeepAlive()
                self.compactionTasks.removeValue(forKey: sessionId)
                self.compactingProgress.removeValue(forKey: sessionId)
            }

            var queue = initialTargets
            var completed = 0
            var succeeded = 0
            var failed = 0
            var total = initialTargets.count
            var inFlight = 0
            var circuitBroken = false
            var cooldownUntilTs: TimeInterval = 0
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

            await withTaskGroup(of: (CompactionTarget, ChunkResult).self) { group in
                func enqueueUpToCapacity(liveSpans: [CompactionSpan]?) {
                    let allowedConcurrency = openingAnchorBarrier ? 1 : baseConcurrency
                    while !Task.isCancelled
                            && !circuitBroken
                            && inFlight < allowedConcurrency
                            && !queue.isEmpty {
                        var target = queue.removeFirst()
                        if !target.strippedPreviousSummaries {
                            target.previousSummaries = ContextCompaction.recentPreviousSummariesForMessages(
                                visibleMessages: visible,
                                compactions: liveSpans,
                                beforeRoundIndex: target.startRoundNumber - 1
                            )
                        }
                        inFlight += 1
                        let frozenTarget = target
                        let systemPrompt = ContextCompaction.systemPrompt(for: frozenTarget.scene)
                        let initialDelaySec = max(0.0, cooldownUntilTs - Date().timeIntervalSinceReferenceDate)

                        group.addTask {
                            let promptText = ContextCompaction.formatTranscriptForCompaction(frozenTarget) { file in
                                AttachmentStore.readTextForCompaction(for: file, maxChars: ContextCompaction.maxCompactionAttachmentCharsPerFile)
                            }
                            if initialDelaySec > 0 {
                                try? await Task.sleep(nanoseconds: UInt64(initialDelaySec * 1_000_000_000))
                                if Task.isCancelled { return (frozenTarget, .cancelled) }
                            }
                            let retryDelaysNs: [UInt64] = [1_500_000_000, 3_500_000_000]
                            let rateLimitDelaysNs: [UInt64] = [2_500_000_000, 5_000_000_000]

                            for attempt in 0...2 {
                                if Task.isCancelled { return (frozenTarget, .cancelled) }
                                do {
                                    let raw = try await AIClient.generateCompactionSummary(
                                        promptText: promptText,
                                        systemPrompt: systemPrompt,
                                        secret: compactionSecret
                                    )
                                    let span = try ContextCompaction.validateSummary(
                                        raw, target: frozenTarget, source: source, model: model
                                    )
                                    return (frozenTarget, .success(span))
                                } catch {
                                    if Task.isCancelled || error is CancellationError {
                                        return (frozenTarget, .cancelled)
                                    }
                                    if case AIClientError.httpError(let code, _) = error {
                                        if code == 401 || code == 402 {
                                            let info = Self.describeCompactionError(error, locale: locale)
                                            return (frozenTarget, .circuitBreaker(status: code, message: info.message, detail: (error as? CompactionRejection)?.rawValue ?? ClientDiagnostics.failure(error)))
                                        }
                                        if code == 400 || code == 413 {
                                            if let (left, right) = ContextCompaction.splitCompactionTarget(frozenTarget) {
                                                return (frozenTarget, .split([left, right]))
                                            }
                                            if !frozenTarget.strippedPreviousSummaries && !frozenTarget.previousSummaries.isEmpty {
                                                let stripped = CompactionTarget(
                                                    rounds: frozenTarget.rounds,
                                                    startMessageId: frozenTarget.startMessageId,
                                                    endMessageId: frozenTarget.endMessageId,
                                                    startRoundNumber: frozenTarget.startRoundNumber,
                                                    endRoundNumber: frozenTarget.endRoundNumber,
                                                    scene: frozenTarget.scene,
                                                    title: frozenTarget.title,
                                                    originalTokensEstimate: frozenTarget.originalTokensEstimate,
                                                    previousSummaries: [],
                                                    strippedPreviousSummaries: true
                                                )
                                                return (frozenTarget, .split([stripped]))
                                            }
                                            let info = Self.describeCompactionError(error, locale: locale)
                                            return (frozenTarget, .failed(status: info.status, message: info.message, detail: (error as? CompactionRejection)?.rawValue ?? ClientDiagnostics.failure(error)))
                                        }
                                    }
                                    let transient = Self.compactionTransientInfo(error)
                                    if transient.retryable && attempt < 2 {
                                        let ns = transient.isRateLimit ? rateLimitDelaysNs[attempt] : retryDelaysNs[attempt]
                                        try? await Task.sleep(nanoseconds: ns)
                                        if Task.isCancelled { return (frozenTarget, .cancelled) }
                                        continue
                                    }
                                    let info = Self.describeCompactionError(error, locale: locale)
                                    return (frozenTarget, .failed(status: info.status, message: info.message, detail: (error as? CompactionRejection)?.rawValue ?? ClientDiagnostics.failure(error)))
                                }
                            }
                            return (frozenTarget, .failed(status: nil, message: L10n.t("compactMemoryFailed", locale: locale), detail: "max retries reached"))
                        }
                    }
                }

                enqueueUpToCapacity(liveSpans: expectedSpans)

                for await (target, result) in group {
                    inFlight = max(0, inFlight - 1)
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
                            retry.split(target, into: parts)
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
                    case .failed(let status, let message, let detail):
                        if target.startRoundNumber == 1 {
                            openingAnchorBarrier = false
                        }
                        if status == 429 {
                            let nextCooldown = Date().timeIntervalSinceReferenceDate + 3.0
                            if nextCooldown > cooldownUntilTs {
                                cooldownUntilTs = nextCooldown
                            }
                        }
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
                return CompactionOutcome(status: .success, succeeded: succeeded, failed: 0, total: total)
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

    func exportDeepSeekZipDataAsync() async throws -> Data {
        guard historyLoaded else { throw HistoryUnavailable() }
        let snapshot = persistenceSnapshot(sessions).sessions
        let url = Self.storageURL
        return try await Task.detached(priority: .userInitiated) {
            try Self.exportSnapshot(snapshot, legacyURL: url)
        }.value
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
        asMarkdown: Bool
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
                var md = "# \(cleanTitle.isEmpty ? "Nuwa 对话记录" : cleanTitle)\n\n"
                for (i, r) in chosen.enumerated() {
                    md += "## 第 \(i + 1) 轮\n\n"
                    md += "**用户：**\n\n\(r.question.content.trimmingCharacters(in: .whitespacesAndNewlines))\n\n"
                    let think = r.reply.fullThinkingContent.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !think.isEmpty {
                        md += "<details><summary>深度思考</summary>\n\n\(think)\n\n</details>\n\n"
                    }
                    md += "**助手：**\n\n\(r.reply.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines))\n\n---\n\n"
                }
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
                        errorMessage: r.reply.errorMessage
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

    func exportAllSessionsZipURL() async throws -> URL {
        guard historyLoaded else { throw HistoryUnavailable() }
        let snapshot = persistenceSnapshot(sessions).sessions
        let url = Self.storageURL
        let fileName = DeepSeekZipExporter.defaultFileName()
        return try await Task.detached(priority: .userInitiated) {
            try ChatHistoryPersistence.withSessionLoader(legacyURL: url, consistentSnapshot: true) { read in
                try DeepSeekZipExporter.writeTemporaryZipFile(fileName: fileName, sessions: snapshot) { record in
                    guard !record.hasLoadedMessages else { return record }
                    var session = try read(record.id)
                    session.applyMetadata(from: record)
                    return session
                }
            }
        }.value
    }

    private nonisolated static func exportSnapshot(_ snapshot: [ChatSession], legacyURL: URL) throws -> Data {
        try ChatHistoryPersistence.withSessionLoader(legacyURL: legacyURL, consistentSnapshot: true) { read in
            try DeepSeekZipExporter.exportSessionsToZip(snapshot) { record in
                guard !record.hasLoadedMessages else { return record }
                var session = try read(record.id)
                session.applyMetadata(from: record)
                return session
            }
        }
    }

    func importFromFile(_ url: URL) async throws -> Int {
        try await importFromFileWithOutcome(url).importedCount
    }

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
            if url.host?.lowercased() == "share",
               let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let token = components.queryItems?.first(where: { $0.name == "token" })?.value,
               !token.isEmpty {
                consumeAppGroupShare(token: token, settings: settings)
            } else {
                consumePendingAppGroupShares(settings: settings)
            }
            return
        }
        if url.isFileURL {
            handleIncomingFileURL(url)
        }
    }

    func consumePendingAppGroupShares(settings: SettingsStore) {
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
            let manifestURL = NuwaShareGroup.manifestURL(in: folder)
            guard FileManager.default.fileExists(atPath: manifestURL.path) else { continue }
            consumeAppGroupShare(token: folder.lastPathComponent, settings: settings)
        }
    }

    private func consumeAppGroupShare(token: String, settings: SettingsStore) {
        guard !consumedShareTokens.contains(token),
              let folder = NuwaShareGroup.folderURL(forToken: token)
        else { return }
        let manifestURL = NuwaShareGroup.manifestURL(in: folder)
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(NuwaShareGroup.HandoffManifest.self, from: data)
        else {
            try? FileManager.default.removeItem(at: folder)
            return
        }
        consumedShareTokens.insert(token)
        ShareSuggestionDonor.donateUsage(mode: manifest.mode)

        let fileURLs = manifest.fileNames
            .map { folder.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        switch manifest.mode {
        case .import:
            if !fileURLs.isEmpty {
                Task { [weak self] in
                    defer { try? FileManager.default.removeItem(at: folder) }
                    guard let self else { return }
                    if !self.historyLoaded {
                        for _ in 0..<40 where !self.historyLoaded {
                            try? await Task.sleep(nanoseconds: 100_000_000)
                        }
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
                try? FileManager.default.removeItem(at: folder)
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        let result = try await self.importFromLink(text)
                        switch result {
                        case .share(let session):
                            self.showToast("已导入「\(session.title)」")
                        case .archive(let outcome):
                            self.showToast(Self.importSummaryToast(for: outcome, singleShare: false))
                        }
                    } catch {
                        self.showToast("导入失败：\(error.localizedDescription)")
                    }
                }
            } else {
                try? FileManager.default.removeItem(at: folder)
                showToast("未找到可导入的对话备份文件")
            }

        case .chat:
            shareToChatFocusToken += 1
            guard settings.hasActiveCredential else {
                try? FileManager.default.removeItem(at: folder)
                showToast("请先登录 DeepSeek 账号或配置 API Key 后再添加到对话")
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
                try? FileManager.default.removeItem(at: folder)
                if !(manifest.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    showToast("已添加到当前对话")
                }
                return
            }
            let currentCount = draftStore.draft(for: targetSession).attachments.count
            let remainingSlots = max(0, AttachmentStore.maxCount - currentCount)
            guard remainingSlots > 0 else {
                try? FileManager.default.removeItem(at: folder)
                showToast("上传文件最多支持 \(AttachmentStore.maxCount) 个")
                return
            }
            let selection = AttachmentRequestContext(settings: settings)
            draftStore.readFiles(for: targetSession) { [weak self] token in
                defer { try? FileManager.default.removeItem(at: folder) }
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
            try? FileManager.default.removeItem(at: folder)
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
        guard settings.hasActiveCredential else {
            request.cleanup()
            showToast("请先登录 DeepSeek 账号或配置 API Key 后再添加到对话")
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
        if !historyLoaded {
            for _ in 0..<40 where !historyLoaded {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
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

    func importFromShareLink(_ input: String) async throws -> ChatSession {
        guard historyLoaded else { throw HistoryUnavailable() }
        guard !importingHistory else { throw HistoryImportInProgress() }
        importingHistory = true
        defer { importingHistory = false }
        do {
            let session = try await ShareLinkImporter.fetchSharedSession(input: input)
            stopGenerating()
            let outcome = try await commitImportedSessions([session])
            activeSessionId = outcome.focusSessionId ?? session.id
            return session
        } catch {
            AppLogStore.shared.record(.error, source: "shareLink.import", message: ClientDiagnostics.failure(error))
            throw error
        }
    }

    func maybeAutoBackupToIcloud(settings: SettingsStore) {
        guard settings.icloudAutoBackup, !sessions.isEmpty else { return }
        if let last = lastIcloudBackupAt, Date().timeIntervalSince(last) < 3600 {
            return
        }
        guard DeepSeekZipExporter.isIcloudAvailable() else { return }
        let snapshot = persistenceSnapshot(sessions).sessions
        let url = Self.storageURL
        lastIcloudBackupAt = Date()
        Task.detached(priority: .utility) {
            _ = try? ChatHistoryPersistence.withSessionLoader(legacyURL: url, consistentSnapshot: true) { read in
                DeepSeekZipExporter.writeIcloudSnapshotFile(sessions: snapshot) { record in
                    guard !record.hasLoadedMessages else { return record }
                    var session = try read(record.id)
                    session.applyMetadata(from: record)
                    return session
                }
            }
        }
    }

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
                            return try staging.withPublishedImages(to: AttachmentStore.filesDirectory, commit: mergeAndSave)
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
                let incomingBranched = ChatSession(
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
        guard isGenerating, generationID != nil, let sid = streamingSessionId,
              let aid = streamingAssistantId, let reply = materializeLiveReply?() ?? liveReply.message
        else { return (source, []) }
        return StreamCheckpoint.overlay(source, sessionID: sid, assistantID: aid, reply: reply)
    }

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
                self.sessions[index] = loaded.0
                self.loadedSessionIds.insert(capturedRecord.id)
                self.cacheTimeline(loaded.1)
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
                self.sessionRevisions[record.id] = loadRev
                self.persistedRevisions[record.id] = loadRev
                self.sessions[index] = session
                self.loadedSessionIds.insert(record.id)
                self.cacheTimeline(timeline)
            case .failure(let error):
                AppLogStore.shared.record(.error, source: "chatStore.loadSession", message: ClientDiagnostics.failure(error))
                self.activeSessionLoadFailed = true
            }
        }
    }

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

    /// Two-stage Creation Director -> Isolated Character Dialogue API -> Narrative Synthesis engine.
    private func executeCreationDirectorTurn(
        generation: UUID,
        sourceDraft: DraftEntry?,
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
        imageCap: Int
    ) async {
        defer {
            if generationID == generation {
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
        let llmConfig = CharacterLLMConfig.from(settings)
        let useAccount = settings.isUsingDeepSeekAccount
        let apiProtocol = settings.effectiveProtocol
        let baseUrl = settings.effectiveBaseUrl
        let secret = settings.activeSecret
        let model = settings.effectiveModel
        let thinkingEnabled = settings.thinkingEnabled
        let searchEnabled = settings.searchEnabled

        let recentTailText = currentHistory.suffix(4).map {
            let ft = $0.fullTextContent
            return ft.isEmpty ? $0.content : ft
        }.joined(separator: "\n")

        let db = studioStore.knowledgeDb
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
            var blocks: [ReplyBlock] = []
            if !pass1Thinking.isEmpty {
                blocks.append(
                    .thinking(
                        id: thinkBlockId,
                        text: pass1Thinking,
                        signature: nil,
                        startedAt: thinkingStartDate,
                        endedAt: (!visibleText.isEmpty || status != .streaming) ? Date() : nil,
                        elapsedSeconds: thinkingElapsed
                    )
                )
            }
            if !visibleText.isEmpty {
                blocks.append(.text(id: textBlockId, text: visibleText, citations: [], isTemplate: false))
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
                lastStopReason = "refusal"
            }
            var failed = makeLiveSnapshot(visibleText: refused ? "" : visibleText, status: .error)
            failed.errorMessage = attachmentError?.localizedDescription
                ?? Self.friendlyStreamErrorMessage(error, locale: settings.locale, receivedContent: !visibleText.isEmpty)
            liveReply.message = nil
            commitReply(failed, sessionId: sessionId)
        }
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
            wantsTitle: wantsTitle,
            latestReminder: latestReminder,
            omitExtendedFor1M: omitExtendedFor1M,
            rejectedFileIds: rejectedHistoryImageIds,
            imageCap: imageCap
        )

        let plan: (preText: String, calls: [ParsedCharacterCall])
        do {
            try await CharacterCreationService.receiveDirectorResponse(pass1Params) { ev in
                guard generationID == generation else { throw CancellationError() }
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
            plan = try CharacterCreationService.completedDirectorPlan(pass1RawText)
        } catch is CancellationError {
            return
        } catch {
            guard generationID == generation, !Task.isCancelled else { return }
            failDirector(error, visibleText: CharacterCreationService.visibleDirectorStreamPrefix(pass1RawText),
                         restoringDraft: pass1RawText.isEmpty && pass1Thinking.isEmpty)
            return
        }

        guard generationID == generation, !Task.isCancelled else { return }
        let (preNarrative, parsedCalls) = plan

        if parsedCalls.isEmpty {
            let cleanDirect = preNarrative
            let fallbackTitle = rawQuestionText.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            let finalTitle = pendingTitle ?? (wantsTitle ? (fallbackTitle.isEmpty ? group.name : String(fallbackTitle.prefix(24))) : nil)
            let doneDraft = makeLiveSnapshot(visibleText: cleanDirect, status: .done)
            liveReply.message = nil
            commitReply(doneDraft, sessionId: sessionId, title: finalTitle)
            if !settings.ttsMuted && activeSessionId == sessionId && !cleanDirect.isEmpty {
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

        let matchedCast = parsedCalls.compactMap { CharacterCreationService.matchCharacterInCast($0.characterName, cast: cast) }
        guard matchedCast.count == parsedCalls.count else {
            failDirector(StudioResponseError.characterUnavailable, visibleText: preNarrative)
            return
        }
        for (seqIdx, call) in parsedCalls.enumerated() {
            guard generationID == generation, !Task.isCancelled else { return }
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
                    promptToCharacter: call.promptToCharacter
                ) { [weak self] partial in
                    Task { @MainActor [weak self] in
                        guard let self, self.generationID == generation else { return }
                        var curList = self.studioStore.invocationsByMessageId[msgIdStr] ?? []
                        guard recPos < curList.count, curList[recPos].status == .streaming else { return }
                        curList[recPos].characterReply = partial
                        self.studioStore.publishInvocations(messageId: msgIdStr, records: curList)
                    }
                }
                guard generationID == generation, !Task.isCancelled else { return }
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
                guard generationID == generation, !Task.isCancelled else { return }
                record.characterReply = "角色调用未完成，请重试"
                record.status = .error
                liveRecords[recPos] = record
                studioStore.publishInvocations(messageId: msgIdStr, records: liveRecords, persist: record)
                failDirector(error, visibleText: preNarrative)
                return
            }
        }

        guard generationID == generation, !Task.isCancelled else { return }

        // Pass 2: Director Final Narrative Synthesis
        let feedbackBlock = completedResponses.map { c, r in
            "<character_response name=\"\(c.name)\">\n\(r)\n</character_response>"
        }.joined(separator: "\n\n")
        var synthesisPrompt = qPass1.content + "\n\n"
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
        var qPass2 = currentQuestion
        qPass2.content = synthesisPrompt

        materializeLiveReply = {
            makeLiveSnapshot(visibleText: opening + CharacterCreationService.visibleDirectorStreamPrefix(pass2Buf))
        }
        let pass2Params = AIClient.StreamParams(
            history: currentHistory,
            compactions: sessionCompactions,
            question: qPass2,
            prefixReply: nil,
            useAccount: useAccount,
            apiProtocol: apiProtocol,
            baseUrl: baseUrl,
            secret: secret,
            model: model,
            customSystemPrompt: directorSysPrompt,
            thinkingEnabled: false,
            searchEnabled: false,
            wantsTitle: wantsTitle && (pendingTitle ?? "").isEmpty,
            latestReminder: latestReminder,
            omitExtendedFor1M: omitExtendedFor1M,
            rejectedFileIds: rejectedHistoryImageIds,
            imageCap: imageCap
        )

        let finalAnswer: String
        do {
            try await CharacterCreationService.receiveDirectorResponse(pass2Params) { ev in
                guard generationID == generation else { throw CancellationError() }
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
            finalAnswer = opening + (try CharacterCreationService.completedNarrative(pass2Buf))
        } catch is CancellationError {
            return
        } catch {
            guard generationID == generation, !Task.isCancelled else { return }
            failDirector(error, visibleText: opening + CharacterCreationService.visibleDirectorStreamPrefix(pass2Buf))
            return
        }

        guard generationID == generation, !Task.isCancelled else { return }
        let fallbackTitle = rawQuestionText.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = pendingTitle ?? (wantsTitle ? (fallbackTitle.isEmpty ? group.name : String(fallbackTitle.prefix(24))) : nil)
        let doneDraft = makeLiveSnapshot(visibleText: finalAnswer, status: .done)
        liveReply.message = nil
        commitReply(doneDraft, sessionId: sessionId, title: finalTitle)
        if !settings.ttsMuted && activeSessionId == sessionId && !finalAnswer.isEmpty {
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
