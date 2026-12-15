import Foundation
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
    @Published var bindingsBySessionId: [String: SessionCreationBinding] = [:]
    @Published var pendingNewSessionBinding: SessionCreationBinding? = nil
    @Published var invocationsByMessageId: [String: [CharacterInvocationRecord]] = [:]
    @Published var extractingMemoryCharacterId: String? = nil
    @Published var studioRevision: UInt64 = 0

    let knowledgeDb: KnowledgeDatabase
    private let ioQueue = DispatchQueue(label: "com.rankchord.nuwa.studio.io", qos: .userInitiated)
    private var lastAutoExtractMsgCount: [String: Int] = [:]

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

    func loadAsync() {
        if NuwaUITestMode.isStressTestEnabled {
            // Keep clean empty Studio start in stress mode so default 50k session drawer stays above the fold;
            // UI tests can create/verify characters & projects live in-memory without touching disk.
            return
        }
        let db = knowledgeDb
        ioQueue.async { [weak self] in
            let chars = db.loadAllCharacters()
            let groups = db.loadAllCreationGroups()
            let loreMap = db.loadAllWorldbookEntriesByGroup()
            let bindings = db.loadAllSessionBindings()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.characters = chars
                self.creationGroups = groups
                self.worldbookByGroupId = loreMap
                self.bindingsBySessionId = bindings
                self.studioRevision &+= 1
            }
        }
    }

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

    func activeBinding(for sessionId: UUID?) -> SessionCreationBinding? {
        if let sessionId {
            return bindingsBySessionId[sessionId.uuidString]
        }
        return pendingNewSessionBinding
    }

    func isCharacterSession(_ sessionId: UUID?) -> Bool {
        activeBinding(for: sessionId)?.mode == .characterChat
    }

    func existingCharacterSessionId(for characterId: String, catalog: [SessionSummaryItem]) -> UUID? {
        let validById = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id.uuidString, $0) })
        let candidates = bindingsBySessionId.values.filter {
            $0.mode == .characterChat && $0.characterId == characterId && ($0.groupId ?? "").isEmpty && validById[$0.sessionId] != nil
        }
        let best = candidates.max { a, b in
            let ta = validById[a.sessionId]?.updatedAt.timeIntervalSince1970 ?? Double(a.createdAt) / 1000.0
            let tb = validById[b.sessionId]?.updatedAt.timeIntervalSince1970 ?? Double(b.createdAt) / 1000.0
            return ta < tb
        }
        return best.flatMap { UUID(uuidString: $0.sessionId) }
    }

    func bindNewSession(_ sessionId: UUID, from pending: SessionCreationBinding) {
        var bound = pending
        bound.sessionId = sessionId.uuidString
        bound.createdAt = Int64(Date().timeIntervalSince1970 * 1000)
        bindingsBySessionId[bound.sessionId] = bound
        pendingNewSessionBinding = nil
        studioRevision &+= 1
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        ioQueue.async { db.saveSessionBinding(bound) }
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
            let map = db.loadCharacterCalls(sessionId: sid)
            guard !map.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for (msgId, records) in map {
                    self.invocationsByMessageId[msgId] = records
                }
            }
        }
    }

    func publishInvocations(messageId: String, records: [CharacterInvocationRecord], persist: CharacterInvocationRecord? = nil) {
        invocationsByMessageId[messageId] = records
        if let persist, !NuwaUITestMode.isStressTestEnabled {
            let db = knowledgeDb
            ioQueue.async { db.upsertCharacterCall(persist) }
        }
    }

    func handleSessionDeleted(_ sessionId: UUID) {
        let sid = sessionId.uuidString
        bindingsBySessionId.removeValue(forKey: sid)
        lastAutoExtractMsgCount.removeValue(forKey: sid)
        invocationsByMessageId = invocationsByMessageId.filter { _, list in
            list.first?.sessionId != sid
        }
        studioRevision &+= 1
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        ioQueue.async { db.deleteSessionBinding(sessionId: sid) }
    }

    // MARK: - Character CRUD

    func saveCharacter(
        _ card: CharacterCard,
        attachToGroupId: String? = nil,
        embeddedWorldbook: [WorldbookEntry] = [],
        embeddedWorldbookName: String = "",
        onToast: ((String) -> Void)? = nil
    ) {
        var updated = card
        updated.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)

        if let idx = characters.firstIndex(where: { $0.id == updated.id }) {
            characters[idx] = updated
        } else {
            characters.insert(updated, at: 0)
        }

        var groupToSave: CreationGroup?
        if let gid = attachToGroupId, let gIdx = creationGroups.firstIndex(where: { $0.id == gid }) {
            var g = creationGroups[gIdx]
            if !g.characterIds.contains(updated.id) {
                g.characterIds.append(updated.id)
                g.updatedAt = updated.updatedAt
                creationGroups[gIdx] = g
                groupToSave = g
            }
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
                creationGroups.insert(grp, at: 0)
                newLoreGroup = grp
                targetGid = gid
            }
            loreToSave = embeddedWorldbook.map { entry in
                var e = entry
                e.groupId = targetGid
                return e
            }
            worldbookByGroupId[targetGid, default: []].append(contentsOf: loreToSave)
        }

        studioRevision &+= 1
        let hasNewMemories = !updated.memories.isEmpty
        if !NuwaUITestMode.isStressTestEnabled {
            let db = knowledgeDb
            let cardSnap = updated
            let gSnap = groupToSave
            let nlGroup = newLoreGroup
            let lSnap = loreToSave
            ioQueue.async {
                db.upsertCharacter(cardSnap, syncMemories: hasNewMemories)
                if let gSnap { db.upsertCreationGroup(gSnap) }
                if let nlGroup { db.upsertCreationGroup(nlGroup) }
                for e in lSnap { db.upsertWorldbookEntry(e) }
            }
        }
        if !loreToSave.isEmpty {
            onToast?("已保存角色「\(updated.name)」并导入 \(loreToSave.count) 条内嵌世界书")
        } else {
            onToast?("已保存角色「\(updated.name)」")
        }
    }

    func deleteCharacter(_ characterId: String, onDeleteBoundSession: ((UUID) -> Void)? = nil) {
        let boundSessionIds = bindingsBySessionId.values
            .filter { $0.mode == .characterChat && $0.characterId == characterId }
            .compactMap { UUID(uuidString: $0.sessionId) }

        characters.removeAll { $0.id == characterId }
        for i in creationGroups.indices {
            creationGroups[i].characterIds.removeAll { $0 == characterId }
        }
        bindingsBySessionId = bindingsBySessionId.filter { $0.value.characterId != characterId }
        if pendingNewSessionBinding?.characterId == characterId {
            pendingNewSessionBinding = nil
        }
        studioRevision &+= 1

        if !NuwaUITestMode.isStressTestEnabled {
            let db = knowledgeDb
            ioQueue.async { db.deleteCharacter(characterId: characterId) }
        }
        for sid in boundSessionIds {
            onDeleteBoundSession?(sid)
        }
    }

    // MARK: - Memory CRUD & Auto-Extraction

    func saveCharacterMemory(_ memory: CharacterMemoryEntry) {
        var entry = memory
        entry.slotKey = CharacterCreationService.normalizeSlotKey(entry.slotKey)
        if !entry.slotKey.isEmpty { entry.isPinned = false }
        entry.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)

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
        studioRevision &+= 1
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        let snap = entry
        ioQueue.async { db.upsertCharacterMemory(snap) }
    }

    func deleteCharacterMemory(characterId: String, memoryId: String) {
        if let cIdx = characters.firstIndex(where: { $0.id == characterId }) {
            characters[cIdx].memories.removeAll { $0.id == memoryId }
        }
        studioRevision &+= 1
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        ioQueue.async { db.deleteCharacterMemory(memoryId: memoryId) }
    }

    func extractCharacterMemories(
        characterId: String,
        transcript: String,
        sourceSessionId: String?,
        settings: SettingsStore,
        onToast: @escaping (String) -> Void
    ) {
        guard extractingMemoryCharacterId == nil,
              let card = characterById(characterId)
        else { return }
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onToast("当前会话暂无可提炼的对话内容")
            return
        }
        extractingMemoryCharacterId = characterId
        let llmConfig = CharacterLLMConfig.from(settings)
        Task.detached(priority: .utility) { [weak self] in
            do {
                let mutations = try await CharacterCreationService.extractNewCharacterMemories(
                    config: llmConfig,
                    character: card,
                    dialogueTranscript: trimmed,
                    sourceSessionId: sourceSessionId
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.extractingMemoryCharacterId = nil
                    if mutations.isEmpty {
                        onToast("近期对话暂无需要新增或变更的关键记忆")
                    } else {
                        for m in mutations { self.saveCharacterMemory(m) }
                        onToast("已为「\(card.name)」沉淀/更新 \(mutations.count) 条记忆")
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.extractingMemoryCharacterId = nil
                    onToast("记忆提炼失败：\(error.localizedDescription)")
                }
            }
        }
    }

    func maybeAutoExtractCharacterMemories(
        sessionId: UUID,
        messages: [ChatMessage],
        settings: SettingsStore,
        force: Bool,
        onToast: @escaping (String) -> Void
    ) {
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let sid = sessionId.uuidString
        guard let binding = bindingsBySessionId[sid],
              binding.mode == .characterChat,
              let charId = binding.characterId,
              let card = characterById(charId),
              extractingMemoryCharacterId == nil
        else { return }

        let settled = messages.filter { $0.status == .done && !$0.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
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
        Task.detached(priority: .background) { [weak self] in
            guard let mutations = try? await CharacterCreationService.extractNewCharacterMemories(
                config: llmConfig,
                character: card,
                dialogueTranscript: transcript,
                sourceSessionId: sid
            ), !mutations.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                for m in mutations { self.saveCharacterMemory(m) }
                onToast("已自动为「\(card.name)」沉淀/更新 \(mutations.count) 条记忆")
            }
        }
    }

    // MARK: - Creation Groups & Worldbook CRUD

    func saveCreationGroup(_ group: CreationGroup, onToast: ((String) -> Void)? = nil) {
        var updated = group
        updated.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        if let idx = creationGroups.firstIndex(where: { $0.id == updated.id }) {
            creationGroups[idx] = updated
        } else {
            creationGroups.insert(updated, at: 0)
        }
        studioRevision &+= 1
        if !NuwaUITestMode.isStressTestEnabled {
            let db = knowledgeDb
            let snap = updated
            ioQueue.async { db.upsertCreationGroup(snap) }
        }
        onToast?("已保存项目「\(updated.name)」")
    }

    func deleteCreationGroup(_ groupId: String) {
        creationGroups.removeAll { $0.id == groupId }
        worldbookByGroupId.removeValue(forKey: groupId)
        bindingsBySessionId = bindingsBySessionId.filter { $0.value.groupId != groupId }
        if pendingNewSessionBinding?.groupId == groupId {
            pendingNewSessionBinding = nil
        }
        studioRevision &+= 1
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        ioQueue.async { db.deleteCreationGroup(groupId: groupId) }
    }

    func saveWorldbookEntry(_ entry: WorldbookEntry) {
        var updated = entry
        updated.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        var list = worldbookByGroupId[updated.groupId] ?? []
        if let idx = list.firstIndex(where: { $0.id == updated.id }) {
            list[idx] = updated
        } else {
            list.insert(updated, at: 0)
        }
        worldbookByGroupId[updated.groupId] = list.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.updatedAt > $1.updatedAt
        }
        studioRevision &+= 1
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        let snap = updated
        ioQueue.async { db.upsertWorldbookEntry(snap) }
    }

    func deleteWorldbookEntry(groupId: String, entryId: String) {
        worldbookByGroupId[groupId]?.removeAll { $0.id == entryId }
        studioRevision &+= 1
        guard !NuwaUITestMode.isStressTestEnabled else { return }
        let db = knowledgeDb
        ioQueue.async { db.deleteWorldbookEntry(entryId: entryId) }
    }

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

    // MARK: - Avatars & Two-Tier Character Card Import

    nonisolated static func saveAvatarImageData(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let targetName = "avatar_\(UUID().uuidString).jpg"
        let targetURL = avatarsDirectory.appendingPathComponent(targetName)
        if let img = UIImage(data: data) {
            let maxSide: CGFloat = 512
            let scale = min(1.0, maxSide / max(img.size.width, img.size.height))
            let targetSize = CGSize(width: max(1, img.size.width * scale), height: max(1, img.size.height * scale))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                img.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            if let jpeg = rendered.jpegData(compressionQuality: 0.84) {
                try? jpeg.write(to: targetURL, options: [.atomic])
                return targetURL.path
            }
        }
        try? data.write(to: targetURL, options: [.atomic])
        return targetURL.path
    }

    func importCharacterCard(
        from url: URL,
        settings: SettingsStore,
        onProgress: @escaping @MainActor (String) -> Void,
        onComplete: @escaping @MainActor (CharacterCardImportOutcome) -> Void
    ) {
        let llmConfig = CharacterLLMConfig.from(settings)
        Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]), !data.isEmpty else {
                await MainActor.run { onComplete(.failure("无法读取所选文件，请重试")) }
                return
            }

            // Tier 1A: Lossless PNG V1/V2/V3 metadata chunk scan (O(1) extra RAM)
            if CharacterCardImageCodec.isPngBytes(data) {
                await MainActor.run { onProgress("正在检测 PNG 角色卡无损元数据…") }
                if let draft = CharacterCardImageCodec.parsePngCardBytes(data) {
                    let avatarPath = Self.saveAvatarImageData(data)
                    await MainActor.run { onComplete(.success(draft: draft, savedAvatarPath: avatarPath, candidateAvatarPath: nil)) }
                    return
                }
            }

            // Tier 1B: `.charx` (ZIP V3) card archive
            if CharacterCardImageCodec.isZipBytes(data) {
                await MainActor.run { onProgress("正在解析 CHARX 角色卡包…") }
                if let draft = CharacterCardImageCodec.parseCharxBytes(data) {
                    let avatarPath = draft.avatarImageBytes.flatMap { Self.saveAvatarImageData($0) }
                    await MainActor.run { onComplete(.success(draft: draft, savedAvatarPath: avatarPath, candidateAvatarPath: nil)) }
                    return
                }
            }

            // Tier 1C: Plain JSON character card
            if let rawStr = String(data: data, encoding: .utf8),
               let draft = CharacterCardImageCodec.parseCharacterCardJson(rawStr) {
                await MainActor.run { onComplete(.success(draft: draft, savedAvatarPath: nil, candidateAvatarPath: nil)) }
                return
            }

            // Tier 2: AI Vision fallback for plain text screenshots / metadata-stripped JPG/PNG/WebP
            let ext = url.pathExtension.lowercased()
            let looksLikeImage = ["png", "jpg", "jpeg", "webp", "heic"].contains(ext) || UIImage(data: data) != nil
            guard looksLikeImage else {
                await MainActor.run { onComplete(.failure("未识别到有效的 PNG / CHARX / JSON 角色卡或图片内容")) }
                return
            }

            guard llmConfig.hasActiveCredential else {
                await MainActor.run { onComplete(.failure("该图片不含内嵌角色卡数据；如需 AI 识图提取人设文字，请先在设置中登录账号或配置 API Key")) }
                return
            }

            await MainActor.run { onProgress("未检测到内嵌卡片，正在使用 AI 识图整理角色设定…") }
            do {
                let (savedAtt, _) = try AttachmentStore.saveLocally(data: data, originalName: url.lastPathComponent, isImage: true)
                let candidateAvatar = Self.saveAvatarImageData(data)
                if let draft = try await CharacterCreationService.extractCharacterCardFromImage(
                    config: llmConfig,
                    imageAttachment: savedAtt
                ) {
                    await MainActor.run { onComplete(.success(draft: draft, savedAvatarPath: nil, candidateAvatarPath: candidateAvatar)) }
                } else {
                    await MainActor.run { onComplete(.failure("未从图片中识别出有效的角色人设文字，请换一张清晰截图重试")) }
                }
            } catch {
                await MainActor.run { onComplete(.failure("AI 识图失败：\(error.localizedDescription)")) }
            }
        }
    }

    // MARK: - Studio Package / Full Backup Export & Import

    func importStudioPackageJson(_ rawJson: String, targetGroupId: String? = nil) -> StudioPackagePayload? {
        guard let payload = StudioPackageCodec.importProjectOrWorldbookJson(rawJson, targetGroupId: targetGroupId) else {
            return nil
        }
        applyImportedStudioPayload(payload, overrideGroupId: targetGroupId)
        return payload
    }

    func applyImportedStudioPayload(_ payload: StudioPackagePayload, overrideGroupId: String? = nil) {
        if !NuwaUITestMode.isStressTestEnabled {
            knowledgeDb.importStudioPackage(payload, overrideGroupId: overrideGroupId)
            characters = knowledgeDb.loadAllCharacters()
            creationGroups = knowledgeDb.loadAllCreationGroups()
            worldbookByGroupId = knowledgeDb.loadAllWorldbookEntriesByGroup()
        } else {
            for card in payload.characters {
                if let idx = characters.firstIndex(where: { $0.id == card.id }) {
                    characters[idx] = card
                } else {
                    characters.insert(card, at: 0)
                }
            }
            var allGroups: [CreationGroup] = []
            if let g = payload.group { allGroups.append(g) }
            for g in payload.groups where !allGroups.contains(where: { $0.id == g.id }) { allGroups.append(g) }
            for g in allGroups {
                var grp = g
                if let ov = overrideGroupId, allGroups.count == 1 { grp.id = ov }
                if let idx = creationGroups.firstIndex(where: { $0.id == grp.id }) {
                    creationGroups[idx] = grp
                } else {
                    creationGroups.insert(grp, at: 0)
                }
            }
            let singleGid: String? = allGroups.count <= 1 ? (overrideGroupId ?? allGroups.first?.id) : nil
            for w in payload.worldbook {
                var entry = w
                if let gid = singleGid { entry.groupId = gid }
                var list = worldbookByGroupId[entry.groupId] ?? []
                list.removeAll { $0.id == entry.id }
                list.append(entry)
                worldbookByGroupId[entry.groupId] = list
            }
        }
        studioRevision &+= 1
    }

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
