import Foundation

/// 模块职责：针对本机写入器生成的无转义、仅含元数据的轻量 `session_catalog` JSON 记录提供零拷贝快速字节扫描解码器。
/// 调用链与依赖：上游由 `ChatHistoryPersistence` 在冷启动批量读取会话目录时优先调用；不满足严格格式约束的记录返回 `nil` 并自动回退至标准 `Codable` `JSONDecoder`。
/// 核心约束：
/// 1. 严格精确往返（Exact Round-Trip）：仅接受 `<512 KiB`、无反斜杠转义、无控制字符、无未知/重复字段、`messages` 必为 `[]` 且整秒 UTC ISO-8601 时间戳可精确格式化还原的记录。
/// 2. 损坏防护：使用 `String(decoding:as:)` 后必须反向比对 UTF-8 字节序列相等，拒绝被静默替换为 `U+FFFD` 的损坏字节流，交由常规恢复路径处理。
enum SessionCatalogDecoder {
    /// 尝试以快速字节扫描方式将目录 JSON 解码为仅含元数据的 `ChatSession`；任何歧义、转义或历史兼容结构均返回 `nil`。
    static func decode(_ data: Data) -> ChatSession? {
        // Keep oversized, potentially damaged blobs on the standard decoder.
        guard data.count < 512 * 1024 else { return nil }
        return data.withUnsafeBytes { raw in
            var reader = Reader(bytes: raw.bindMemory(to: UInt8.self))
            return reader.session()
        }
    }

    /// 基于 `UnsafeBufferPointer<UInt8>` 游标的无分配顺序 JSON 语法扫描器。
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
