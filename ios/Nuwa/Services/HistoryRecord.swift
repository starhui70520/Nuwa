import Foundation

/// The original ISO-8601 strategy is part of the on-disk format. Keep its
/// whole-second fields readable by older builds, plus optional exact instants.
/// Legacy rows (or a row edited by an older build) remain authoritative to
/// the second. A supplemental instant must agree with that second.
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
