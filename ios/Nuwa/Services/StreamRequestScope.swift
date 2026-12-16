import CryptoKit
import Foundation

/// State belongs to one logical send. Never persist request bodies, digests or
/// file positions, and never share them with a new send or synthesis pass.
final class StreamRequestScope: Sendable {
    enum Option: Hashable, Sendable { case usage, geminiThinking, geminiSearch }

    private struct State {
        var sent = Set<Data>()
        var history: Set<StreamImageSelection.Position>?
        var rejected = Set<Option>()
        var canDropExtendedFields = false
    }
    private let state = LockedState { State() }

    func beginImages() -> StreamImageSelection {
        StreamImageSelection(allowed: state.withLock { $0.history })
    }

    var historyImageCount: Int? { state.withLock { $0.history?.count } }
    func allows(_ option: Option) -> Bool { state.withLock { !$0.rejected.contains(option) } }
    func reject(_ option: Option) { state.withLock { _ = $0.rejected.insert(option) } }

    /// The most recent request may already have omitted these fields, even if
    /// its input settings still enable them (e.g. a nested compatibility retry).
    var canDropExtendedFields: Bool? {
        state.withLock { $0.sent.isEmpty ? nil : $0.canDropExtendedFields }
    }

    func encode(
        _ body: [String: Any], images: StreamImageSelection, canDropExtendedFields: Bool
    ) throws -> Data {
        let encoded = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let digest = Data(SHA256.hash(data: encoded))
        let selected = images.sent
        try state.withLock { value in
            guard value.history.map({ selected.isSubset(of: $0) }) ?? true,
                  value.sent.insert(digest).inserted else {
                throw AIClientError.streamError("模型服务拒绝了当前请求，已停止自动重发。")
            }
            value.history = selected
            value.canDropExtendedFields = canDropExtendedFields
        }
        return encoded
    }
}

/// A fresh selection is built synchronously for each candidate request. Original
/// positions distinguish duplicate occurrences and stay stable when the wire
/// format, remote file ID, reminders or omission of another block changes.
final class StreamImageSelection {
    struct Position: Hashable, Sendable {
        let item: Int
        let offset: Int
        let id: String
    }

    private let allowed: Set<Position>?
    private(set) var sent = Set<Position>()
    init(allowed: Set<Position>?) { self.allowed = allowed }

    struct Turn {
        fileprivate let images: StreamImageSelection
        fileprivate let item: Int

        func allows(_ file: FileAttachment, at offset: Int) -> Bool {
            images.allows(Position(item: item, offset: offset, id: file.id))
        }

        func included(_ file: FileAttachment, at offset: Int) {
            images.sent.insert(Position(item: item, offset: offset, id: file.id))
        }
    }

    func turn(_ item: Int) -> Turn { Turn(images: self, item: item) }

    private func allows(_ position: Position) -> Bool {
        allowed?.contains(position) ?? true
    }

    /// The current turn has already been validated in full. Only history is
    /// trimmed. The mapping indexes the untrimmed blocks, while subsequent
    /// server errors are resolved against the final, compacted payload.
    func limitAnthropicHistory(
        _ messages: inout [[String: Any]], positions: [Int: [Int: Position]], budget: Int
    ) {
        var remaining = max(0, budget)
        for index in positions.keys.sorted(by: >) {
            guard let slots = positions[index], let blocks = messages[index]["content"] as? [[String: Any]] else { continue }
            var kept = [[String: Any]]()
            for offset in blocks.indices.reversed() {
                let block = blocks[offset]
                if block["type"] as? String == "image" {
                    guard remaining > 0, let slot = slots[offset], allows(slot) else { continue }
                    remaining -= 1
                    sent.insert(slot)
                }
                kept.append(block)
            }
            if kept.count != blocks.count {
                kept.reverse()
                messages[index]["content"] = kept.isEmpty ? [["type": "text", "text": "[图片]"]] : kept
            }
        }
    }
}
