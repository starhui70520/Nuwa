#if NUWA_STUDIO_LAB
import Foundation

/// 模块职责：专供 `NUWA_STUDIO_LAB` 独立测试构建使用的 30 万会话 + 角色工坊混合规模压测数据播种夹具。
/// 调用链与依赖：在 `NUWA_STUDIO_LAB` 编译宏下由 `KnowledgeDatabase` 与 `ScaleHistoryFixture` 调用；依赖 `ChatHistoryPersistence`、`SearchIndexStore` 与 `LockedState`。
/// 核心约束：通过带测试运行 `UUID` 的独立临时目录将主会话库、全文搜索索引与 `studio.sqlite3` 知识库绑定在同一沙盒路径下，验证跨单次进程冷重启后的项目归属分流、置顶排序与单角色最近会话路由准确性。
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

    /// 按每 10 条包含 8 条项目对话、1 条独立角色私聊与 1 条普通对话的比例分批播种 30 万条会话及增量搜索索引。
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
