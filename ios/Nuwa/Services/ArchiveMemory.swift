import CoreFoundation
import Foundation

/// Nuwa v3 stores anchors as decimal wire message numbers, never local UUIDs
/// or array offsets. An invalid span cannot invalidate the conversation.
enum ArchiveMemory {
    private static let lastDateMS: Int64 = 253_402_300_799_999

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

    static func restore(_ source: [String: Any], into session: inout ChatSession, indices: [Int: Int]) {
        session.archiveAutoCompact = boolean(source["nuwa_auto_compact"])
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
                createdAt: createdAt, updatedAt: createdAt, archiveID: rawID, archiveCreatedAtMS: stamp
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

    static func encode(_ session: ChatSession, numbers: [UUID: Int], into object: inout [String: Any]) {
        object["nuwa_auto_compact"] = session.autoCompact ?? session.archiveAutoCompact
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
            return data
        }
        if let updated = session.compactionsUpdatedAt {
            object["nuwa_compactions_updated_at"] = millis(updated, fallback: session.archiveCompactionsUpdatedAtMS)
        }
    }

    static func merge(_ incoming: ChatSession, remap: [UUID: UUID], into local: inout ChatSession) {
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
                                  updatedAt: span.updatedAt, archiveID: span.archiveID, archiveCreatedAtMS: span.archiveCreatedAtMS)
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
