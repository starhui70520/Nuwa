import Foundation

/// 模块职责：实现历史备份导入时本地对话树与外部备份对话树的无损结构比对与增量合并（`SessionTreeMerge`）。
/// 调用链与依赖：上游由历史备份导入流水线调用；下游依赖 `ChatSession`、`ChatMessage`、`FileAttachment`、`AttachmentStore` 与 `ArchiveMemory`。
/// 核心约束：
/// 1. 抗 UUID 重新生成：外部重导出的备份可能为每条消息分配全新 `UUID`；算法仅在已匹配父节点下按 `(role, text, files)` 逐层单次消费匹配兄弟节点，绝不跨父节点误连。
/// 2. 本地引用稳定性：当备份树扩展了本地树（`.extended`）时，已匹配前缀严格保留本地原有消息 `UUID`，确保本地编辑过的压缩摘要、角色子调用记录与 Token 统计关联不断裂。
/// 3. 歧义与分叉保护：同级出现重复文本的歧义兄弟节点时，除非整棵树满足带 32 字节摘要的字节级精确重放（`exactReplay`）判为 `.identical`，否则一律判为 `.divergent` 交由上层保留双分支，绝不回滚或覆盖本地轮次。
enum SessionTreeMerge {
    /// 本地会话与导入会话的树结构对比结论。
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

    private static func mergeFiles(_ old: [FileAttachment], _ new: [FileAttachment], extending: Bool) -> [FileAttachment] {
        zip(old, new).map { lhs, rhs in
            var copy = lhs
            if rhs.localFileName != nil && lhs.localFileName == nil { copy = rhs }
            if lhs.excludeFromMemory == true || rhs.excludeFromMemory == true { copy.excludeFromMemory = true }
            if extending {
                if copy.serverIdScope?.isEmpty != false { copy.serverId = nil }
                if copy.serverId?.isEmpty != false { copy.serverIdScope = nil }
            }
            return copy
        }
    }

    /// A full backup can fill the original and thinking omitted by a public share of this revision.
    /// Matching text alone is insufficient to replace an earlier private edit or its reasoning.
    private static func mergeEdit(_ incoming: ChatMessage, into local: inout ChatMessage) {
        guard let current = local.replyEdit, let edit = incoming.replyEdit,
              current.original == nil, current.editedAt == edit.editedAt, edit.original != nil,
              local.canEditReply, incoming.canEditReply, local.fullTextContent == incoming.fullTextContent else { return }
        local.replyEdit = edit
        if local.fullThinkingContent.isEmpty, !incoming.fullThinkingContent.isEmpty {
            local.reasoning = incoming.reasoning
            local.thinkingSeconds = incoming.thinkingSeconds
            local.thinkingEnabled = incoming.thinkingEnabled
            local.blocks.insert(contentsOf: incoming.blocks.filter {
                if case .thinking = $0 { return true }
                return false
            }, at: 0)
        }
    }

    /// 归一化并逐层比对本地会话树与导入备份会话树，返回相同、本地领先、可无损扩展（携带合并后的新会话）或存在分叉。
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
        var parents: [(UUID?, UUID?, Bool)] = [(nil, nil, true)]
        var matched: [UUID: Int] = [:]
        var uniqueEdits = Set<UUID>()
        var cursor = 0
        while cursor < parents.count {
            let (oldID, newID, uniqueParent) = parents[cursor]
            cursor += 1
            guard let old = oldChildren[oldID], let new = newChildren[newID] else { continue }
            let candidates = Dictionary(grouping: old, by: { Key(local.messages[$0]) })
            let incomingByKey = Dictionary(grouping: new, by: { Key(incoming.messages[$0]) })
            let byId = Dictionary(uniqueKeysWithValues: old.map { (local.messages[$0].id, $0) })
            for index in new {
                let node = incoming.messages[index]
                let key = Key(node)
                guard let options = candidates[key] else { continue }
                let uniqueSiblings = options.count == 1 && incomingByKey[key]?.count == 1
                let chosen: Int
                if let sameID = byId[node.id], Key(local.messages[sameID]) == key {
                    chosen = sameID
                } else {
                    // Ambiguous siblings can never extend a local tree. A byte-for-byte
                    // replay may be skipped only if the entire stored tree still agrees.
                    guard uniqueSiblings else {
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
                // A matching UUID can resolve a structural replay, but private originals
                // require an unambiguous match at every level of the two paths.
                let uniquePath = uniqueParent && uniqueSiblings
                if uniquePath, node.replyEdit?.original != nil { uniqueEdits.insert(node.id) }
                parents.append((previous.id, node.id, uniquePath))
            }
        }
        if matched.count == incoming.messages.count {
            // A complete backup may enrich the same or a shorter tree with
            // missing document bytes or memory settings. Never roll back turns.
            var updated = local
            for msg in incoming.messages where !msg.files.isEmpty || msg.replyEdit != nil {
                guard let i = matched[msg.id] else { return .divergent }
                updated.messages[i].files = mergeFiles(local.messages[i].files, msg.files, extending: false)
                if uniqueEdits.contains(msg.id) { mergeEdit(msg, into: &updated.messages[i]) }
            }
            ArchiveMemory.merge(incoming, remap: matched.mapValues { local.messages[$0].id }, into: &updated)
            if updated != local { return .extended(updated) }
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
                result.files = mergeFiles(result.files, message.files, extending: true)
                if uniqueEdits.contains(message.id) { mergeEdit(message, into: &result) }
            } else if let replacement = remap[message.id], replacement != message.id {
                result = message.reidentified(as: replacement)
            } else {
                result = message
            }
            result.parentId = message.parentId.flatMap { remap[$0] }
            result.selectedChildId = message.selectedChildId.flatMap { remap[$0] }
            return result
        }
        ArchiveMemory.merge(incoming, remap: remap, into: &updated)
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

    /// 在出现同级重复消息导致键值匹配歧义时，基于 32 位归档条目摘要与全树拓扑/时间戳容差校验是否为同一归档的精确重复导入。
    private static func exactReplay(_ local: ChatSession, _ incoming: ChatSession) -> Bool {
        guard let digest = incoming.messages.first?.archiveEntryDigest, digest.count == 32,
              digest == local.messages.first?.archiveEntryDigest,
              local.messages.count == incoming.messages.count,
              sameMetadataDate(local.createdAt, incoming.createdAt),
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
            // Pre-precision rows used whole seconds. Only the verified digest
            // path can accept such a loss, never two distinct fractional dates.
            guard sameMetadataDate(old.createdAt, candidate.createdAt) else { return false }
            candidate.createdAt = old.createdAt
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
