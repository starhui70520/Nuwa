import Foundation

/// A provider may put the first characters in block_start, before any deltas.
/// The persisted plain-text fields and the visible blocks must both include them.
struct ReplyTextBuffer {
    var content: String
    var reasoning: String

    mutating func begin(_ block: ReplyBlock) {
        switch block {
        case .text(_, let value, _, _): content += value
        case .thinking(_, let value, _, _, _, _): reasoning += value
        default: break
        }
    }
}

struct TimelineReplyState: Equatable {
    let alwaysExpandThinking: Bool
    let extractingMemoryCharacterId: String?
    let invocations: [CharacterInvocationRecord]
}
