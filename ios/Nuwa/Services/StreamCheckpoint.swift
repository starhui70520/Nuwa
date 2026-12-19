import Foundation

/// 模块职责：在流式回复周期性落盘检查点中，将已收到的最新助手回复正文无损叠加到会话树快照上。
/// 调用链与依赖：上游由 `ChatStore` 流式落盘检查点机制调用；依赖 `ChatSession` 与 `ChatMessage`。
/// 核心约束：仅覆盖目标会话中仍处于 `isStreaming == true` 状态的目标助手消息内容，严格保留当前内存中会话树最新的 `parentId` 与 `selectedChildId` 拓扑链接，避免后台快照覆盖期间发生的树指针变更。
enum StreamCheckpoint {
    /// 将流式接收中的助手消息最新状态合并入会话快照数组，保留原消息树父子链接并返回发生更新的会话 ID 集合。
    static func overlay(
        _ source: [ChatSession], sessionID: UUID, assistantID: UUID, reply: ChatMessage
    ) -> (sessions: [ChatSession], checkpointed: Set<UUID>) {
        guard reply.id == assistantID, reply.role == .assistant,
              let i = source.firstIndex(where: { $0.id == sessionID }),
              let j = source[i].messages.firstIndex(where: { $0.id == assistantID && $0.isStreaming })
        else { return (source, []) }
        var snapshot = source
        var full = reply
        full.parentId = source[i].messages[j].parentId
        full.selectedChildId = source[i].messages[j].selectedChildId
        snapshot[i].messages[j] = full
        return (snapshot, [sessionID])
    }
}
