/// 模块职责：负责 Nuwa v3 备份归档中上下文压缩记忆（`nuwa_compactions`、`nuwa_auto_compact`、`nuwa_compactions_updated_at`）的跨端线格式编解码、锚点映射与增量合并校验。
/// 调用链与依赖：由 `DeepSeekZipImporter` 在解析归档 JSON 时调用 `restore(_:into:indices:)`、由 `DeepSeekZipExporter` 在导出时调用 `encode(_:numbers:into:)`、由 `ChatStore` / 导入合并逻辑调用 `merge(_:remap:into:)`。
/// 核心约束与不变量：归档线格式严禁暴露本地 `UUID` 或数组下标，所有跨度起止锚点必须编码为稳定的十进制消息线序号（decimal wire message numbers）；任一压缩跨度校验失败（如覆盖轮数与父子交替角色链不吻合、摘要为空或与既有有效跨度重叠）仅丢弃该跨度，绝不使整段会话导入失效；导入的 `nuwa_auto_compact` 仅保存在 `archiveAutoCompact` 中以便再次导出时不丢失备份偏好，绝不在未经本机用户开启的情况下私自激活本地自动压缩。

import CoreFoundation
import Foundation

/// 备份归档内上下文压缩跨度（CompactionSpan）的线格式恢复、导出编码与增量合并校验器。
enum ArchiveMemory {
    private static let lastDateMS: Int64 = 253_402_300_799_999

    /// 严格区分 JSON 布尔值与数字 `0`/`1`（通过 `CFBooleanGetTypeID` 校验底层 CoreFoundation 类型）。
    static func boolean(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    private static func integer(_ value: Any?, max: Int64 = Int64(Int32.max)) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue <= Double(max),
              Double(n.int64Value) == n.doubleValue else { return nil }
        return n.int64Value
    }

    private static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    private static func millis(_ value: Date, fallback: Int64? = nil) -> Int64 {
        let ms = (value.timeIntervalSince1970 * 1000).rounded()
        guard ms.isFinite, ms >= 0, ms <= Double(lastDateMS) else { return 0 }
        let rounded = Int64(ms)
        // The existing SQLite ISO8601 codec stores dates to whole seconds.
        if let fallback, rounded % 1000 == 0, rounded / 1000 == fallback / 1000 { return fallback }
        return rounded
    }

    /// 从归档会话 JSON 字典恢复 `archiveAutoCompact` 与经消息树拓扑校验的 `CompactionSpan` 列表。
    static func restore(_ source: [String: Any], into session: inout ChatSession, indices: [Int: Int]) {
        session.archiveAutoCompact = boolean(source["nuwa_auto_compact"])
        restoreFixed(source, into: &session, indices: indices)
        guard let raw = source["nuwa_compactions"] as? [Any], !raw.isEmpty else { return }
        let messages = session.messages
        func anchor(_ value: Any?) -> UUID? {
            guard let text = value as? String, let number = Int(text), number >= 0, String(number) == text,
                  let position = indices[number], messages.indices.contains(position) else { return nil }
            return messages[position].id
        }

        var pending: [CompactionSpan] = []
        for case let item as [String: Any] in raw {
            guard let rawID = item["id"] as? String, !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let start = anchor(item["startMessageId"]), let end = anchor(item["endMessageId"]),
                  let summary = item["summary"] as? String, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let covered = integer(item["coveredRounds"]), covered > 0, covered <= messages.count / 2,
                  let stamp = integer(item["createdAt"], max: lastDateMS) else { continue }
            let id = UUID(uuidString: rawID) ?? DeepSeekZipImporter.archiveSessionID("span/\(rawID)")
            let keywords = (item["keywords"] as? [String])?.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let createdAt = date(stamp)
            let span = CompactionSpan(
                id: id, startMessageId: start, endMessageId: end,
                title: item["title"] as? String ?? "", summary: summary, keywords: keywords,
                editedByUser: boolean(item["editedByUser"]), disabled: boolean(item["disabled"]),
                source: (item["source"] as? String).flatMap(CompactionSource.init(rawValue:)) ?? .manual,
                coveredRounds: Int(covered), originalTokensEstimate: Int(integer(item["originalTokensEstimate"]) ?? 0),
                summaryTokensEstimate: Int(integer(item["summaryTokensEstimate"]) ?? 0), model: nil,
                createdAt: createdAt, updatedAt: createdAt, archiveID: rawID, archiveCreatedAtMS: stamp,
                docTypes: item["docTypes"] as? [String: String]
            )
            pending.append(span)
        }
        let accepted = valid(pending, messages: messages)
        guard !accepted.isEmpty else { return }
        session.compactions = accepted
        if let updated = integer(source["nuwa_compactions_updated_at"], max: lastDateMS) {
            session.compactionsUpdatedAt = date(updated)
            session.archiveCompactionsUpdatedAtMS = updated
        } else {
            session.compactionsUpdatedAt = accepted.map(\.createdAt).max()
        }
    }

