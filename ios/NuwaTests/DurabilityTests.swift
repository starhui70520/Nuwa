//
//  DurabilityTests.swift
//  NuwaTests
//
//  模块职责：验证会话持久化（SQLite `session_catalog` / `sessions` 与 WAL 检查点）及 ZIP 归档导入器在面对局部数据损坏、
//           旧版 JSON 脏记录与重复 UUID、尾部截断归档及流式半成品崩溃现场时的容错抢救与数据防丢能力。
//  调用链与依赖：DurabilityTests -> ChatHistoryPersistence / SQLite3 / DeepSeekZipExporter / DeepSeekZipImporter。
//  核心约束：
//  1. 单行 `session_catalog` 元数据损坏或混入非法孤儿行不得导致整库加载失败，完整 `sessions` 载荷必须能反向抢救该会话；
//  2. 仅元数据保存（如列表改名）遇到底层载荷已损坏的会话时，绝不能用空消息数组覆盖原始损坏 BLOB，且同事务其他健康会话正常提交；
//  3. 缺失中央目录的截断 ZIP 与局部条目损坏的 V3 ZIP 必须抢救已完整落盘的前序会话；流式 `.streaming` 检查点重开后自动转为 `.stopped` 并完整保留已生成正文与思考链。
//

import XCTest
import SQLite3
@testable import Nuwa

/// SQLite 目录/载荷局部损坏自愈、旧版 JSON 脏数据迁移、残损 ZIP 抢救与 WAL 流式检查点持久性测试套件。
final class DurabilityTests: XCTestCase {
    private var tempDir: URL!

    /// 创建每个用例隔离的临时持久化测试目录。
    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa-durability-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    /// 删除临时持久化测试目录。
    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    /// 构造一问一答且树结构规范化的已完成测试会话。
    private func makeSession(
        id: UUID = UUID(),
        title: String,
        userText: String,
        replyText: String,
        updatedAt: Date = Date()
    ) -> ChatSession {
        let u = ChatMessage(role: .user, content: userText, createdAt: updatedAt.addingTimeInterval(-10))
        let a = ChatMessage(
            parentId: u.id,
            role: .assistant,
            content: replyText,
            blocks: [.text(id: UUID(), text: replyText, citations: [], isTemplate: false)],
            status: .done,
            createdAt: updatedAt
        )
        var s = ChatSession(
            id: id,
            title: title,
            rootMessageId: u.id,
            messages: [u, a],
            createdAt: updatedAt.addingTimeInterval(-10),
            updatedAt: updatedAt
        )
        s.ensureTreeNormalized()
        return s
    }

