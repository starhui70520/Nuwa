import Foundation

/// 模块职责：定义流式回复块起始文本同步缓冲器（`ReplyTextBuffer`）与时间线单条回复的轻量级派生视图状态（`TimelineReplyState`）。
/// 调用链与依赖：上游由 `ChatStore` 流式帧折叠逻辑及 `ChatTimeline` 消息行渲染读取；依赖 `ReplyBlock` 与 `CharacterInvocationRecord`。
/// 核心约束：部分服务商（如 Anthropic 兼容网关）会在 `content_block_start` 事件内直接携带首段字符而非仅通过后续 `delta` 下发，`ReplyTextBuffer.begin` 确保落盘纯文本字段（`content` / `reasoning`）与可见 UI 块严格对齐、不丢首字。

/// 流式回复正文与思考链纯文本累积缓冲器。
struct ReplyTextBuffer {
    var content: String
    var reasoning: String

    /// 在收到新的 `ReplyBlock` 起始事件时，将其自带的初始正文或初始思考文本同步追加到纯文本缓冲。
    mutating func begin(_ block: ReplyBlock) {
        switch block {
        case .text(_, let value, _, _): content += value
        case .thinking(_, let value, _, _, _, _): reasoning += value
        default: break
        }
    }
}

/// 传递给聊天时间线单条助手消息的等值可比较状态快照，减少无关全局状态变化触发整表重绘。
struct TimelineReplyState: Equatable {
    let alwaysExpandThinking: Bool
    let extractingMemoryCharacterId: String?
    let invocations: [CharacterInvocationRecord]
}
