import Foundation

/// A backup may regenerate every message UUID. Match children only under an
/// already-matched parent, and consume each sibling once, even for repeated text.
enum SessionTreeMerge {
    enum Comparison {
        case identical
        case localAhead
        case extended(ChatSession)
        case divergent
    }

    private struct FileKey: Hashable {
        let id: String
        let name: String
        let size: Int
        let isImage: Bool
    }

    private struct Key: Hashable {
        let role: String
        let text: String
        let files: [FileKey]

        init(_ message: ChatMessage) {
            role = message.role.rawValue
            let parts = message.blocks.compactMap { block -> String? in
                if case .text(_, let text, _, _) = block { return text }
                return nil
            }.joined(separator: "\n")
            text = message.role == .user || parts.isEmpty ? message.content : parts
            files = message.files.map { FileKey(id: $0.id, name: $0.name, size: $0.size, isImage: $0.isImage) }
        }
    }

    static func compare(local original: ChatSession, incoming backup: ChatSession) -> Comparison {
        var local = original
        var incoming = backup
        local.ensureTreeNormalized()
        incoming.ensureTreeNormalized()
        let oldIDs = Set(local.messages.map(\.id))
        let incomingIDs = Set(incoming.messages.map(\.id))
        guard oldIDs.count == local.messages.count, incomingIDs.count == incoming.messages.count else { return .divergent }

        let oldChildren = Dictionary(grouping: local.messages.indices, by: { local.messages[$0].parentId })
        let newChildren = Dictionary(grouping: incoming.messages.indices, by: { incoming.messages[$0].parentId })
        var parents: [(UUID?, UUID?)] = [(nil, nil)]
        var matched: [UUID: Int] = [:]
        var cursor = 0
        while cursor < parents.count {
            let (oldID, newID) = parents[cursor]
            cursor += 1
            guard let old = oldChildren[oldID], let new = newChildren[newID] else { continue }
            let candidates = Dictionary(grouping: old, by: { Key(local.messages[$0]) })
            let incomingByKey = Dictionary(grouping: new, by: { Key(incoming.messages[$0]) })
            let byId = Dictionary(uniqueKeysWithValues: old.map { (local.messages[$0].id, $0) })
            for index in new {
                let node = incoming.messages[index]
                let key = Key(node)
                guard let options = candidates[key] else { continue }
                let chosen: Int
                if let sameID = byId[node.id], Key(local.messages[sameID]) == key {
                    chosen = sameID
                } else {
                    // Ambiguous siblings can never extend a local tree. A byte-for-byte
                    // replay may be skipped only if the entire stored tree still agrees.
                    guard options.count == 1, incomingByKey[key]?.count == 1 else {
                        return exactReplay(local, incoming) ? .identical : .divergent
                    }
                    chosen = options[0]
                }
                let previous = local.messages[chosen]
                guard zip(previous.files, node.files).allSatisfy({ lhs, rhs in
                    guard !lhs.id.isEmpty else { return false }
                    if let a = AttachmentStore.localURL(for: lhs), let b = AttachmentStore.localURL(for: rhs), a != b {
                        return FileManager.default.isReadableFile(atPath: a.path)
                            && FileManager.default.isReadableFile(atPath: b.path)
                            && FileManager.default.contentsEqual(atPath: a.path, andPath: b.path)
                    }
                    if let a = lhs.serverId, let b = rhs.serverId, !a.isEmpty, !b.isEmpty {
                        return a == b && lhs.serverIdScope == rhs.serverIdScope
                    }
                    return true
                }) else { continue }
                matched[node.id] = chosen
                parents.append((previous.id, node.id))
            }
        }
        if matched.count == incoming.messages.count {
            return matched.count == local.messages.count ? .identical : .localAhead
        }
        guard matched.count == local.messages.count else { return .divergent }
        // Preserve local UUIDs so edited summaries, role invocations, model usage and
        // message-level references remain valid after reopening the database.
        var remap = matched.mapValues { local.messages[$0].id }
        for incomingID in incomingIDs where remap[incomingID] == nil {
            remap[incomingID] = oldIDs.contains(incomingID) ? UUID() : incomingID
        }
        var updated = local
        updated.rootMessageId = incoming.rootMessageId.flatMap { remap[$0] }
        updated.messages = incoming.messages.map { message in
            var result: ChatMessage
            if let index = matched[message.id] {
                result = local.messages[index]
                result.files = zip(result.files, message.files).map { old, new in
                    if new.localFileName != nil, old.localFileName == nil { return new }
                    var copy = old
                    if copy.serverIdScope?.isEmpty != false { copy.serverId = nil }
                    if copy.serverId?.isEmpty != false { copy.serverIdScope = nil }
                    return copy
                }
            } else if let replacement = remap[message.id], replacement != message.id {
                result = message.reidentified(as: replacement)
            } else {
                result = message
            }
            result.parentId = message.parentId.flatMap { remap[$0] }
            result.selectedChildId = message.selectedChildId.flatMap { remap[$0] }
            return result
        }
        if !incoming.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { updated.title = incoming.title }
        updated.updatedAt = max(local.updatedAt, incoming.updatedAt)
        if local.isPinned || incoming.isPinned {
            updated.isPinned = true
            updated.pinnedAt = local.pinnedAt ?? incoming.pinnedAt ?? incoming.updatedAt
        }
        if let digest = incoming.messages.first?.archiveEntryDigest {
            updated.messages[0].archiveEntryDigest = digest
        }
        return .extended(updated)
    }