    /// 直接通过原生 SQLite3 C API 对目标数据库执行原始 SQL 语句，用于向目录表或载荷表注入人工数据损坏。
    private func execSQL(_ sql: String, at dbURL: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "sqlite error \(rc)"
            sqlite3_free(errMsg)
            XCTFail("SQL failed: \(msg)")
        }
    }

    /// 验证 `session_catalog` 存在损坏元数据行与非法 UUID 孤儿行时不会阻断整库读取，且能从完好的 `sessions` 载荷表救回受影响会话。
    func testCorruptedCatalogRowDoesNotFailWholeDatabaseLoad() throws {
        let legacyURL = tempDir.appendingPathComponent("sessions.json")
        let dbURL = tempDir.appendingPathComponent("sessions.sqlite3")
        let s1 = makeSession(title: "健康对话 1", userText: "你好 1", replyText: "回复 1")
        let s2 = makeSession(title: "健康对话 2", userText: "你好 2", replyText: "回复 2")
        let s3 = makeSession(title: "将被破坏目录行", userText: "你好 3", replyText: "回复 3")

        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: legacyURL)
        try writer.save([s1, s2, s3], revisions: [s1.id: 1, s2.id: 1, s3.id: 1], legacyURL: legacyURL)

        // Corrupt s3's metadata in session_catalog AND corrupt a 4th orphan row completely
        try execSQL(
            "UPDATE session_catalog SET metadata = X'DEADBEEF' WHERE id = '\(s3.id.uuidString)';",
            at: dbURL
        )
        try execSQL(
            "INSERT INTO session_catalog (id, metadata) VALUES ('not-a-uuid', X'00010203');",
            at: dbURL
        )

        let reader = ChatHistoryPersistence()
        let loaded = try reader.load(legacyURL: legacyURL)
        let loadedIds = Set(loaded.map(\.id))
        XCTAssertTrue(loadedIds.contains(s1.id))
        XCTAssertTrue(loadedIds.contains(s2.id))
        // s3 should even be rescued from its intact `sessions` payload blob!
        XCTAssertTrue(loadedIds.contains(s3.id))
        XCTAssertEqual(loaded.count, 3)
    }

    /// 验证旧版 `sessions.json` 迁移跳过格式损坏条目，并对重复 UUID 会话按较新的 `updatedAt` 去重保留最新版本。
    func testLegacyJsonMigrationSalvagesCorruptedEntryAndDeduplicatesUUID() throws {
        let legacyURL = tempDir.appendingPathComponent("sessions.json")
        let dupId = UUID()
        let older = makeSession(
            id: dupId,
            title: "旧版本标题",
            userText: "老问",
            replyText: "老答",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let newer = makeSession(
            id: dupId,
            title: "新版本标题",
            userText: "新问",
            replyText: "新答",
            updatedAt: Date(timeIntervalSince1970: 1_700_005_000)
        )
        let healthy = makeSession(title: "独立完好对话", userText: "测试", replyText: "正常")

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let olderObj = try JSONSerialization.jsonObject(with: encoder.encode(older))
        let newerObj = try JSONSerialization.jsonObject(with: encoder.encode(newer))
        let healthyObj = try JSONSerialization.jsonObject(with: encoder.encode(healthy))
        let mixed: [Any] = [olderObj, ["id": "broken-not-uuid", "messages": "invalid"], newerObj, healthyObj]
        try JSONSerialization.data(withJSONObject: mixed).write(to: legacyURL)

        let persistence = ChatHistoryPersistence()
        let loaded = try persistence.load(legacyURL: legacyURL)
        XCTAssertEqual(loaded.count, 2)
        let loadedDup = loaded.first(where: { $0.id == dupId })
        XCTAssertEqual(loadedDup?.title, "新版本标题")
        XCTAssertTrue(loaded.contains(where: { $0.id == healthy.id }))
    }

    /// 验证对底层载荷已损坏的会话执行仅元数据重命名保存时，不会将空消息覆盖进 `sessions.payload`，同时确保同批次健康会话正常落盘。
    func testMetadataOnlySavePreservesCorruptedPayloadAndCommitsHealthySiblings() throws {
        let legacyURL = tempDir.appendingPathComponent("sessions.json")
        let dbURL = tempDir.appendingPathComponent("sessions.sqlite3")
        let corruptTarget = makeSession(title: "待保护会话", userText: "重要文本", replyText: "重要回复")
        let sibling = makeSession(title: "同事务健康会话", userText: "问", replyText: "答")

        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: legacyURL)
        try writer.save(
            [corruptTarget, sibling],
            revisions: [corruptTarget.id: 1, sibling.id: 1],
            legacyURL: legacyURL
        )

        // Corrupt `corruptTarget`'s blob in `sessions`
        try execSQL(
            "UPDATE sessions SET payload = CAST('{corrupt-raw-blob' AS BLOB) WHERE id = '\(corruptTarget.id.uuidString)';",
            at: dbURL
        )

        // Metadata-only rename of corruptTarget alongside a normal update to sibling
        var metaRenamed = corruptTarget.metadataOnly
        metaRenamed.title = "改名后"
        var siblingUpdated = sibling
        siblingUpdated.title = "健康已更新"

        try writer.save(
            [metaRenamed, siblingUpdated],
            revisions: [siblingUpdated.id: 2],
            legacyURL: legacyURL
        )

        // Verify sibling committed AND corruptTarget's raw blob was NOT wiped with empty messages!
        let fresh = ChatHistoryPersistence()
        let loadedSibling = try fresh.loadSession(sibling.id, revision: 1, legacyURL: legacyURL)
        XCTAssertEqual(loadedSibling.title, "健康已更新")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "SELECT CAST(payload AS TEXT) FROM sessions WHERE id = '\(corruptTarget.id.uuidString)'", -1, &stmt, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let storedText = String(cString: sqlite3_column_text(stmt, 0))
        XCTAssertEqual(storedText, "{corrupt-raw-blob")
    }

    /// 验证 ZIP 归档尾部 30% 被截断（丢失 EOCD 与中央目录）时，导入器仍能扫描本地文件头抢救前序完整会话。
    func testZipImporterSalvagesTruncatedArchiveMissingCentralDirectory() throws {
        let zipURL = tempDir.appendingPathComponent("truncated.zip")
        let sessions = (1...5).map { i in
            makeSession(
                title: "对话 \(i)",
                userText: "问题 \(i) " + String(repeating: "甲", count: 300),
                replyText: "回复 \(i) " + String(repeating: "乙", count: 500)
            )
        }
        try DeepSeekZipExporter.exportSessionsToZipFile(at: zipURL, sessions: sessions)
        let fullData = try Data(contentsOf: zipURL)
        // Truncate off the last 30% of the archive (destroying EOCD & central directory)
        let truncated = fullData.prefix((fullData.count * 70) / 100)

        let salvaged = try DeepSeekZipImporter.parseZipData(Data(truncated))
        XCTAssertGreaterThanOrEqual(salvaged.count, 2)
        XCTAssertTrue(salvaged.contains(where: { $0.title == "对话 1" }))
    }

    /// 验证 V3 归档中第二个会话条目载荷字节翻转损坏时，导入器不会整包失败而是成功抢救第一个完好会话。
    func testZipImporterSalvagesPartiallyCorruptedV3Archive() throws {
        // Export a valid v3 ZIP with 2 sessions, then corrupt the 2nd session's payload bytes in-place
        // so its CRC/JSON fails while the 1st session remains intact!
        let zipURL = tempDir.appendingPathComponent("partial-corrupt.zip")
        let s1 = makeSession(title: "完好会话 Alpha", userText: "问题A", replyText: "回答A")
        let s2 = makeSession(title: "将被破坏会话 Beta", userText: "问题B", replyText: "回答B")
        try DeepSeekZipExporter.exportSessionsToZipFile(at: zipURL, sessions: [s1, s2])
        var zipBytes = try Data(contentsOf: zipURL)

        let marker = Data("将被破坏会话 Beta".utf8)
        if let range = zipBytes.range(of: marker) {
            for idx in range {
                zipBytes[idx] ^= 0xFF
            }
        } else {
            // If JSON was deflated, flip bytes right after the 2nd session's local header filename
            let nameMarker = Data("chat_sessions/\(s2.id.uuidString.lowercased()).json".utf8)
            if let nameRange = zipBytes.range(of: nameMarker), nameRange.upperBound + 4 < zipBytes.count {
                zipBytes[nameRange.upperBound + 1] ^= 0xFF
                zipBytes[nameRange.upperBound + 2] ^= 0xFF
            }
        }

        let salvaged = try DeepSeekZipImporter.parseZipData(zipBytes)
        XCTAssertEqual(salvaged.count, 1)
        XCTAssertEqual(salvaged.first?.title, "完好会话 Alpha")
    }

    /// 验证流式输出中途强制刷盘并执行被动 WAL 检查点后，冷重启加载完整保留已生成的半截正文与思考块并将状态收敛为 `.stopped`。
    func testWalCheckpointAndFreshReopenPreservesStreamingCheckpoint() throws {
        let legacyURL = tempDir.appendingPathComponent("sessions.json")
        let u = ChatMessage(role: .user, content: "帮我写长文")
        let liveReply = ChatMessage(
            parentId: u.id,
            role: .assistant,
            content: "已生成的一半长文内容",
            reasoning: "深度思考过程",
            blocks: [
                .thinking(id: UUID(), text: "深度思考过程", signature: nil, startedAt: nil, endedAt: nil, elapsedSeconds: 2.0),
                .text(id: UUID(), text: "已生成的一半长文内容", citations: [], isTemplate: false),
            ],
            status: .streaming
        )
        var session = ChatSession(title: "长文流式检查点", rootMessageId: u.id, messages: [u, liveReply])
        session.ensureTreeNormalized()

        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: legacyURL)
        try writer.save([session], revisions: [session.id: 1], forcedDirtyIDs: [session.id], legacyURL: legacyURL)
        writer.checkpointWalPassive(legacyURL: legacyURL)

        let fresh = ChatHistoryPersistence()
        let restored = try fresh.loadSession(session.id, revision: 1, legacyURL: legacyURL)
        XCTAssertEqual(restored.messages.count, 2)
        XCTAssertEqual(restored.messages[1].fullTextContent, "已生成的一半长文内容")
        XCTAssertEqual(restored.messages[1].fullThinkingContent, "深度思考过程")
        XCTAssertEqual(restored.messages[1].status, .stopped)
    }
}
