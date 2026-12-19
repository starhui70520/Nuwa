/// 模块职责：提供向前/向后兼容的会话 SQLite 落盘序列化包装器（`HistoryRecord`），在保持原有整秒级 ISO-8601 字段可被旧版读取的同时，通过可选扩展键 `nuwaPreciseDates` 无损保存并恢复亚秒级精确时间戳。
/// 调用链与依赖：由 `ChatHistoryPersistence` 与 `ArchiveImportStaging` 在编码/解码 `ChatSession` JSON Blob 时统一使用。
/// 核心约束与不变量：主字段整秒级 ISO-8601 时间始终作为权威基准（若某行曾被不支持亚秒扩展的旧版本编辑修改了秒值，`restored` 校验 `exact.rounded(.down)` 不再与主字段整秒一致时必须以主字段为准忽略陈旧的补充小数秒）；所有消息时间戳全为整秒时完全省略 `nuwaPreciseDates` 字段以节省存储空间。

import Foundation

/// 兼容旧版整秒 ISO-8601 JSON 格式并附加亚秒级精度时间戳的 `ChatSession` 持久化编码包装结构。
struct HistoryRecord: Codable {
    let session: ChatSession

    private enum Keys: String, CodingKey { case nuwaPreciseDates }

    private struct Instants: Codable {
        let created: Double?
        let updated: Double?
        let pinned: Double?
        let messages: [Double]?

        init(_ session: ChatSession) {
            created = Self.precise(session.createdAt)
            updated = Self.precise(session.updatedAt)
            pinned = session.pinnedAt.flatMap(Self.precise)
            messages = session.messages.contains { Self.precise($0.createdAt) != nil }
                ? session.messages.map { $0.createdAt.timeIntervalSinceReferenceDate } : nil
        }

        var isEmpty: Bool { created == nil && updated == nil && pinned == nil && messages == nil }

        private static func precise(_ date: Date) -> Double? {
            let value = date.timeIntervalSinceReferenceDate
            return value.rounded(.down) == value ? nil : value
        }

        private func restored(_ date: Date, _ exact: Double?) -> Date {
            guard let exact, exact.isFinite,
                  date.timeIntervalSinceReferenceDate == exact.rounded(.down) else { return date }
            return Date(timeIntervalSinceReferenceDate: exact)
        }

        func apply(to record: inout ChatSession) {
            record.createdAt = restored(record.createdAt, created)
            record.updatedAt = restored(record.updatedAt, updated)
            if let pin = record.pinnedAt { record.pinnedAt = restored(pin, pinned) }
            guard let messages, record.messages.count == messages.count else { return }
            for i in messages.indices {
                record.messages[i].createdAt = restored(record.messages[i].createdAt, messages[i])
            }
        }
    }

    init(_ session: ChatSession) { self.session = session }

    init(from decoder: Decoder) throws {
        var record = try ChatSession(from: decoder)
        let dates = try decoder.container(keyedBy: Keys.self)
        if let exact = try? dates.decode(Instants.self, forKey: .nuwaPreciseDates) { exact.apply(to: &record) }
        session = record
    }

    func encode(to encoder: Encoder) throws {
        try session.encode(to: encoder)
        let instants = Instants(session)
        if !instants.isEmpty {
            var extra = encoder.container(keyedBy: Keys.self)
            try extra.encode(instants, forKey: .nuwaPreciseDates)
        }
    }
}
