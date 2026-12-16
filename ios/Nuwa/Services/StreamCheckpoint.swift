import Foundation

enum StreamCheckpoint {
    /// Transfer only the received reply. The current tree still owns its links.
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
