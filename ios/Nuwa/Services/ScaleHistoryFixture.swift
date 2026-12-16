import Foundation
import SQLite3

/// Monotonic phase boundaries for the isolated scale fixture. The app and its
/// UI-test runner share device uptime, so the runner can measure launch overhead
/// without treating it as part of SQLite loading.
struct ScaleStartupTrace: Sendable {
    private let enqueuedAt: Int
    private var last: Int
    private var phases: [String] = []
    var catalogWorkers = 1

    init() {
        let now = Int(ProcessInfo.processInfo.systemUptime * 1000)
        enqueuedAt = now
        last = now
    }

    mutating func finish(_ phase: String) {
        let now = Int(ProcessInfo.processInfo.systemUptime * 1000)
        phases.append("\(phase)_ms=\(now - last)")
        last = now
    }

    var summary: String {
        (["\(enqueuedAt)", "\(last)"] + phases + ["catalog_workers=\(catalogWorkers)"]).joined(separator: " ")
    }
}

/// Each XCUITest run has an isolated directory. A cold launch uses the same UUID.
enum ScaleHistoryFixture {
    static let storeURL: URL? = {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-NUWA_UI_TEST_STRESS"),
              let key = args.firstIndex(of: "-NUWA_SCALE_RUN"),
              args.indices.contains(key + 1),
              let run = UUID(uuidString: args[key + 1])
        else { return nil }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("Nuwa-Scale-\(run.uuidString)", isDirectory: true)
            .appendingPathComponent("sessions.json")
    }()

    static let sessionCount = 300_000
    private static let messagesPerChat = 100
    private static let chatStride = 100

    /// 297,000 title-only records + 3,000 complete conversations (300,000 messages).
    /// The latter are distributed across the whole catalog, not concentrated at the head.
    static func prepareIfNeeded(at url: URL, phase: ((String) -> Void)? = nil) throws {
        guard url == storeURL else { throw CocoaError(.fileWriteNoPermission) }
        let main = url.deletingPathExtension().appendingPathExtension("sqlite3")
        let start = ProcessInfo.processInfo.systemUptime
        if !FileManager.default.fileExists(atPath: main.path) {
            guard !ProcessInfo.processInfo.arguments.contains("-NUWA_SCALE_REOPEN") else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            try seed(at: url)
            print("[NUWA_SCALE] seed_ms=\(Int((ProcessInfo.processInfo.systemUptime - start) * 1000))")
        }
        phase?("seed")
        try verifyCounts(main: main)
        phase?("verify")
    }

    private static func seed(at url: URL) throws {
        let index = SearchIndexStore(legacyURL: url)
        let epoch = Date(timeIntervalSince1970: 1_730_000_000)
        _ = try ChatHistoryPersistence().load(legacyURL: url)
        let batchSize = 5_000
        for low in stride(from: 0, to: sessionCount, by: batchSize) {
            try autoreleasepool {
                var batch: [ChatSession] = []
                batch.reserveCapacity(batchSize)
                for i in low..<min(low + batchSize, sessionCount) {
                    let date = epoch.addingTimeInterval(-Double(i))
                    var chat = ChatSession(title: "Atlas \(i)", createdAt: date, updatedAt: date)
                    if (i + 1).isMultiple(of: chatStride) {
                        chat.messages.reserveCapacity(messagesPerChat)
                        for j in 0..<messagesPerChat {
                            let text: String
                            if i == 299_999 && j == 99 {
                                text = "归档星图 997534128"
                            } else if i == 99_999 && j == 99 {
                                text = "海岛航线 884219756"
                            } else {
                                text = j.isMultiple(of: 2) ? "检查章节 \(j / 2)" : "记录 \(i) 的历史剧情"
                            }
                            chat.messages.append(ChatMessage(
                                role: j.isMultiple(of: 2) ? .user : .assistant, content: text,
                                createdAt: date.addingTimeInterval(Double(j - messagesPerChat))
                            ))
                        }
                        chat.ensureTreeNormalized()
                    }
                    batch.append(chat)
                }
                // A new writer has no previous revisions to delete. Never run fixture
                // batches through the live persistence instance or the user database.
                try ChatHistoryPersistence().save(batch, revisions: [:], legacyURL: url)
                let full = batch.filter { !$0.messages.isEmpty }
                guard try index.indexSessionsIncrementalSync(full) == full.count * (messagesPerChat + 1) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
    }

    private static func verifyCounts(main: URL) throws {
        let index = main.deletingLastPathComponent().appendingPathComponent("nuwa_search_index.sqlite3")
        let bodies = sessionCount / chatStride * messagesPerChat
        guard try count("SELECT count(*) FROM session_catalog", in: main) == sessionCount,
              try count("SELECT count(*) FROM sessions", in: main) == sessionCount,
              try count("SELECT count(*) FROM search_docs WHERE role <> 0 AND active = 1", in: index) == bodies
        else { throw CocoaError(.fileReadCorruptFile) }
        print("[NUWA_SCALE] catalog=\(sessionCount) full_chats=\(sessionCount / chatStride) indexed_messages=\(bodies)")
    }

    private static func count(_ sql: String, in url: URL) throws -> Int {
        var db: OpaquePointer?
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(db)
        }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
        return Int(sqlite3_column_int64(statement, 0))
    }
}
