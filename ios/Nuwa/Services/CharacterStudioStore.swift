/// 模块职责：独立于 `ChatStore` 与 `DraftStore` 的角色创作工坊主状态源（`CharacterStudioStore`），在 `@MainActor` 上维护角色卡、双轨记忆、创作剧组、世界书、会话角色绑定与子角色调用审计记录，并通过专用串行队列 `ioQueue` 驱动 `KnowledgeDatabase` 持久化与头像垃圾回收。
/// 调用链与依赖：由 `ChatStore` 与 `NuwaApp` 持有并注入各工坊与聊天视图，底层读写 `KnowledgeDatabase`、`AvatarFiles`、`StudioPackageCodec` / `StudioImportPlan`，并调用 `CharacterCreationService` 执行手动或自动角色记忆提炼。
/// 核心约束与不变量：所有数据库写入必须经串行 `ioQueue` 决定提交顺序，且仅在落库成功后按同一顺序回切主线程发布 `@Published` 状态，杜绝旧读快照覆盖新编辑；`bindingsAvailable == false`（如首次读取尚未完成或磁盘报错）时，`canResolveRole` 必须阻止已有绑定会话被误降级为普通无角色对话；删除会话时必须立即记入 `removedSessionIds` 墓碑集合以拦截延迟到达的调用日志或记忆写入。

import Foundation
import ImageIO
import SwiftUI
import UIKit

/// Isolated `@MainActor` store for Characters, Dual-Track Memories, Creation Projects, Worldbook,
/// Session Role Bindings, and Character Invocation Records.
/// Kept completely separate from `ChatStore` & `DraftStore` so Studio edits never stall typing or streaming.
@MainActor
final class CharacterStudioStore: ObservableObject {
    @Published var characters: [CharacterCard] = []
    @Published var creationGroups: [CreationGroup] = []
    @Published var worldbookByGroupId: [String: [WorldbookEntry]] = [:]
    @Published private(set) var bindingsBySessionId: [String: SessionCreationBinding] = [:] {
        didSet { bindingsRevision &+= 1 }
    }
    private(set) var bindingsRevision: UInt64 = 0
    @Published var pendingNewSessionBinding: SessionCreationBinding? = nil
    @Published var invocationsByMessageId: [String: [CharacterInvocationRecord]] = [:]
    @Published var extractingMemoryCharacterId: String? = nil
    @Published var studioRevision: UInt64 = 0

    let knowledgeDb: KnowledgeDatabase
    private let ioQueue = DispatchQueue(label: "com.rankchord.nuwa.studio.io", qos: .userInitiated)
    private var lastAutoExtractMsgCount: [String: Int] = [:]
    var onWriteFailure: ((String) -> Void)?
    private var removedSessionIds = Set<String>()
    private typealias BindingSnapshot = (
        characters: [CharacterCard], groups: [CreationGroup], worldbook: [String: [WorldbookEntry]],
        bindings: [String: SessionCreationBinding]
    )
    private var initialLoad: Task<Void, Never>?
    private(set) var bindingsAvailable = false

    /// The serial queue decides commit order. Only publish successful writes, in that order.
    private func submit(
        _ write: @escaping @Sendable (KnowledgeDatabase) throws -> Void,
        onFailure: (@MainActor @Sendable () -> Void)? = nil,
        onCommit: @escaping @MainActor @Sendable () -> Void
    ) {
        guard !NuwaUITestMode.isStressTestEnabled else { onCommit(); return }
        let db = knowledgeDb
        ioQueue.async { [weak self] in
            let result = Result { try write(db) }
            DispatchQueue.main.async { [weak self] in
                switch result {
                case .success: onCommit()
                case .failure(let error):
                    onFailure?()
                    if error is KnowledgeDatabase.ExtractionSourceChanged || error is KnowledgeWriteTransaction.OwnerChanged {
                        self?.onWriteFailure?(error.localizedDescription)
                    } else {
                        self?.onWriteFailure?("创作数据未保存，请检查存储空间后重试")
                    }
                }
            }
        }
    }