    /// 将会话内拓扑有效的 `CompactionSpan` 列表按消息线序号映射编码进导出 JSON 字典（通过 `archiveCreatedAtMS` 保留毫秒精度往返一致性）。
    static func encode(_ session: ChatSession, numbers: [UUID: Int], into object: inout [String: Any]) {
        object["nuwa_auto_compact"] = session.autoCompact ?? session.archiveAutoCompact
        encodeFixed(session, numbers: numbers, into: &object)
        let spans = valid(session.compactions ?? [], messages: session.messages)
        guard !spans.isEmpty else { return }
        object["nuwa_compactions"] = spans.compactMap { span -> [String: Any]? in
            guard let start = numbers[span.startMessageId], let end = numbers[span.endMessageId] else { return nil }
            var data: [String: Any] = [
                "id": span.archiveID ?? span.id.uuidString.lowercased(),
                "startMessageId": String(start), "endMessageId": String(end),
                "title": span.title, "summary": span.summary, "keywords": span.keywords ?? [],
                "source": span.source.rawValue, "coveredRounds": span.coveredRounds,
                "originalTokensEstimate": span.originalTokensEstimate, "summaryTokensEstimate": span.summaryTokensEstimate,
                "createdAt": millis(span.createdAt, fallback: span.archiveCreatedAtMS)
            ]
            data["editedByUser"] = span.editedByUser
            data["disabled"] = span.disabled
            if let docTypes = span.docTypes, !docTypes.isEmpty { data["docTypes"] = docTypes }
            return data
        }
        if let updated = session.compactionsUpdatedAt {
            object["nuwa_compactions_updated_at"] = millis(updated, fallback: session.archiveCompactionsUpdatedAtMS)
        }
    }

    /// 在增量合并已有会话时，按新旧消息 `UUID` 映射表（`remap`）平移导入的压缩跨度锚点，并将不与本地既有跨度冲突的有效跨度并入本地会话。
    static func merge(_ incoming: ChatSession, remap: [UUID: UUID], into local: inout ChatSession) {
        // A newer empty collection is an intentional clear. Old-format backups have
        // no collection stamp and may still add turns without resurrecting removed pins.
        if let stamp = incoming.fixedMemoriesUpdatedAt, stamp > (local.fixedMemoriesUpdatedAt ?? -1),
           let imported = incoming.fixedMemories {
            let mapped = imported.compactMap { $0.remapped(by: remap) }
            if mapped.count == imported.count {
                local.fixedMemories = mapped
                local.fixedMemoriesUpdatedAt = stamp
            }
        }
        if local.autoCompact == nil && local.archiveAutoCompact == nil {
            local.archiveAutoCompact = incoming.archiveAutoCompact
        }
        guard let imported = incoming.compactions, !imported.isEmpty else { return }
        let translated = imported.compactMap { span -> CompactionSpan? in
            guard let start = remap[span.startMessageId], let end = remap[span.endMessageId] else { return nil }
            return CompactionSpan(id: span.id, startMessageId: start, endMessageId: end,
                                  title: span.title, summary: span.summary, keywords: span.keywords,
                                  editedByUser: span.editedByUser, disabled: span.disabled, source: span.source,
                                  coveredRounds: span.coveredRounds, originalTokensEstimate: span.originalTokensEstimate,
                                  summaryTokensEstimate: span.summaryTokensEstimate, model: span.model, createdAt: span.createdAt,
                                  updatedAt: span.updatedAt, archiveID: span.archiveID, archiveCreatedAtMS: span.archiveCreatedAtMS,
                                  docTypes: span.docTypes)
        }
        let existing = local.compactions ?? []
        let additions = valid(translated, messages: local.messages, preserving: existing)
        guard !additions.isEmpty else { return }
        local.compactions = existing + additions
        if let stamp = incoming.compactionsUpdatedAt, stamp > (local.compactionsUpdatedAt ?? .distantPast) {
            local.compactionsUpdatedAt = stamp
            local.archiveCompactionsUpdatedAtMS = incoming.archiveCompactionsUpdatedAtMS
        }
    }

    // This routine is reached only by private backups. Source messages use the same
    // decimal wire numbers as compactions. File and span identifiers are already stable.
    private static func encodeFixed(_ session: ChatSession, numbers: [UUID: Int], into object: inout [String: Any]) {
        guard let entries = session.fixedMemories, let stamp = session.fixedMemoriesUpdatedAt else { return }
        let rows = entries.compactMap { item -> [String: Any]? in
            let ids = item.sourceMessageIds.compactMap { numbers[$0].map { String($0) } }
            guard item.valid, ids.count == item.sourceMessageIds.count else { return nil }
            var row: [String: Any] = [
                "id": item.id, "kind": item.kind.rawValue, "text": item.text, "enabled": item.enabled,
                "edited": item.edited, "updatedAt": item.updatedAt, "sourceMessageIds": ids,
                "sourceFileIds": item.sourceFileIds
            ]
            row["sourceSpanId"] = item.sourceSpanId
            return row
        }
        guard rows.count == entries.count else { return }
        object["nuwa_fixed_memories"] = rows
        object["nuwa_fixed_memories_updated_at"] = stamp
    }

