import Foundation

/// A narrow reader for the unescaped metadata-only JSON emitted by the writer.
/// Other shapes go through the full ChatSession decoder, including older
/// records, escaped titles, extra fields, duplicates and any ambiguous input.
enum SessionCatalogDecoder {
    static func decode(_ data: Data) -> ChatSession? {
        // Keep oversized, potentially damaged blobs on the standard decoder.
        guard data.count < 512 * 1024 else { return nil }
        return data.withUnsafeBytes { raw in
            var reader = Reader(bytes: raw.bindMemory(to: UInt8.self))
            return reader.session()
        }
    }

    private struct Reader {
        let bytes: UnsafeBufferPointer<UInt8>
        var index = 0
        private static let iso = Date.ISO8601FormatStyle()

        mutating func session() -> ChatSession? {
            var id: UUID?, root: UUID?, title: String?
            var created: String?, updated: String?, pinnedAt: String?
            var pinned: Bool?
            var emptyMessages = false
            guard consume("{") else { return nil }
            repeat {
                guard let key = string(), consume(":") else { return nil }
                switch key {
                case "id":
                    guard id == nil, let value = uuid() else { return nil }
                    id = value
                case "rootMessageId":
                    guard root == nil, let value = uuid() else { return nil }
                    root = value
                case "title":
                    guard title == nil, let value = string() else { return nil }
                    title = value
                case "messages":
                    guard !emptyMessages, consume("[]") else { return nil }
                    emptyMessages = true
                case "createdAt":
                    guard created == nil, let value = string() else { return nil }
                    created = value
                case "updatedAt":
                    guard updated == nil, let value = string() else { return nil }
                    updated = value
                case "pinnedAt":
                    guard pinnedAt == nil, let value = string() else { return nil }
                    pinnedAt = value
                case "isPinned":
                    guard pinned == nil else { return nil }
                    if consume("true") { pinned = true }
                    else if consume("false") { pinned = false }
                    else { return nil }
                default:
                    return nil
                }
            } while consume(",")
            guard consume("}"), index == bytes.count, emptyMessages,
                  let id, let title, let pinned, let created, let updated,
                  let start = date(created),
                  let end = created.utf8.elementsEqual(updated.utf8) ? start : date(updated)
            else { return nil }
            let pin = pinnedAt.flatMap(date)
            // The convenience initializer supplies a default pin date, while
            // Codable keeps an absent date nil. Leave old records to Codable.
            guard pinnedAt == nil || pin != nil, !pinned || pin != nil else { return nil }
            return ChatSession(
                id: id, title: title, rootMessageId: root, createdAt: start, updatedAt: end,
                isPinned: pinned, pinnedAt: pin
            ).metadataOnly
        }

        private func date(_ text: String) -> Date? {
            // Only whole-second UTC dates that round-trip exactly. Leave
            // historical calendars and alternate ISO representations to Codable.
            guard text.utf8.count == 20, text.hasSuffix("Z"),
                  let value = try? Self.iso.parse(text), value.timeIntervalSince1970 >= 0,
                  Self.iso.format(value).utf8.elementsEqual(text.utf8)
            else { return nil }
            return value
        }

        private mutating func uuid() -> UUID? {
            guard let text = string(), text.utf8.count == 36 else { return nil }
            return UUID(uuidString: text)
        }

        private mutating func consume(_ token: StaticString) -> Bool {
            guard token.withUTF8Buffer({ bytes[index...].starts(with: $0) }) else { return false }
            index += token.utf8CodeUnitCount
            return true
        }

        private mutating func string() -> String? {
            guard consume("\"") else { return nil }
            let start = index
            while index < bytes.count {
                let b = bytes[index]
                if b == UInt8(ascii: "\"") {
                    let value = bytes[start..<index]
                    index += 1
                    // String(decoding:) repairs invalid UTF-8. An altered
                    // byte sequence must instead follow normal recovery.
                    let text = String(decoding: value, as: UTF8.self)
                    return text.utf8.elementsEqual(value) ? text : nil
                }
                guard b >= 0x20, b != UInt8(ascii: "\\") else { return nil }
                index += 1
            }
            return nil
        }
    }
}