    /// 在串行 `ioQueue` 上异步执行泛型数据库事务，并保证按队列完成顺序先在主线程执行状态发布闭包 `publishing` 再恢复调用方协程。
    private func onDatabase<T: Sendable>(
        publishing: (@MainActor @Sendable (T) -> Void)? = nil,
        _ operation: @escaping @Sendable (KnowledgeDatabase) throws -> T
    ) async throws -> T {
        let db = knowledgeDb
        return try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                let result = Result { try operation(db) }
                // Publish in queue order before resuming the caller. Otherwise a subsequent
                // successful edit could be overwritten by a delayed snapshot continuation.
                DispatchQueue.main.async {
                    if case .success(let value) = result { publishing?(value) }
                    continuation.resume(with: result)
                }
            }
        }
    }

    /// 异步通知数据库在安全快照下释放并回收未被任何角色卡或历史调用引用的暂存头像文件名。
    func discardStagedAvatars(_ values: [String?]) {
        let candidates = values.compactMap(AvatarFiles.name)
        guard !candidates.isEmpty, !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        ioQueue.async { db.reclaimAvatars(releasing: candidates) }
    }

    nonisolated static var avatarsDirectory: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Nuwa/character_avatars", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init(knowledgeDb: KnowledgeDatabase = KnowledgeDatabase()) {
        self.knowledgeDb = knowledgeDb
        loadAsync()
    }

    /// 启动时在后台串行队列全量加载角色、剧组、世界书与会话绑定并清理孤儿头像（UI 压测模式下保持纯内存空启动）。
    func loadAsync() {
#if !NUWA_STUDIO_LAB
        if NuwaUITestMode.isStressTestEnabled {
            // Keep clean empty Studio start in stress mode so default 50k session drawer stays above the fold;
            // UI tests can create/verify characters & projects live in-memory without touching disk.
            bindingsAvailable = true
            return
        }
#endif
        initialLoad = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await onDatabase(publishing: { [weak self] (snapshot: BindingSnapshot) in
                    guard let self else { return }
                    self.characters = snapshot.characters
                    self.creationGroups = snapshot.groups
                    self.worldbookByGroupId = snapshot.worldbook
                    // Share the loaded map unless a deletion raced this read.
                    var bindings: [String: SessionCreationBinding] = [:]
                    for (key, value) in snapshot.bindings {
                        let canonicalKey = Self.canonicalUUIDKey(key)
                        var canonicalValue = value
                        canonicalValue.sessionId = canonicalKey
                        bindings[canonicalKey] = canonicalValue
                    }
                    for id in self.removedSessionIds {
                        bindings.removeValue(forKey: Self.canonicalUUIDKey(id))
                    }
                    self.bindingsBySessionId = bindings
                    self.bindingsAvailable = true
                    self.studioRevision &+= 1
                }) { db in
#if NUWA_STUDIO_LAB
                    try db.prepareStudioScaleIfNeeded()
                    let start = ProcessInfo.processInfo.systemUptime
#endif
                    let bindings = try db.loadAllSessionBindings()
                    db.reclaimAvatars()
#if NUWA_STUDIO_LAB
                    StudioScaleFixture.bindingReadMS.withLock {
                        $0 = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    }
#endif
                    return (db.loadAllCharacters(), db.loadAllCreationGroups(),
                            db.loadAllWorldbookEntriesByGroup(), bindings)
                }
            } catch {
                bindingsAvailable = false
                onWriteFailure?("创作数据读取失败，请检查存储空间后重试")
            }
        }
    }

    func waitForInitialLoad() async {
        await initialLoad?.value
    }

    /// 将角色工坊 SQLite WAL 日志以被动检查点模式刷盘（供应用退后台时调用）。
    func flushWal() {
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        ioQueue.async {
            db.checkpointWalPassive()
        }
    }

    // MARK: - Lookups

    func characterById(_ id: String?) -> CharacterCard? {
        guard let id, !id.isEmpty else { return nil }
        return characters.first(where: { $0.id == id })
    }

    func groupById(_ id: String?) -> CreationGroup? {
        guard let id, !id.isEmpty else { return nil }
        return creationGroups.first(where: { $0.id == id })
    }

    /// 合法 UUID 统一成大写 `uuidString`，避免导入的小写键和系统大写键对不上。
    nonisolated static func canonicalUUIDKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: trimmed) else { return trimmed }
        return uuid.uuidString
    }

    func activeBinding(for sessionId: UUID?) -> SessionCreationBinding? {
        if let sessionId {
            return bindingsBySessionId[sessionId.uuidString]
                ?? bindingsBySessionId[sessionId.uuidString.lowercased()]
        }
        return pendingNewSessionBinding
    }

    func isCharacterSession(_ sessionId: UUID?) -> Bool {
        activeBinding(for: sessionId)?.mode == .characterChat
    }

    func cast(for group: CreationGroup) -> [CharacterCard] {
        // An explicitly limited roster with missing cards must not expand to the entire library.
        group.characterIds.isEmpty ? characters : group.characterIds.compactMap { characterById($0) }
    }

    /// 判定给定会话（或待建新会话）关联的角色/剧组实体是否已完整就绪可解析，防止数据库加载失败时将创作会话静默降级为普通白板聊天。
    func canResolveRole(for sessionId: UUID?) -> Bool {
        guard bindingsAvailable else { return sessionId == nil && pendingNewSessionBinding == nil }
        guard let role = activeBinding(for: sessionId) else { return true }
        switch role.mode {
        case .creationSession:
            return groupById(role.groupId) != nil
        case .characterChat:
            return characterById(role.characterId) != nil
                && ((role.groupId ?? "").isEmpty || groupById(role.groupId) != nil)
        }
    }

    /// 在会话摘要目录中查找指定单角色最近更新的独立 1v1 聊天会话 ID（排除挂载在剧组下的会话）。
    func existingCharacterSessionId(for characterId: String, catalog: [SessionSummaryItem]) -> UUID? {
        // Fallback while the drawer index is being rebuilt or when opened
        // directly from the character hub. No second catalog dictionary.
        guard !bindingsBySessionId.isEmpty else { return nil }
        var best: SessionSummaryItem?
        for item in catalog {
            if let best, best.updatedAt >= item.updatedAt { continue }
            guard let binding = bindingsBySessionId[item.id.uuidString]
                    ?? bindingsBySessionId[item.id.uuidString.lowercased()],
                  binding.mode == .characterChat, binding.characterId == characterId,
                  (binding.groupId ?? "").isEmpty else { continue }
            best = item
        }
        return best?.id
    }

    /// A branch inherits its role and visibility, never the source's per-message invocation log.
    /// Do not consume the unrelated new-chat selection when creating a branch.
    func persistBinding(_ sessionId: UUID, from source: SessionCreationBinding) async throws -> SessionCreationBinding {
        var bound = source
        bound.sessionId = sessionId.uuidString
        bound.createdAt = Int64(Date().timeIntervalSince1970 * 1000)
        let snapshot = bound
        if !NuwaUITestMode.isStressTestEnabled {
            try await onDatabase { try $0.saveSessionBinding(snapshot) }
        }
        return bound
    }

    func publishBinding(_ binding: SessionCreationBinding, consumePending: Bool) {
        let key = Self.canonicalUUIDKey(binding.sessionId)
        var canonical = binding
        canonical.sessionId = key
        removedSessionIds.remove(binding.sessionId)
        removedSessionIds.remove(key)
        if key != binding.sessionId {
            bindingsBySessionId.removeValue(forKey: binding.sessionId)
        }
        bindingsBySessionId[key] = canonical
        if consumePending { pendingNewSessionBinding = nil }
        studioRevision &+= 1
    }

    func discardUnusedBinding(_ binding: SessionCreationBinding) {
        let key = Self.canonicalUUIDKey(binding.sessionId)
        submit({ try $0.deleteSessionBindings([key]) }, onCommit: {})
    }

    func setPendingCharacterChat(characterId: String) {
        pendingNewSessionBinding = SessionCreationBinding(
            sessionId: "__new__",
            mode: .characterChat,
            groupId: nil,
            characterId: characterId
        )
        studioRevision &+= 1
    }

    func setPendingCreationSession(groupId: String) {
        pendingNewSessionBinding = SessionCreationBinding(
            sessionId: "__new__",
            mode: .creationSession,
            groupId: groupId,
            characterId: nil
        )
        studioRevision &+= 1
    }

    func clearPendingBinding() {
        if pendingNewSessionBinding != nil {
            pendingNewSessionBinding = nil
            studioRevision &+= 1
        }
    }

    func loadInvocations(for sessionId: UUID) {
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let sid = sessionId.uuidString
        let db = knowledgeDb
        ioQueue.async { [weak self] in
            do {
                let map = try db.loadCharacterCalls(sessionId: sid)
                guard !map.isEmpty else { return }
                Task { @MainActor [weak self] in
                    guard let self, !self.removedSessionIds.contains(sid) else { return }
                    for (msgId, records) in map {
                        let key = Self.canonicalUUIDKey(msgId)
                        if key != msgId { self.invocationsByMessageId.removeValue(forKey: msgId) }
                        self.invocationsByMessageId[key] = records
                    }
                }
            } catch {
                let category = ClientDiagnostics.failure(error)
                Task { @MainActor in
                    AppLogStore.shared.record(.error, source: "studio.invocations", message: category)
                }
            }
        }
    }

    func publishInvocations(messageId: String, records: [CharacterInvocationRecord], persist: CharacterInvocationRecord? = nil) {
        if let sid = persist?.sessionId ?? records.first?.sessionId,
           removedSessionIds.contains(Self.canonicalUUIDKey(sid)) { return }
        let key = Self.canonicalUUIDKey(messageId)
        if key != messageId { invocationsByMessageId.removeValue(forKey: messageId) }
        invocationsByMessageId[key] = records
        if let persist { submit({ try $0.upsertCharacterCall(persist) }, onCommit: {}) }
    }

    /// 将正在流式进行中的该消息下所有子角色调用记录标记为已中止并持久化更新。
    func stopInvocations(for messageId: UUID) {
        let key = messageId.uuidString
        guard var records = invocationsByMessageId[key] else { return }
        for index in records.indices where records[index].status == .streaming {
            records[index].status = .error
            records[index].characterReply = "已停止角色调用"
            publishInvocations(messageId: key, records: records, persist: records[index])
        }
    }

    /// 在内存中立即注销已删除会话的绑定、自动提炼计数与调用记录，并写入 `removedSessionIds` 墓碑阻止在途异步任务复活状态。
    func forgetSessions(_ ids: Set<UUID>) {
        let keys = Set(ids.map(\.uuidString))
        removedSessionIds.formUnion(keys)
        if keys.contains(where: { bindingsBySessionId[$0] != nil }) {
            bindingsBySessionId = bindingsBySessionId.filter { !keys.contains($0.key) }
        }
        lastAutoExtractMsgCount = lastAutoExtractMsgCount.filter { !keys.contains($0.key) }
        invocationsByMessageId = invocationsByMessageId.filter { _, list in
            !list.contains { keys.contains(Self.canonicalUUIDKey($0.sessionId)) }
        }
        studioRevision &+= 1
    }

    /// Ordered after queued invocation writes, including writes pending when a session was deleted.
    func removePersistedSessions(_ ids: Set<UUID>, clearAll: Bool = false) async throws {
        guard !NuwaUITestMode.isStressTestEnabled, clearAll || !ids.isEmpty else { return }
        let keys = Set(ids.map(\.uuidString))
        if clearAll {
            removedSessionIds.formUnion(bindingsBySessionId.keys)
            bindingsBySessionId.removeAll()
            invocationsByMessageId.removeAll()
            lastAutoExtractMsgCount.removeAll()
            studioRevision &+= 1
        }
        try await onDatabase { try $0.deleteSessionBindings(keys, clearAll: clearAll) }
    }

    func allowImportedSessions(_ ids: Set<UUID>) {
        removedSessionIds.subtract(ids.map(\.uuidString))
    }

    // MARK: - Character CRUD

    /// 保存新建或编辑后的角色卡（编辑既有角色时保持数据库内独立演进的记忆不被旧表单快照覆盖），并可选导入角色卡内嵌世界书至目标或新建剧组。
    func saveCharacter(
        _ card: CharacterCard,
        attachToGroupId: String? = nil,
        embeddedWorldbook: [WorldbookEntry] = [],
        embeddedWorldbookName: String = "",
        onToast: ((String) -> Void)? = nil
    ) async throws {
        await waitForInitialLoad()
        var updated = card
        if let leaf = AvatarFiles.name(card.avatarUri) { updated.avatarUri = leaf }
        updated.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        // Existing memories are edited independently. Their pending database writes
        // may already be ahead of the form snapshot captured on the main actor.
        if let existing = characterById(card.id) {
            updated.memories = NuwaUITestMode.isStressTestEnabled ? existing.memories : []
        }

        if let groupId = attachToGroupId, !creationGroups.contains(where: { $0.id == groupId }) {
            throw StudioImportError.missingTarget
        }

        var newLoreGroup: CreationGroup?
        var loreToSave: [WorldbookEntry] = []
        if !embeddedWorldbook.isEmpty {
            let targetGid: String
            if let gid = attachToGroupId, creationGroups.contains(where: { $0.id == gid }) {
                targetGid = gid
            } else {
                let gid = UUID().uuidString
                let gName = embeddedWorldbookName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "\(updated.name) · 角色世界书"
                    : embeddedWorldbookName
                let grp = CreationGroup(
                    id: gid,
                    name: gName,
                    description: "从角色卡「\(updated.name)」自动导入的世界书",
                    characterIds: [updated.id],
                    createdAt: updated.updatedAt,
                    updatedAt: updated.updatedAt
                )
                newLoreGroup = grp
                targetGid = gid
            }
            loreToSave = embeddedWorldbook.map { entry in
                var e = entry
                e.groupId = targetGid
                return e
            }
        }

        _ = try await writeStudioPayload(StudioPackagePayload(
            groups: [newLoreGroup].compactMap { $0 },
            characters: [updated],
            worldbook: loreToSave
        ), target: attachToGroupId, editing: true)
        if !loreToSave.isEmpty {
            onToast?("已保存角色「\(updated.name)」并导入 \(loreToSave.count) 条内嵌世界书")
        } else {
            onToast?("已保存角色「\(updated.name)」")
        }
    }

    /// 删除指定角色卡、从所有剧组演员表与会话绑定中解绑，并通过回调通知 `ChatStore` 级联清理绑定的 1v1 角色会话。
    func deleteCharacter(_ characterId: String, onDeleteBoundSession: ((UUID) -> Void)? = nil) {
        let boundSessionIds = bindingsBySessionId.values
            .filter { $0.mode == .characterChat && $0.characterId == characterId }
            .compactMap { UUID(uuidString: $0.sessionId) }

        submit({ try $0.deleteCharacter(characterId: characterId) }) { [self] in
            characters.removeAll { $0.id == characterId }
            for i in creationGroups.indices { creationGroups[i].characterIds.removeAll { $0 == characterId } }
            bindingsBySessionId = bindingsBySessionId.filter { $0.value.characterId != characterId }
            if pendingNewSessionBinding?.characterId == characterId { pendingNewSessionBinding = nil }
            studioRevision &+= 1
            for sid in boundSessionIds { onDeleteBoundSession?(sid) }
        }
    }

    // MARK: - Memory CRUD & Auto-Extraction

    func saveCharacterMemory(
        _ memory: CharacterMemoryEntry, onFailure: (@MainActor @Sendable () -> Void)? = nil,
        onCommit: (() -> Void)? = nil
    ) {
        saveMemories([memory], onFailure: onFailure, onCommit: onCommit)
    }

    private func saveMemories(
        _ items: [CharacterMemoryEntry],
        source: KnowledgeDatabase.ExtractionSource? = nil,
        onFailure: (@MainActor @Sendable () -> Void)? = nil,
        onCommit: (() -> Void)? = nil
    ) {
        let entries = items.map { memory -> CharacterMemoryEntry in
            var entry = memory
            entry.content = entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.slotKey = CharacterCreationService.normalizeSlotKey(entry.slotKey)
            if !entry.slotKey.isEmpty { entry.isPinned = false }
            entry.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
            return entry
        }
        submit({ try $0.upsertCharacterMemories(entries, source: source) }, onFailure: onFailure) { [self] in
            for entry in entries { applyMemory(entry) }
            studioRevision &+= 1
            onCommit?()
        }
    }

    private func applyMemory(_ memory: CharacterMemoryEntry) {
        var entry = memory
        if let cIdx = characters.firstIndex(where: { $0.id == entry.characterId }) {
            var mems = characters[cIdx].memories
            if !entry.slotKey.isEmpty,
               let slotIdx = mems.firstIndex(where: { CharacterCreationService.slotsMatch($0.slotKey, entry.slotKey) }) {
                entry.id = mems[slotIdx].id
                mems[slotIdx] = entry
            } else if let mIdx = mems.firstIndex(where: { $0.id == entry.id }) {
                mems[mIdx] = entry
            } else {
                mems.insert(entry, at: 0)
            }
            characters[cIdx].memories = mems.sorted {
                if $0.isPinned != $1.isPinned { return $0.isPinned && !$1.isPinned }
                return $0.updatedAt > $1.updatedAt
            }
        }
    }

    func deleteCharacterMemory(
        characterId: String, memoryId: String, onFailure: (@MainActor @Sendable () -> Void)? = nil,
        onCommit: (() -> Void)? = nil
    ) {
        submit({ try $0.deleteCharacterMemory(characterId: characterId, memoryId: memoryId) }, onFailure: onFailure) { [self] in
            if let cIdx = characters.firstIndex(where: { $0.id == characterId }) {
                characters[cIdx].memories.removeAll { $0.id == memoryId }
            }
            studioRevision &+= 1
            onCommit?()
        }
    }

    private var manualMemoryTask: Task<Void, Never>?
    private var automaticMemoryTasks: [String: Task<Void, Never>] = [:]
    private var memoryGeneration = UUID()

    func cancelAutomaticMemoryExtraction(for session: UUID) {
        automaticMemoryTasks.removeValue(forKey: session.uuidString)?.cancel()
    }

    func cancelAutomaticMemoryExtraction() {
        for task in automaticMemoryTasks.values { task.cancel() }
        automaticMemoryTasks.removeAll()
        lastAutoExtractMsgCount.removeAll()
    }

    func cancelMemoryExtraction() {
        memoryGeneration = UUID()
        manualMemoryTask?.cancel()
        manualMemoryTask = nil
        extractingMemoryCharacterId = nil
        cancelAutomaticMemoryExtraction()
    }

    /// 手动触发单角色对话记忆提炼任务，并在模型返回后二次校验会话未删、绑定与角色卡版本未变再提交入库。
    func extractCharacterMemories(
        characterId: String,
        transcript: String,
        sourceSessionId: String?,
        settings: SettingsStore,
        onToast: @escaping (String) -> Void
    ) {
        guard extractingMemoryCharacterId == nil,
              let card = characterById(characterId),
              let sourceSessionId, bindingsAvailable, !removedSessionIds.contains(sourceSessionId)
        else { return }
        let binding = bindingsBySessionId[sourceSessionId]
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onToast("当前会话暂无可提炼的对话内容")
            return
        }
        extractingMemoryCharacterId = characterId
        let llmConfig = CharacterLLMConfig.from(settings)
        let generation = memoryGeneration
        let provider = settings.providerGeneration
        manualMemoryTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try Task.checkCancellation()
                let mutations = try await CharacterCreationService.extractNewCharacterMemories(
                    config: llmConfig,
                    character: card,
                    dialogueTranscript: trimmed,
                    sourceSessionId: sourceSessionId
                )
                await MainActor.run { [weak self] in
                    guard let self, self.memoryGeneration == generation else { return }
                    self.extractingMemoryCharacterId = nil
                    self.manualMemoryTask = nil
                    guard provider == settings.providerGeneration, !Task.isCancelled else { return }
                    if mutations.isEmpty {
                        onToast("近期对话暂无需要新增或变更的关键记忆")
                    } else {
                        guard !self.removedSessionIds.contains(sourceSessionId),
                              self.bindingsBySessionId[sourceSessionId] == binding, self.characterById(card.id) == card else {
                            onToast(KnowledgeDatabase.ExtractionSourceChanged().localizedDescription)
                            return
                        }
                        self.saveMemories(mutations, source: .init(card: card, binding: binding)) {
                            onToast("已为「\(card.name)」沉淀/更新 \(mutations.count) 条记忆")
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.memoryGeneration == generation else { return }
                    self.extractingMemoryCharacterId = nil
                    self.manualMemoryTask = nil
                    guard provider == settings.providerGeneration, !Task.isCancelled else { return }
                    onToast("记忆提炼失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// 在 1v1 角色对话满足轮数推进条件（常规满 8 条且新增 >= 10 条已结算消息，或退后台/切会话 `force` 时满 4 条且有新增）且用户允许自动记忆时，在后台静默提炼最近 14 条互动记忆。
    func maybeAutoExtractCharacterMemories(
        sessionId: UUID,
        messages: [ChatMessage],
        settings: SettingsStore,
        force: Bool,
        onToast: @escaping (String) -> Void
    ) {
        guard !NuwaUITestMode.isStressTestEnabled, settings.mayExtractMemoryAutomatically else { return }
        let sid = sessionId.uuidString
        guard let binding = bindingsBySessionId[sid],
              binding.mode == .characterChat,
              let charId = binding.characterId,
              let card = characterById(charId),
              extractingMemoryCharacterId == nil
        else { return }

        let settled = CharacterCreationService.memoryMessages(messages)
        let prevCount = lastAutoExtractMsgCount[sid] ?? 0
        let shouldRun = force
            ? (settled.count >= 4 && settled.count > prevCount)
            : (settled.count >= 8 && (settled.count - prevCount) >= 10)
        guard shouldRun else { return }
        lastAutoExtractMsgCount[sid] = settled.count

        let transcript = settled.suffix(14).map { m in
            let speaker = m.role == .user ? "【用户】" : "【\(card.name)】"
            return "\(speaker)\n\(m.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines))"
        }.joined(separator: "\n\n")

        let llmConfig = CharacterLLMConfig.from(settings)
        let provider = settings.providerGeneration
        automaticMemoryTasks[sid]?.cancel()
        automaticMemoryTasks[sid] = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled { self?.automaticMemoryTasks[sid] = nil }
            }
            guard !Task.isCancelled, provider == settings.providerGeneration, settings.mayExtractMemoryAutomatically,
                  let mutations = try? await CharacterCreationService.extractNewCharacterMemories(
                    config: llmConfig, character: card, dialogueTranscript: transcript, sourceSessionId: sid
                  ), !mutations.isEmpty, !Task.isCancelled, let self,
                  provider == settings.providerGeneration, settings.mayExtractMemoryAutomatically,
                  self.bindingsBySessionId[sid] == binding, self.characterById(card.id) == card else { return }
            self.saveMemories(mutations, source: .init(card: card, binding: binding)) {
                onToast("已自动为「\(card.name)」沉淀/更新 \(mutations.count) 条记忆")
            }
        }
    }

    // MARK: - Creation Groups & Worldbook CRUD

    func saveCreationGroup(
        _ group: CreationGroup, onToast: ((String) -> Void)? = nil,
        onFailure: (@MainActor @Sendable () -> Void)? = nil, onCommit: (() -> Void)? = nil
    ) {
        var updated = group
        updated.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        let snapshot = updated
        submit({ try $0.upsertCreationGroup(snapshot) }, onFailure: onFailure) { [self] in
            if let idx = creationGroups.firstIndex(where: { $0.id == snapshot.id }) {
                creationGroups[idx] = snapshot
            } else {
                creationGroups.insert(snapshot, at: 0)
            }
            studioRevision &+= 1
            onToast?("已保存项目「\(snapshot.name)」")
            onCommit?()
        }
    }

    func deleteCreationGroup(_ groupId: String, onCommit: (() -> Void)? = nil) {
        submit({ try $0.deleteCreationGroup(groupId: groupId) }) { [self] in
            creationGroups.removeAll { $0.id == groupId }
            worldbookByGroupId.removeValue(forKey: groupId)
            bindingsBySessionId = bindingsBySessionId.filter { $0.value.groupId != groupId }
            if pendingNewSessionBinding?.groupId == groupId { pendingNewSessionBinding = nil }
            studioRevision &+= 1
            onCommit?()
        }
    }

    func saveWorldbookEntry(
        _ entry: WorldbookEntry, onFailure: (@MainActor @Sendable () -> Void)? = nil,
        onCommit: (() -> Void)? = nil
    ) {
        var updated = entry
        updated.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        let snapshot = updated
        submit({ try $0.upsertWorldbookEntry(snapshot) }, onFailure: onFailure) { [self] in
            var list = worldbookByGroupId[snapshot.groupId] ?? []
            list.removeAll { $0.id == snapshot.id }
            list.append(snapshot)
            worldbookByGroupId[snapshot.groupId] = list.sorted {
                if $0.priority != $1.priority { return $0.priority > $1.priority }
                return $0.updatedAt > $1.updatedAt
            }
            studioRevision &+= 1
            onCommit?()
        }
    }

    func deleteWorldbookEntry(groupId: String, entryId: String) {
        submit({ try $0.deleteWorldbookEntry(groupId: groupId, entryId: entryId) }) { [self] in
            worldbookByGroupId[groupId]?.removeAll { $0.id == entryId }
            studioRevision &+= 1
        }
    }

    /// 在串行队列中预览给定查询词对特定剧组与角色视角触发的本地世界书与记忆检索结果（供工坊检索调试面板使用）。
    func previewLocalKnowledge(groupId: String?, queryText: String, forCharacterId: String?) async -> KnowledgeRetrievalResult {
        let entries = groupId.flatMap { worldbookByGroupId[$0] } ?? []
        let character = characterById(forCharacterId)
        let db = knowledgeDb
        return await withCheckedContinuation { cont in
            ioQueue.async {
                let res = db.retrieveKnowledge(
                    queryText: queryText,
                    recentContextText: "",
                    groupEntries: entries,
                    forCharacter: character
                )
                cont.resume(returning: res)
            }
        }
    }

    // MARK: - Avatars

    /// 用 ImageIO 缩略图把立绘最长边降到 512px，再重编码为 0.84 质量 JPEG。不先整图解码。
    nonisolated static func saveAvatarImageData(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: false,
                      kCGImageSourceThumbnailMaxPixelSize: 512
                  ] as CFDictionary)
            else { return nil }
            guard let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.84) else { return nil }
            return try? AvatarFiles(directory: avatarsDirectory).stageJPEG(jpeg)
        }
    }

    // MARK: - Studio Package / Full Backup Export & Import

    func importStudioPackageJson(_ rawJson: String, targetGroupId: String? = nil) async throws -> StudioPackagePayload? {
        guard let payload = StudioPackageCodec.importProjectOrWorldbookJson(rawJson, targetGroupId: targetGroupId) else {
            return nil
        }
        return try await applyImportedStudioPayload(payload, overrideGroupId: targetGroupId)
    }

    @discardableResult
    func applyImportedStudioPayload(_ payload: StudioPackagePayload, overrideGroupId: String? = nil) async throws -> StudioPackagePayload {
        try await writeStudioPayload(payload, target: overrideGroupId, editing: false)
    }

    private func writeStudioPayload(_ payload: StudioPackagePayload, target: String?, editing: Bool) async throws -> StudioPackagePayload {
        await waitForInitialLoad()
        if !NuwaUITestMode.isStressTestEnabled {
            let result: StudioWriteResult = try await onDatabase(publishing: { [weak self] (result: StudioWriteResult) in
                guard let self else { return }
                self.characters = result.snapshot.characters
                self.creationGroups = result.snapshot.groups
                self.worldbookByGroupId = Dictionary(grouping: result.snapshot.worldbook, by: \.groupId)
                self.studioRevision &+= 1
            }) { db in
                if editing { return try db.saveCharacterEdit(payload, target: target) }
                return try db.importStudioPackage(payload, overrideGroupId: target)
            }
            return result.resolved
        }
        let local = StudioPackagePayload(groups: creationGroups, characters: characters,
                                         worldbook: worldbookByGroupId.values.flatMap { $0 })
        let resolved: StudioPackagePayload
        let changes: StudioPackagePayload
        if editing {
            changes = try StudioImportPlan.localEdit(payload, target: target, local: local)
            resolved = changes
        } else {
            let plan = try StudioImportPlan(payload, target: target, local: local)
            changes = plan.changes
            resolved = plan.resolved
        }
        for card in changes.characters {
            if let idx = characters.firstIndex(where: { $0.id == card.id }) { characters[idx] = card }
            else { characters.insert(card, at: 0) }
        }
        for group in changes.groups {
            if let idx = creationGroups.firstIndex(where: { $0.id == group.id }) { creationGroups[idx] = group }
            else { creationGroups.insert(group, at: 0) }
        }
        for entry in changes.worldbook { worldbookByGroupId[entry.groupId, default: []].append(entry) }
        studioRevision &+= 1
        return resolved
    }

    /// 导出整个角色工坊（全部剧组、角色卡与世界书）为带时间戳的临时原子 JSON 备份文件 URL。
    func exportFullStudioBackupURL() throws -> URL {
        let json = StudioPackageCodec.exportAllStudioDataJson(
            groups: creationGroups,
            characters: characters,
            worldbookByGroupId: worldbookByGroupId
        )
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let fileName = "nuwa-studio-backup-\(formatter.string(from: Date())).json"
        return try writeAtomicTempJson(json, fileName: fileName)
    }

    /// 导出指定单个创作剧组（含其关联登场角色卡与专属世界书）为临时原子 JSON 项目包 URL。
    func exportProjectPackageURL(groupId: String) throws -> URL {
        guard let group = groupById(groupId) else {
            throw NSError(domain: "NuwaStudio", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到对应创作项目"])
        }
        let cast = group.characterIds.compactMap { characterById($0) }
        let lore = worldbookByGroupId[groupId] ?? []
        let json = StudioPackageCodec.exportProjectPackageJson(group: group, characters: cast, worldbook: lore)
        let safeName = group.name.replacingOccurrences(of: #"[/\\:*?"<>|]"#, with: "_", options: .regularExpression)
        return try writeAtomicTempJson(json, fileName: "nuwa-project-\(safeName).json")
    }

    private func writeAtomicTempJson(_ json: String, fileName: String) throws -> URL {
        guard let data = json.data(using: .utf8) else {
            throw NSError(domain: "NuwaStudio", code: 500, userInfo: [NSLocalizedDescriptionKey: "JSON 编码失败"])
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nuwa-studio-exports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(fileName)
        let tmp = dir.appendingPathComponent(".\(fileName).tmp-\(UUID().uuidString)")
        try data.write(to: tmp, options: [.atomic])
        if let fh = try? FileHandle(forUpdating: tmp) {
            try? fh.synchronize()
            try? fh.close()
        }
        if FileManager.default.fileExists(atPath: target.path) {
            try? FileManager.default.removeItem(at: target)
        }
        try FileManager.default.moveItem(at: tmp, to: target)
        return target
    }
}
