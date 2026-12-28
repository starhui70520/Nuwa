import Foundation
import CryptoKit

enum ImageVisibility: String, Codable, CaseIterable {
    case session, character, user, off
    var shared: Bool { self == .character || self == .user }

    func label(english: Bool) -> String {
        switch self {
        case .session: return english ? "Original chat only" : "仅原会话"
        case .character: return english ? "Same character" : "同一角色"
        case .user: return english ? "My chats on this account" : "当前账号的所有会话"
        case .off: return english ? "Disable & clear memory" : "停用并清除记忆"
        }
    }
}

struct ImageMemoryKey: Hashable, Codable {
    let session: UUID
    let message: UUID
    let attachment: String
    var fields: [String] { [session.uuidString, message.uuidString, attachment] }
}

struct ImageMemoryNote: Codable, Equatable {
    let key: ImageMemoryKey
    let owner: String
    let localName: String?
    var alias = ""
    var description = ""
    var character: String?
    var visibility: ImageVisibility = .session
    var revision = UUID()

    /// A cloned chat receives a new occurrence and keeps the same owner. Never duplicate
    /// a cross-chat grant: removing the original must also remove its only grant.
    static func inherited(from source: ChatSession, by branch: ChatSession,
                          notes: [ImageMemoryNote]) -> [ImageMemoryNote] {
        guard source.messages.count == branch.messages.count, source.id != branch.id else { return [] }
        let pairs = zip(source.messages, branch.messages).map { old, new in (old.id, new) }
        let messages = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
        return notes.compactMap { note in
            guard note.key.session == source.id, let message = messages[note.key.message], message.role == .user,
                  message.files.contains(where: note.matches) else { return nil }
            let key = ImageMemoryKey(session: branch.id, message: message.id, attachment: note.key.attachment)
            var copy = ImageMemoryNote(key: key, owner: note.owner, localName: note.localName)
            copy.alias = note.alias
            copy.description = note.description
            copy.visibility = note.visibility == .off ? .off : .session
            return copy
        }
    }

    func matches(_ file: FileAttachment) -> Bool {
        file.isImage && file.id == key.attachment && file.localFileName == localName
    }

    func mayShare(owner: String, character: String?, sourceCharacter: String?) -> Bool {
        guard !owner.isEmpty, self.owner == owner, !alias.isEmpty else { return false }
        if visibility == .user { return true }
        return visibility == .character && character?.isEmpty == false && self.character == character && character == sourceCharacter
    }
}

struct ImageMemoryRow: Identifiable, Equatable {
    let id: ImageMemoryKey
    let owner: String
    let revision: UUID?
    let file: FileAttachment
    let round: Int
    let ordinal: Int
    let slot: Int
    let count: Int
    let alias: String
    let caption: String
    let description: String
    let visibility: ImageVisibility
    let external: Bool
    let available: Bool
    let character: String?
    var excluded: Bool { file.excludeFromMemory == true }
    var active: Bool { !excluded && visibility != .off }
}

enum ImageMemoryError: LocalizedError {
    case changed, needsAlias, unavailable
    var errorDescription: String? {
        switch self {
        case .changed: return "图片、账号或分享范围已变更，请重新选择。"
        case .needsAlias: return "跨会话共享前请先设置图片别名。"
        case .unavailable: return "未找到可用原图。"
        }
    }
}

enum ImageNotice {
    case ambiguous, missing, shared
    func text(english: Bool) -> String {
        switch self {
        case .ambiguous: return english ? "Several images match. Specify a name or turn." : "有多张图片符合，请补充名称或轮次。"
        case .missing: return english ? "The original image is unavailable." : "找不到可用的历史原图。"
        case .shared: return english ? "Using an image you shared from another chat." : "本轮使用了你授权共享的图片。"
        }
    }
}

struct ImageLookup {
    var plan: ImageMemoryPlan?
    var text: RecalledMemoryResult?
    var notice: ImageNotice?
    var rounds: [Int] = []
}

