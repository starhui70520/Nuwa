import Foundation

/// Only the first body is retained. A shared archive can carry a marker without an original.
struct ReplyEdit: Codable, Equatable {
    static let limit = 32_768
    let editedAt: Int64
    let original: String?

    enum CodingKeys: String, CodingKey {
        case editedAt = "edited_at", original
    }

    static func valid(_ text: String) -> Bool {
        text.utf16.count <= limit && !text.contains("\0") && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(editedAt: Int64, original: String?) {
        self.editedAt = editedAt
        self.original = original.flatMap { Self.valid($0) ? $0 : nil }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let stamp = try c.decode(Int64.self, forKey: .editedAt)
        guard (1...253_402_300_799_999).contains(stamp) else {
            throw DecodingError.dataCorruptedError(forKey: .editedAt, in: c, debugDescription: "Invalid edit timestamp")
        }
        self.init(editedAt: stamp, original: try? c.decode(String.self, forKey: .original))
    }

    func archive(includePrivateData: Bool) -> [String: Any] {
        var object: [String: Any] = ["edited_at": editedAt]
        if includePrivateData, let original { object["original"] = original }
        return object
    }

    static func fromArchive(_ object: Any?) -> ReplyEdit? {
        guard let raw = object as? [String: Any],
              ArchiveMemory.boolean(raw["edited_at"]) == nil,
              let number = raw["edited_at"] as? NSNumber,
              let stamp = number as? Int64, (1...253_402_300_799_999).contains(stamp) else { return nil }
        return ReplyEdit(editedAt: stamp, original: raw["original"] as? String)
    }
}

extension ChatMessage {
    /// Keep old reasoning visible on demand, but never use it to match a corrected answer.
    var historySearchText: String {
        if replyEdit != nil || reasoning.isEmpty { return content }
        return content.isEmpty ? reasoning : "\(content)\n\(reasoning)"
    }

    var canEditReply: Bool {
        guard role == .assistant, status == .done, parentId != nil, files.isEmpty,
              errorMessage == nil, ReplyEdit.valid(fullTextContent) else { return false }
        switch stopReason?.lowercased() {
        case nil, "end_turn", "stop", "stop_sequence": break
        default: return false
        }
        var hasBody = false
        for block in blocks {
            switch block {
            case .thinking:
                // Text preceding a thought is a process step, not part of the editable answer.
                if hasBody { return false }
            case .text(_, let text, let citations, let template):
                guard citations.isEmpty, !template else { return false }
                if !text.isEmpty { hasBody = true }
            case .serverToolUse, .webSearchResult, .webFetchResult:
                return false
            }
        }
        return true
    }

    fileprivate mutating func replaceBody(_ text: String) {
        content = text
        guard !blocks.isEmpty else { return }
        var firstID: UUID?
        blocks.removeAll {
            guard case .text(let id, _, _, _) = $0 else { return false }
            if firstID == nil { firstID = id }
            return true
        }
        blocks.append(.text(id: firstID ?? UUID(), text: text, citations: [], isTemplate: false))
    }
}

enum ReplyEditError: Error {
    case changed, busy, summarized, invalid

