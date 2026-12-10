import XCTest
import SQLite3
@testable import Nuwa

final class DurabilityTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa-durability-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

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