enum ImageMemory {
    // The digest is the only identity persisted. It stays stable across model changes and
    // RankChord key rotation, while automatic description consent is also bound to the model.
    static func owner(mode: AuthMode, api: ApiProtocol, endpoint: String, identity: String) -> String {
        let value = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mode != .unselected, !value.isEmpty else { return "" }
        let base = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let source = ["image-memory-1", mode.rawValue, api.rawValue, base, value].map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func safeAnswer(_ answer: ChatMessage?) -> Bool {
        guard let answer, answer.role == .assistant else { return true }
        return answer.stopReason != "refusal" && !answer.blocks.contains {
            if case .text(_, _, _, let template) = $0 { return template }
            return false
        }
    }

    static func source(_ key: ImageMemoryKey, in history: [ChatMessage]) -> FileAttachment? {
        guard let i = history.firstIndex(where: { $0.role == .user && $0.id == key.message }),
              !AttachmentHistoryIntent.excludesOriginals(in: history[i].content),
              safeAnswer(i + 1 < history.count ? history[i + 1] : nil) else { return nil }
        let matching = history[i].files.filter { $0.isImage && $0.id == key.attachment }
        return matching.count == 1 ? matching[0] : nil
    }

    static func readable(_ file: FileAttachment) -> Bool {
        guard let url = AttachmentStore.localURL(for: file) else { return false }
        return FileManager.default.isReadableFile(atPath: url.path)
    }

    struct Catalog {
        var rows: [ImageMemoryRow] = []
        var blocked = Set<String>()
    }

    /// A missing legacy note means source-chat-only. A known foreign note is never a legacy note.
    static func catalog(session: UUID, history: [ChatMessage], owner: String, character: String?,
                        notes: [ImageMemoryNote], shared: [ImageMemoryKey: FileAttachment] = [:],
                        isReadable: (FileAttachment) -> Bool = readable) -> Catalog {
        let local = Dictionary(notes.filter { $0.key.session == session }.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var result = Catalog()
        var round = 0, ordinal = 0
        for (i, question) in history.enumerated() where question.role == .user {
            let reply = i + 1 < history.count ? history[i + 1] : nil
            guard safeAnswer(reply) else {
                // A refused/template turn can still occur in raw history and in a
                // compaction's carried attachments. Never let either path re-send it.
                for file in question.files where file.isImage {
                    result.blocked.insert(ImageMemoryPlan.key(file))
                }
                continue
            }
            let complete = reply.map { $0.role == .assistant && ($0.status == .done || $0.status == .stopped) && !$0.fullTextContent.isEmpty } ?? false
            if complete { round += 1 }
            let images = question.files.filter(\.isImage)
            guard !images.isEmpty else { continue }
            if AttachmentHistoryIntent.excludesOriginals(in: question.content) {
                ordinal += images.count
                for file in images { result.blocked.insert(ImageMemoryPlan.key(file)) }
                continue
            }
            let names = ImageRecallRanker.labelsForBatch(question.content, count: images.count)
            for (slot, file) in images.enumerated() {
                ordinal += 1
                let key = ImageMemoryKey(session: session, message: question.id, attachment: file.id)
                let note = local[key]
                let authorized = !owner.isEmpty && (note.map { $0.owner == owner && $0.matches(file) } ?? true)
                if !authorized || note?.visibility == .off || file.excludeFromMemory == true {
                    result.blocked.insert(ImageMemoryPlan.key(file))
                }
                guard authorized else { continue }
                let label = note?.alias ?? ""
                result.rows.append(ImageMemoryRow(id: key, owner: owner, revision: note?.revision, file: file,
                    round: complete ? round : 0, ordinal: ordinal, slot: slot, count: images.count,
                    alias: note?.visibility == .off ? "" : (label.isEmpty && names.indices.contains(slot) ? names[slot] : label),
                    caption: String(question.content.prefix(1200)), description: note?.description ?? "",
                    visibility: note?.visibility ?? .session, external: false, available: isReadable(file), character: character))
            }
        }
        for note in notes where note.key.session != session {
            guard note.owner == owner, !owner.isEmpty, !note.alias.isEmpty, note.visibility.shared,
                  note.visibility == .user || (note.character == character && character?.isEmpty == false),
                  let file = shared[note.key], file.excludeFromMemory != true, note.matches(file) else { continue }
            result.rows.append(ImageMemoryRow(id: note.key, owner: owner, revision: note.revision, file: file, round: 0,
                ordinal: 0, slot: 0, count: 1, alias: note.alias, caption: "", description: note.description,
                visibility: note.visibility, external: true, available: isReadable(file), character: nil))
        }
        return result
    }

    static func lookup(_ catalog: Catalog, history: [ChatMessage], compactions: [CompactionSpan]?,
                       question: ChatMessage, context: AttachmentRequestContext, continuing: Bool) -> ImageLookup {
        let q = question.content
        let hasNew = question.files.contains(where: \.isImage)
        let currentOnly = !continuing && hasNew && !ImageRecallRanker.refersToHistory(q)
        let decline = ImageRecallRanker.declinesHistoryImages(q)
        var blocked = catalog.blocked
        if decline {
            for message in history where message.role == .user {
                for file in message.files where file.isImage { blocked.insert(ImageMemoryPlan.key(file)) }
            }
        }
        var text = continuing || currentOnly ? nil : ContextCompaction.recallRelevantHistory(
            queryText: q, history: history, compactions: compactions)
        var replies: [UUID: String] = [:]
        if !catalog.rows.isEmpty {
            for (idx, message) in history.enumerated() where message.role == .user && !message.files.isEmpty {
                guard idx + 1 < history.count, history[idx + 1].role == .assistant else { continue }
                replies[message.id] = String(history[idx + 1].fullTextContent.prefix(1200))
            }
        }
        let entries = catalog.rows.enumerated().compactMap { idx, row -> ImageRecallRanker.Entry? in
            guard !decline, row.active, !blocked.contains(ImageMemoryPlan.key(row.file)) else { return nil }
            // Never attribute a multi-image response to one of its pictures.
            let fallback = row.count == 1 && row.round > 0 ? replies[row.id.message] ?? "" : ""
            return ImageRecallRanker.Entry(key: idx, round: row.round, ordinal: row.ordinal, slot: row.slot,
                caption: row.count > 1 && !row.alias.isEmpty ? row.alias : row.caption,
                fileName: row.external ? "" : row.file.name, description: row.description.isEmpty ? fallback : row.description,
                aliases: [row.alias], local: !row.external)
        }
        let ranked = continuing || currentOnly ? ImageRecallRanker.Result() :
            ImageRecallRanker.rank(q, entries: entries, recalledRounds: Set(text?.roundNumbers ?? []), hasNewPicture: hasNew)
        let focused = currentOnly || ((!ranked.keys.isEmpty || ranked.ambiguous) && !ImageRecallRanker.requestsInventory(q))
        var seen = Set(question.files.map(ImageMemoryPlan.key))
        var hits = [ImageMemoryPlan.Hit]()
        var notice: ImageNotice? = ranked.ambiguous ? .ambiguous : nil
        for index in ranked.keys {
            let row = catalog.rows[index]
            var file = row.file
            let remote = !row.external && AIClient.isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: context.scope)
            guard row.available || remote else { notice = .missing; continue }
            guard seen.insert(ImageMemoryPlan.key(file)).inserted else { continue }
            if row.external {
                file.serverId = nil
                file.serverIdScope = nil
                if notice == nil { notice = .shared }
            }
            let caption = row.external ? "用户授权的参考图片「\(row.alias)」" : row.caption
            let reply = row.external ? "已载入参考图片。" : String((replies[row.id.message] ?? "（上次回复未完成）").prefix(600))
            hits.append(.init(row: row, file: file, caption: caption, reply: reply))
        }
        let restored = Set(hits.map { $0.row.round }.filter { $0 > 0 })
        if let previous = text, !restored.isDisjoint(with: previous.roundNumbers) {
            text = ContextCompaction.recallRelevantHistory(queryText: q, history: history,
                compactions: compactions, excludingRounds: restored)
        }
        let trim = compactions?.isEmpty == false && !continuing && !ImageRecallRanker.hasImageCue(q)
        let plan = !focused && hits.isEmpty && blocked.isEmpty && !trim && notice == nil ? nil :
            ImageMemoryPlan(hits: hits, blocked: blocked, focused: focused, trim: trim || ranked.ambiguous)
        return ImageLookup(plan: plan, text: text, notice: notice, rounds: restored.sorted())
    }
}

extension SettingsStore {
    var imageMemoryOwner: String {
        let id = authMode == .rankaiFree ? rcUser?.id ?? "" : activeSecret
        return ImageMemory.owner(mode: authMode, api: effectiveProtocol, endpoint: effectiveBaseUrl, identity: id)
    }

    var imageDescriptionScope: String {
        let owner = imageMemoryOwner
        return owner.isEmpty ? "" : owner + ":" + effectiveModel(thinkingEnabled: false)
    }
}