    func message(english: Bool) -> String {
        switch self {
        case .changed:
            return english ? "The reply or its branch changed. Reopen the editor." : "回复或分支已变化，请重新打开编辑器。"
        case .busy:
            return english ? "Wait for the current reply, summary or memory operation to finish." : "请等待本轮回复、整理或记忆操作完成。"
        case .summarized:
            return english ? "Tap Undo on each summary covering this reply to restore the original messages first."
                : "这条回复已被整理。请先在覆盖它的摘要中点「撤销」还原原文，包括其他共用分支。"
        case .invalid:
            return english ? "Enter a nonempty reply of up to 32,768 characters." : "回复不能为空，长度上限为 32,768。"
        }
    }
}

struct ReplyEditDraft: Identifiable, Equatable {
    let id: UUID
    let session: UUID
    let text: String
    let edit: ReplyEdit?
    let shared: Bool
    let fixed: Bool
    let character: Bool
    let obsoleteSummaries: Set<UUID>
    let descendants: Set<UUID>
}

extension ChatSession {
    /// Follow the entire subtree, including unselected branches. A summary covers this
    /// message exactly when its start is an ancestor and its end is a descendant or self.
    func replyEditDraft(_ messageID: UUID, character: Bool) throws -> ReplyEditDraft {
        let path = visibleMessages()
        guard let index = path.firstIndex(where: { $0.id == messageID }), index > 0,
              path[index - 1].role == .user, path[index].canEditReply else { throw ReplyEditError.changed }
        let message = path[index]
        let ancestors = Set(path.prefix(index).map(\.id))
        var children: [UUID: [UUID]] = [:]
        for node in messages {
            if let parent = node.parentId { children[parent, default: []].append(node.id) }
        }
        var subtree = Set<UUID>()
        var shared = false
        var stack = [messageID]
        while let cursor = stack.popLast() {
            guard subtree.insert(cursor).inserted else { throw ReplyEditError.changed }
            if let next = children[cursor] {
                if next.count > 1 { shared = true }
                stack.append(contentsOf: next)
            }
        }
        var obsolete = Set<UUID>()
        for span in compactions ?? [] where ancestors.contains(span.startMessageId) && subtree.contains(span.endMessageId) {
            guard span.disabled == true else { throw ReplyEditError.summarized }
            obsolete.insert(span.id)
        }
        let fixed = fixedMemories?.contains { memory in
            guard !memory.removed else { return false }
            let ids = memory.sourceMessageIds
            if memory.kind == .summary, ids.count == 2 {
                return ancestors.contains(ids[0]) && subtree.contains(ids[1])
            }
            return ids.contains(messageID)
        } == true
        subtree.remove(messageID)
        return ReplyEditDraft(id: messageID, session: id, text: message.fullTextContent, edit: message.replyEdit,
                              shared: shared, fixed: fixed, character: character, obsoleteSummaries: obsolete,
                              descendants: subtree)
    }

    /// A nil replacement restores the original. Re-check scope and warnings immediately
    /// before writing so an in-flight summary or branch switch cannot invalidate the edit.
    mutating func saveReplyEdit(_ draft: ReplyEditDraft, replacement: String?, now: Date = Date()) throws {
        guard draft.session == id, try replyEditDraft(draft.id, character: draft.character) == draft,
              let index = messages.firstIndex(where: { $0.id == draft.id }) else { throw ReplyEditError.changed }
        guard let body = replacement ?? draft.edit?.original, ReplyEdit.valid(body) else { throw ReplyEditError.invalid }
        if replacement != nil, body == draft.text { return }
        let original = draft.edit == nil ? draft.text : draft.edit?.original
        messages[index].replaceBody(body)
        messages[index].replyEdit = body == original ? nil :
            ReplyEdit(editedAt: max(1, Int64(now.timeIntervalSince1970 * 1000)), original: original)
        // A later answer can cache a verbatim excerpt of this reply. Invalidate it even
        // on unselected branches. Keep historic billing while dropping the old estimate.
        if !draft.descendants.isEmpty {
            for child in messages.indices where draft.descendants.contains(messages[child].id) {
                if messages[child].recalledMemory != nil { messages[child].recalledMemory = nil }
                if messages[child].usage?.measuredInput != nil {
                    // Explicit zero prevents measuredInput from falling back to the billed input.
                    messages[child].usage?.lastRequestInputTokens = 0
                }
            }
        }
        if !draft.obsoleteSummaries.isEmpty {
            // Restoring a summary after its source changed would reintroduce the old body.
            compactions?.removeAll { draft.obsoleteSummaries.contains($0.id) }
            compactionsUpdatedAt = now
            archiveCompactionsUpdatedAtMS = nil
        }
        updatedAt = now
    }
}