    private static func restoreFixed(_ source: [String: Any], into session: inout ChatSession, indices: [Int: Int]) {
        guard let raw = source["nuwa_fixed_memories"] as? [[String: Any]],
              raw.count <= FixedMemory.maxVisible + FixedMemory.maxRemoved else { return }
        let messages = session.messages
        var entries = [FixedMemory]()
        var removed = 0, activeLength = 0
        for row in raw {
            guard let id = row["id"] as? String, let text = row["text"] as? String,
                  let kind = (row["kind"] as? String).flatMap(FixedMemory.Kind.init(rawValue:)),
                  let enabled = boolean(row["enabled"]), let edited = boolean(row["edited"]),
                  let stamp = integer(row["updatedAt"], max: lastDateMS), stamp > 0,
                  row["sourceSpanId"] == nil || row["sourceSpanId"] is NSNull || row["sourceSpanId"] is String,
                  let anchors = row["sourceMessageIds"] as? [String], anchors.count <= FixedMemory.maxSources,
                  let fileIDs = row["sourceFileIds"] as? [String], fileIDs.count <= FixedMemory.maxSources
            else { continue }
            let positions = anchors.compactMap { key -> Int? in
                guard let number = Int(key), number >= 0, String(number) == key,
                      let index = indices[number], messages.indices.contains(index) else { return nil }
                return index
            }
            guard positions.count == anchors.count else { continue }
            let item = FixedMemory(id: id, kind: kind, text: text,
                sourceMessageIds: positions.map { messages[$0].id }, sourceFileIds: fileIDs,
                sourceSpanId: row["sourceSpanId"] as? String, enabled: enabled, edited: edited, updatedAt: stamp)
            guard item.valid, !entries.contains(where: { $0.id == id || $0.sharesSource(with: item) }),
                  activeLength + item.activeLength <= FixedMemory.maxActive else { continue }
            if kind == .rule {
                let files = positions.flatMap { messages[$0].files }.filter { fileIDs.contains($0.id) }
                guard positions.allSatisfy({ messages[$0].role == .user }), files.count == fileIDs.count,
                      Set(files.map(\.id)) == Set(fileIDs) else { continue }
            } else if kind == .summary {
                guard messages[positions[0]].role == .user, messages[positions[1]].role == .assistant else { continue }
            }
            if item.removed {
                guard removed < FixedMemory.maxRemoved else { continue }
                removed += 1
            } else if entries.count - removed >= FixedMemory.maxVisible { continue }
            activeLength += item.activeLength
            entries.append(item)
        }
        // This is an authoritative snapshot. Even one malformed source must not
        // silently remove a valid pin from the destination during an incremental merge.
        guard entries.count == raw.count,
              let stamp = integer(source["nuwa_fixed_memories_updated_at"], max: lastDateMS)
                ?? entries.map(\.updatedAt).max(), stamp > 0 else { return }
        session.fixedMemories = entries
        session.fixedMemoriesUpdatedAt = stamp
    }

    /// 校验候选压缩跨度在给定消息树中的拓扑合法性：必须从 `endMessageId` 沿 `parentId` 严格按 `assistant -> user` 交替回溯 `coveredRounds * 2` 步恰好抵达 `startMessageId`，且各启用中的跨度覆盖节点互不重叠。
    private static func valid(_ spans: [CompactionSpan], messages: [ChatMessage],
                              preserving existing: [CompactionSpan] = []) -> [CompactionSpan] {
        guard !spans.isEmpty else { return [] }
        let nodes = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard nodes.count == messages.count else { return [] }
        var seen = Set(existing.map(\.id))
        var occupied = Set<UUID>()
        func path(_ span: CompactionSpan) -> Set<UUID>? {
            guard span.coveredRounds > 0, span.coveredRounds <= messages.count / 2 else { return nil }
            var cursor: UUID? = span.endMessageId
            var ids = Set<UUID>()
            for i in 0..<(span.coveredRounds * 2) {
                guard let id = cursor, let node = nodes[id], ids.insert(id).inserted,
                      node.role == (i.isMultiple(of: 2) ? .assistant : .user) else { return nil }
                if i == span.coveredRounds * 2 - 1 && id != span.startMessageId { return nil }
                cursor = node.parentId
            }
            return ids
        }
        for span in existing {
            if let ids = path(span) { occupied.formUnion(ids) }
        }
        var result: [CompactionSpan] = []
        for span in spans {
            guard !seen.contains(span.id), !span.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let ids = path(span), ids.isDisjoint(with: occupied) || span.disabled == true else { continue }
            seen.insert(span.id)
            if span.disabled != true { occupied.formUnion(ids) }
            result.append(span)
        }
        return result
    }
}
