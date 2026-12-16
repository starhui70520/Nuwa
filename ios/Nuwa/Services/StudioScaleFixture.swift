#if NUWA_STUDIO_LAB
import Foundation

/// Compiled only by the separate Test Lab build. Independent UUID directories
/// keep sessions, FTS and Studio together across exactly one process restart.
enum StudioScaleFixture {
    static let knowledgeURL: URL = {
        guard let url = ScaleHistoryFixture.storeURL else {
            preconditionFailure("Studio Test Lab requires an isolated scale run")
        }
        return url.deletingLastPathComponent().appendingPathComponent("studio.sqlite3")
    }()
    static let bindingReadMS = LockedState { -1 }
    static let characterID = "00000000-0000-4000-9000-000000000000"
    static let fullChats = 20_001

    static func projectID(_ group: Int) -> String {
        String(format: "00000000-0000-4000-A000-%012X", UInt32(group))
    }

    /// Every ten rows contain eight project conversations (the first a role
    /// chat), one standalone role chat and one ordinary chat. Old pins precede
    /// newer chats in the catalog, but must not win the character route.
    static func seedHistory(at url: URL) throws {
        guard url == ScaleHistoryFixture.storeURL else { throw CocoaError(.fileWriteNoPermission) }
        let index = SearchIndexStore(legacyURL: url)
        let epoch = Date(timeIntervalSince1970: 1_730_000_000)
        _ = try ChatHistoryPersistence().load(legacyURL: url)
        for low in stride(from: 0, to: ScaleHistoryFixture.sessionCount, by: 5_000) {
            try autoreleasepool {
                var batch: [ChatSession] = []
                batch.reserveCapacity(5_000)
                for i in low..<(low + 5_000) {
                    let date = epoch.addingTimeInterval(-Double(i))
                    let pin = i.isMultiple(of: 241) && i % 10 != 9
                    let key = String(format: "00000000-0000-4000-8000-%012X", UInt32(i))
                    guard let id = UUID(uuidString: key) else { throw CocoaError(.fileWriteUnknown) }
                    var chat = ChatSession(id: id, title: "Atlas \(i)", createdAt: date, updatedAt: date,
                                           isPinned: pin, pinnedAt: pin ? epoch.addingTimeInterval(Double(i)) : nil)
                    // Only the interactive prefix and the deep, body-only search
                    // target need full pairs. The other payloads are title-only.
                    if i < fullChats - 1 || i == 299_990 {
                        let text = i == 299_990 ? "Reply 299990 895731402" : "Reply \(i)"
                        chat.messages = [
                            ChatMessage(role: .user, content: "Question \(i)", createdAt: date.addingTimeInterval(-1)),
                            ChatMessage(role: .assistant, content: text, createdAt: date)
                        ]
                        chat.ensureTreeNormalized()
                    }
                    batch.append(chat)
                }
                // Fresh writer per batch to avoid deleting earlier revisions.
                try ChatHistoryPersistence().save(batch, revisions: [:], legacyURL: url)
                let full = batch.filter { !$0.messages.isEmpty }
                if !full.isEmpty, try index.indexSessionsIncrementalSync(full) != full.count * 3 {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
    }
}
#endif