    private static func exactReplay(_ local: ChatSession, _ incoming: ChatSession) -> Bool {
        guard let digest = incoming.messages.first?.archiveEntryDigest, digest.count == 32,
              digest == local.messages.first?.archiveEntryDigest,
              local.messages.count == incoming.messages.count,
              local.createdAt == incoming.createdAt,
              local.isPinned == incoming.isPinned,
              sameMetadataDate(local.updatedAt, incoming.updatedAt),
              sameMetadataDate(local.pinnedAt, incoming.pinnedAt) else { return false }
        // IDs are unique in each input (checked by compare). The v3 parser
        // orders messages by their original numeric ID on every import.
        let ids = Dictionary(uniqueKeysWithValues: zip(incoming.messages, local.messages).lazy.map { ($0.id, $1.id) })
        func sameLink(_ old: UUID?, _ new: UUID?) -> Bool {
            guard let new else { return old == nil }
            return old != nil && ids[new] == old
        }
        guard sameLink(local.rootMessageId, incoming.rootMessageId) else { return false }
        for (old, new) in zip(local.messages, incoming.messages) {
            guard sameLink(old.parentId, new.parentId), sameLink(old.selectedChildId, new.selectedChildId),
                  new.files.allSatisfy({ !$0.id.isEmpty }),
                  old.blocks.count == new.blocks.count else { return false }
            var candidate = new.reidentified(as: old.id)
            candidate.archiveEntryDigest = new.archiveEntryDigest
            candidate.parentId = old.parentId
            candidate.selectedChildId = old.selectedChildId
            candidate.blocks = zip(old.blocks, new.blocks).map { renumber($1, as: $0.id) }
            // Includes status, creation time, role, attachment identity, content-
            // addressed image name, server scope, tool results and local edits.
            guard candidate == old else { return false }
        }
        return true
    }

    // applyMetadata can overlay the original ZIP timestamp on an incoming
    // payload while a cold SQLite catalog stores its whole-second projection.
    private static func sameMetadataDate(_ old: Date?, _ new: Date?) -> Bool {
        guard let old, let new else { return old == new }
        return old == new || old.timeIntervalSince1970 == new.timeIntervalSince1970.rounded(.down)
    }

    private static func renumber(_ block: ReplyBlock, as id: UUID) -> ReplyBlock {
        switch block {
        case let .thinking(_, text, signature, start, end, elapsed):
            return .thinking(id: id, text: text, signature: signature, startedAt: start, endedAt: end, elapsedSeconds: elapsed)
        case let .text(_, text, citations, template):
            return .text(id: id, text: text, citations: citations, isTemplate: template)
        case let .serverToolUse(_, info):
            return .serverToolUse(id: id, info: info)
        case let .webSearchResult(_, tool, kind, items, error):
            return .webSearchResult(id: id, toolUseId: tool, kind: kind, items: items, errorCode: error)
        case let .webFetchResult(_, tool, kind, result, signature):
            return .webFetchResult(id: id, toolUseId: tool, kind: kind, result: result, signature: signature)
        }
    }
}
