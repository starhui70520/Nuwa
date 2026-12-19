import Foundation
import SQLite3

/// 模块职责：为 30 万级超大规模会话压测（XCUITest Scale Stress）提供基于设备单调运行时间（`systemUptime`）的启动耗时追踪器与隔离 SQLite 历史/全文检索数据播种与完整性核验工具。
/// 调用链与依赖：上游由应用启动压测分支、`ChatStore` 冷启动追踪及 `StudioScaleFixture` 调用；下游依赖 `ChatHistoryPersistence`、`SearchIndexStore` 与 `SQLite3`。
/// 核心约束：
/// 1. 严格隔离真实用户库：`prepareIfNeeded` 强制校验目标路径等于带测试运行 `UUID` 的临时 `storeURL`，且播种批次通过独立一次性 `ChatHistoryPersistence()` 写入，严禁触碰线上实例或真实用户数据库。
/// 2. 冷重开（`-NUWA_SCALE_REOPEN`）禁止补种或静默修复：文件缺失或 `session_catalog` / `sessions` JSON 载荷 / `nuwa_search_index.sqlite3` 行数不一致时直接抛出错误。

/// 基于设备单调时钟（毫秒级 `systemUptime`）记录冷启动各阶段耗时与目录解码工作线程数的诊断追踪器。
struct ScaleStartupTrace: Sendable {
    private let enqueuedAt: Int
    private var last: Int
    private var phases: [String] = []
    var catalogWorkers = 1

    /// 捕获入队起始单调毫秒时间戳。
    init() {
        let now = Int(ProcessInfo.processInfo.systemUptime * 1000)
        enqueuedAt = now
        last = now
    }

    /// 标记指定启动阶段完成并记录距上一阶段的毫秒差值。
    mutating func finish(_ phase: String) {
        let now = Int(ProcessInfo.processInfo.systemUptime * 1000)
        phases.append("\(phase)_ms=\(now - last)")
        last = now
    }

    /// 输出供外部 UI 测试运行器解析的空格分隔阶段耗时摘要字符串。
    var summary: String {
        (["\(enqueuedAt)", "\(last)"] + phases + ["catalog_workers=\(catalogWorkers)"]).joined(separator: " ")
    }
}

/// 30 万会话规模的历史数据库与搜索倒排索引隔离压测夹具（支持稀疏基线与全量稠密 `-NUWA_SCALE_DENSE` 两种数据分布）。
enum ScaleHistoryFixture {
    static let isDense = ProcessInfo.processInfo.arguments.contains("-NUWA_SCALE_DENSE")
    static let storeURL: URL? = {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-NUWA_UI_TEST_STRESS"),
              let key = args.firstIndex(of: "-NUWA_SCALE_RUN"),
              args.indices.contains(key + 1),
              let run = UUID(uuidString: args[key + 1])
        else { return nil }
#if NUWA_STUDIO_LAB
        guard args.contains("-NUWA_STUDIO_LAB"), !isDense else { return nil }
        let prefix = "Nuwa-Scale-Studio"
#else
        let prefix = isDense ? "Nuwa-Scale-Dense" : "Nuwa-Scale"
#endif
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(run.uuidString)", isDirectory: true)
            .appendingPathComponent("sessions.json")
    }()

    static let sessionCount = 300_000
    private static let messagesPerChat = isDense ? 2 : 100
    private static let chatStride = isDense ? 1 : 100

    /// Baseline spreads 3,000 complete 100-message chats among 297,000 title-only
    /// records. Dense uses 300,000 complete user/assistant pairs in its own database.
    static func prepareIfNeeded(at url: URL, phase: ((String) -> Void)? = nil) throws {
        guard url == storeURL else { throw CocoaError(.fileWriteNoPermission) }
        let main = url.deletingPathExtension().appendingPathExtension("sqlite3")
        let start = ProcessInfo.processInfo.systemUptime
        if !FileManager.default.fileExists(atPath: main.path) {
            guard !ProcessInfo.processInfo.arguments.contains("-NUWA_SCALE_REOPEN") else {
                throw CocoaError(.fileReadNoSuchFile)
            }
#if NUWA_STUDIO_LAB
            try StudioScaleFixture.seedHistory(at: url)
#else
            try seed(at: url)
#endif
            print("[NUWA_SCALE] seed_ms=\(Int((ProcessInfo.processInfo.systemUptime - start) * 1000))")
        }
        phase?("seed")
        try verifyCounts(main: main)
        phase?("verify")
    }

    /// 按 5,000 会话一批在 `autoreleasepool` 中生成 300,000 条压测会话（含锚点检索词）并同步构建增量 FTS 索引。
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
                            if i == 299_999 && j == messagesPerChat - 1 {
                                text = "归档星图 997534128"
                            } else if i == 99_999 && j == messagesPerChat - 1 {
                                text = "海岛航线 884219756"
                            } else if isDense && j == 0 {
                                // A shared body-only term, outside the numeric title range.
                                text = "核验 781260 条目 \(i)"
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
                let full = isDense ? batch : batch.filter { !$0.messages.isEmpty }
                guard try index.indexSessionsIncrementalSync(full) == full.count * (messagesPerChat + 1) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
    }

    /// 直接以只读 SQLite 连接交叉核验主库 `session_catalog`、`sessions` JSON 消息数组及搜索索引库行数完整性。
    private static func verifyCounts(main: URL) throws {
        let index = main.deletingLastPathComponent().appendingPathComponent("nuwa_search_index.sqlite3")
#if NUWA_STUDIO_LAB
        let fullChats = StudioScaleFixture.fullChats
        let perChat = 2
        let marker = "NUWA_STUDIO_SEED"
#else
        let fullChats = sessionCount / chatStride
        let perChat = messagesPerChat
        let marker = "NUWA_SCALE"
#endif
        let bodies = fullChats * perChat
        // An intact index can outlive a missing body. Check the actual arrays, the
        // first and last roles, and the number of title-only rows on both launches.
        let payloads = """
            SELECT CASE WHEN count(*) = \(sessionCount)
              AND sum(CASE WHEN json_array_length(CAST(payload AS TEXT), '$.messages') = 0
                AND json_type(CAST(payload AS TEXT), '$.messages') = 'array' THEN 1 ELSE 0 END)
                = \(sessionCount - fullChats)
              AND sum(CASE WHEN json_array_length(CAST(payload AS TEXT), '$.messages') = \(perChat)
                AND json_extract(CAST(payload AS TEXT), '$.messages[0].role') = 'user'
                AND json_extract(CAST(payload AS TEXT), '$.messages[\(perChat - 1)].role') = 'assistant'
                THEN 1 ELSE 0 END) = \(fullChats) THEN 1 ELSE 0 END
            FROM sessions
            """
        guard try count("SELECT count(*) FROM session_catalog", in: main) == sessionCount,
              try count(payloads, in: main) == 1,
              try count("SELECT count(*) FROM indexed_sessions WHERE message_count = \(perChat)", in: index) == fullChats,
              try count("SELECT count(*) FROM search_docs WHERE role <> 0 AND active = 1", in: index) == bodies
        else { throw CocoaError(.fileReadCorruptFile) }
        print("[\(marker)] catalog=\(sessionCount) full_chats=\(fullChats) indexed_messages=\(bodies)")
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
