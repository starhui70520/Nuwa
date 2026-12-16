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
                    // Identical sibling text with regenerated IDs has no unique mapping.
                    // Keep separate branches instead of borrowing another reply's memory.
                    guard options.count == 1, incomingByKey[key]?.count == 1 else { return .divergent }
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
        return .extended(updated)
    }
}
