import CryptoKit
import Foundation

/// 模块职责：隔离单次逻辑发送周期内的兼容性重试请求指纹去重、可选协议字段拒绝记忆及多轮历史图片裁剪单调收敛状态。
/// 调用链与依赖：由 `StreamRecovery` 独占持有并注入 `AIClient.StreamParams.requestScope`；依赖 `CryptoKit`（SHA-256）、`LockedState` 与 `FileAttachment`。
/// 核心约束：
/// 1. 严禁跨发送共享或持久化：所有请求体 SHA-256 摘要与图片位置集合仅存活于单次发送生命周期内。
/// 2. 严格防死循环重发：`encode` 对排序键序列化后的请求体计算 SHA-256，若与本轮已发摘要重复或历史图片集合未呈子集单调收缩，立即抛出错误终止自动重发。

/// 单次逻辑发送的线程安全重试作用域（请求去重 + 历史图片子集收敛 + 协议特性降级标记）。
final class StreamRequestScope: Sendable {
    /// 可在嵌套兼容性重试中被标记为当前请求不支持的协议可选项。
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

    /// 将请求字典按排序键编码为 JSON `Data`，校验历史图片集合单调不增且请求 SHA-256 未曾发送后登记本次状态。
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

/// 单次候选请求构建期间同步使用的历史图片位置追踪与配额裁剪器（以稳定的 `(消息下标, 附件偏移, 附件ID)` 三元组标识同一图片出现位置）。
final class StreamImageSelection {
    /// 历史图片在原始未裁剪对话序列中的稳定坐标。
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

    /// 按给定的图片数量上限（`budget`）从近到远保留 Anthropic 消息列表中的历史图片块，超限或已被拒的图片自动剔除（全被剔除时回退 `"[图片]"` 占位文本）。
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
