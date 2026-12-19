//
//  HistoryGovernanceTests.swift
//  NuwaTests
//
//  模块职责：验证聊天历史与知识库/搜索索引的事务一致性治理：元数据全字段脏检测与失败回滚、`SessionCatalogDecoder` 快速解码器
//           与跨批次（2,057 会话）损坏自愈、受限设备解码并发度、Studio 导入与延迟外键约束原子回滚、两阶段 `history_cleanup` 附件回收、
//           流中置顶叠加检查点、增量导入锚点保护及全文搜索索引批量回滚与补齐。
//  调用链与依赖：HistoryGovernanceTests -> ChatHistoryPersistence / SessionCatalogDecoder / KnowledgeDatabase /
//              KnowledgeWriteTransaction / StreamCheckpoint / SessionTreeMerge / SearchIndexStore / SearchTokenizer。
//  核心约束：
//  1. 未变更会话（含 `metadataOnly`）在保存时严禁触发冗余 SQLite 写入；写入抛错时不得提交已缓存修订号；
//  2. `SessionCatalogDecoder` 对任何非规范、截断、含转义或篡改的元数据必须返回 `nil` 交由标准解码器或 `sessions` 表恢复，且防止串行/双线程解码在 2,057 行跨批边界丢序或被跨键复制元数据劫持；
//  3. 会话删除必须先在单事务内提交 `history_cleanup` 日志再异步删文件，保护被其他未卸载/新保存会话共享的同名文件，并支持重启重放。
//

import Foundation
import SQLite3
import XCTest
@testable import Nuwa

/// 历史目录快速解码、跨批次自愈、两阶段附件垃圾回收、流中检查点叠加与搜索索引事务治理测试套件。
final class HistoryGovernanceTests: XCTestCase {
    private var root: URL!
    private var historyURL: URL { root.appendingPathComponent("sessions.json") }

    /// 创建每个测试用例独立的临时目录。
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// 清理临时目录及所有 SQLite 数据库与附件夹具。
    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// 在指定 SQLite 数据库上直接执行原始 SQL（用于挂载故障注入触发器或篡改底层行）。
    private func sql(_ statement: String, at url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK,
              sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    /// 验证持久化层对未变更会话跳过写盘，对标题、根节点、创建/更新/置顶状态与时间的每一项变更均能精确检出，且写库触发器中止时不误记成功。
    func testSavedMetadataDetectsEveryFieldAndOnlyCommitsAfterSuccess() throws {
        let date = Date(timeIntervalSince1970: 1_770_000_000)
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: historyURL)
        var session = ChatSession(title: "original", createdAt: date, updatedAt: date)
        session.messages = [
            ChatMessage(role: .user, content: "first", createdAt: date),
            ChatMessage(role: .assistant, content: "second", createdAt: date)
        ]
        session.ensureTreeNormalized()
        let revisions = [session.id: UInt64(7)]
        let db = historyURL.deletingPathExtension().appendingPathExtension("sqlite3")
        func saveAndCheck() throws {
            try writer.save([session], revisions: revisions, legacyURL: historyURL)
            let restored = try ChatHistoryPersistence.withSessionLoader(legacyURL: historyURL) { read in
                try read(session.id)
            }
            XCTAssertEqual(restored, session)
        }
        try saveAndCheck()
        try sql("""
            CREATE TRIGGER reject_save BEFORE INSERT ON sessions
            BEGIN SELECT RAISE(ABORT, 'unexpected write'); END;
            """, at: db)
        // An unchanged resident session and its unloaded form both skip the write.
        try saveAndCheck()
        try writer.save([session.metadataOnly], revisions: revisions, legacyURL: historyURL)
        session.title = "renamed 🌱"
        XCTAssertThrowsError(try writer.save([session], revisions: revisions, legacyURL: historyURL))
        try sql("DROP TRIGGER reject_save", at: db)
        try saveAndCheck()
        session.rootMessageId = session.messages[1].id
        try saveAndCheck()
        session.createdAt.addTimeInterval(-1)
        try saveAndCheck()
        session.updatedAt.addTimeInterval(1)
        try saveAndCheck()
        session.isPinned = true
        try saveAndCheck()
        session.pinnedAt = date.addingTimeInterval(2)
        try saveAndCheck()
    }

    /// 验证搜索分词归一化完整保留全部 128 个 ASCII 字节（仅大写转小写）并将全角字母数字折叠为半角，同时不破坏 Emoji、重音符与汉字。
    func testSearchNormalizationPreservesAllASCIIBytesAndMixedScripts() {
        let ascii = String(decoding: Array(UInt8(0)...UInt8(127)), as: UTF8.self)
        let expected = String(decoding: ascii.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
        XCTAssertEqual(Array(SearchTokenizer.normalizeForMatch(ascii).utf8), Array(expected.utf8))
        XCTAssertEqual(SearchTokenizer.normalizeForMatch("ＡＴＬＡＳ Z-１２ 🌱ÉK汉字"), "atlas z-12 🌱ÉK汉字")
    }

    /// 验证 `SessionCatalogDecoder` 快速路径在 128 种键序、空白标题、组合重音、BOM 前缀及置顶组合下与标准 `Codable` 解码结果字节级一致。
    func testCatalogFastPathMatchesCodableMetadataAndPreservesUTF8() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let titles = ["", "Atlas 42", "海岛 🌱 试验", "e\u{301}", "é", "ｏＫ", "\u{FEFF}prefix", "{title:[true]}"]
        for i in 0..<128 {
            encoder.outputFormatting = i.isMultiple(of: 3) ? [.sortedKeys] : []
            let date = Date(timeIntervalSince1970: i == 0 ? 0 : 1_709_164_800 + Double(i * 86_399))
            let session = ChatSession(
                title: titles[i % titles.count], rootMessageId: i.isMultiple(of: 4) ? nil : UUID(),
                createdAt: date, updatedAt: date.addingTimeInterval(i.isMultiple(of: 5) ? 0 : 321),
                isPinned: i.isMultiple(of: 2), pinnedAt: i.isMultiple(of: 3) ? date.addingTimeInterval(99) : nil
            )
            let data = try encoder.encode(session.metadataOnly)
            let expected = try decoder.decode(ChatSession.self, from: data).metadataOnly
            let result = try XCTUnwrap(SessionCatalogDecoder.decode(data))
            XCTAssertEqual(result, expected)
            XCTAssertEqual(Array(result.title.utf8), Array(expected.title.utf8))
            XCTAssertFalse(result.hasLoadedMessages)
        }
    }

    /// 验证 `SessionCatalogDecoder` 对任意前缀截断、转义字符、多余字段、非法闰年日期、时区偏移或损坏 UTF-8 字节一律拒绝快速解码并返回 `nil`。
    func testCatalogFastPathDeclinesAmbiguousOrDamagedMetadata() throws {
        let record = #"{"messages":[],"isPinned":false,"updatedAt":"2024-02-29T23:59:59Z","title":"Atlas","createdAt":"2024-02-01T00:00:00Z","id":"12345678-1234-4000-8000-123456789012"}"#
        let bytes = Data(record.utf8)
        XCTAssertNotNil(SessionCatalogDecoder.decode(bytes))
        for end in 0..<bytes.count {
            XCTAssertNil(SessionCatalogDecoder.decode(bytes.prefix(end)))
        }
        let changes = [
            ("Atlas", #"a\"b"#), ("Atlas", #"a\u0000b"#), ("Atlas", "a\nb"),
            ("false", "falsex"), ("false", "true"), ("false", "null"),
            ("[]", "[{}]"), ("[]", "{}"), ("[]", #"[],"messages":[]"#),
            ("Atlas", #"Atlas","title":"other"#), ("Atlas", #"Atlas","extra":"x"#),
            ("2024-02-29", "2023-02-29"), ("23:59:59Z", "23:59:59.000Z"),
            ("2024-02-01", "1500-02-01"), ("00:00:00Z", "08:00:00+08:00"),
            ("12345678-", "notauuid-"), ("}", "},"), ("}", ",}"), ("{", "{ ")
        ]
        for (old, new) in changes {
            let changed = record.replacingOccurrences(of: old, with: new)
            XCTAssertNil(SessionCatalogDecoder.decode(Data(changed.utf8)), "\(old) -> \(new)")
        }
        var invalid = bytes
        invalid[try XCTUnwrap(invalid.range(of: Data("Atlas".utf8))).lowerBound] = 0xFF
        XCTAssertNil(SessionCatalogDecoder.decode(invalid))
    }

    /// 验证快速解码器拒绝的非规范旧版目录行（如缺省 `pinnedAt`、含 `\u0000` 转义与未知扩展键）在回退载荷恢复前优先由标准旧解码器无损读取。
    func testNoncanonicalCatalogStillUsesLegacyDecoderBeforePayloadRecovery() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let session = ChatSession(title: "stored payload", createdAt: date, updatedAt: date)
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: historyURL)
        try writer.save([session], revisions: [:], legacyURL: historyURL)
        let db = historyURL.deletingPathExtension().appendingPathExtension("sqlite3")
        // Old pinned rows can have no pin date. An escaped title and extra
        // key distinguish the cached metadata from both payload and defaults.
        let cache = #"{"id":"\#(session.id.uuidString)","title":"old\u0000title","isPinned":true,"messages":[],"createdAt":"2022-02-22T00:00:00Z","updatedAt":"2023-01-01T01:02:03Z","extra":1}"#
        XCTAssertNil(SessionCatalogDecoder.decode(Data(cache.utf8)))
        try sql("UPDATE session_catalog SET metadata=CAST('\(cache)' AS BLOB)", at: db)
        for mode in [ChatHistoryPersistence.CatalogDecoding.serial, .paired] {
            let reader = ChatHistoryPersistence(catalogDecoding: mode)
            let loaded = try XCTUnwrap(reader.load(legacyURL: historyURL).first)
            XCTAssertEqual(loaded.title, "old\u{0}title")
            XCTAssertTrue(loaded.isPinned)
            XCTAssertNil(loaded.pinnedAt)
            XCTAssertFalse(loaded.hasLoadedMessages)
        }
    }

    /// 验证目录解码策略在内存受限设备或单核环境下强制串行（`.serial`），仅在非受限多核设备上启用双工作线程（`.paired`）。
    func testCatalogLimitsWorkersOnConstrainedDevices() {
        typealias Mode = ChatHistoryPersistence.CatalogDecoding
        for processors in [0, 1, 2, 8] {
            XCTAssertEqual(Mode.preferred(constrainedMemory: true, activeProcessors: processors), .serial)
        }
        XCTAssertEqual(Mode.preferred(constrainedMemory: false, activeProcessors: 1), .serial)
        XCTAssertEqual(Mode.preferred(constrainedMemory: false, activeProcessors: 2), .paired)
        XCTAssertEqual(Mode.preferred(constrainedMemory: false, activeProcessors: 32), .paired)
    }

    /// 验证 2,057 条会话在串行与并行目录下保持严格顺序，并能抵御跨行复制元数据 ID 冒用、0 字节/512KiB 边界空块及多批次损坏，仅剔除目录与载荷双损记录。
    func testCatalogPreservesOrderAndRecoversBadMetadataAcrossBatches() throws {
        let date = Date(timeIntervalSince1970: 1_770_000_000)
        var sessions: [ChatSession] = []
        for i in 0..<2_057 {
            let title = i == 2_049 ? String(repeating: "a", count: 530_000) : "索引 🌱\u{0} \(i)"
            var item = ChatSession(title: title, createdAt: date, updatedAt: date, isPinned: i.isMultiple(of: 37))
            if i.isMultiple(of: 512) {
                item.messages = [ChatMessage(role: .user, content: "row \(i)", createdAt: date)]
                item.ensureTreeNormalized()
            }
            sessions.append(item)
        }
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: historyURL)
        try writer.save(sessions, revisions: [:], legacyURL: historyURL)
        let db = historyURL.deletingPathExtension().appendingPathExtension("sqlite3")
        let expected = sessions.map(\.metadataOnly)
        func checkBothReaders(_ expected: [ChatSession]) throws {
            for mode in [ChatHistoryPersistence.CatalogDecoding.serial, .paired] {
                let reader = ChatHistoryPersistence(catalogDecoding: mode)
                let actual = try reader.load(legacyURL: historyURL)
                guard actual.count == expected.count else { return XCTFail("Incorrect catalog count: \(mode)") }
                for i in expected.indices where expected[i] != actual[i] {
                    return XCTFail("Unexpected metadata or order at catalog offset \(i): \(mode)")
                }
            }
        }
        try checkBothReaders(expected)
        // A valid JSON blob belonging to another key must not silently
        // duplicate its session ID and make the original chat unreachable.
        try sql("""
            UPDATE session_catalog
            SET metadata = (SELECT metadata FROM session_catalog WHERE id = '\(sessions[129].id)')
            WHERE id = '\(sessions[128].id)'
            """, at: db)
        try checkBothReaders(expected)
        // A zero-byte corrupt row is still a queued row. An exactly 512 KiB
        // successor must not bypass its recovery on the serial path.
        try sql("UPDATE session_catalog SET metadata=zeroblob(0) WHERE id='\(sessions[2_050].id)'", at: db)
        try sql("UPDATE session_catalog SET metadata=zeroblob(524288) WHERE id='\(sessions[2_051].id)'", at: db)
        try checkBothReaders(expected)
        for index in [0, 511, 512, 1_023, 1_024, 2_047, 2_048, 2_049, 2_056] {
            let id = sessions[index].id.uuidString
            try sql("UPDATE session_catalog SET metadata=x'00ff' WHERE id='\(id)'", at: db)
        }
        try checkBothReaders(expected)
        let bad = sessions[512].id.uuidString
        try sql("UPDATE sessions SET payload=x'ff' WHERE id='\(bad)'", at: db)
        try sql("INSERT INTO session_catalog (id, metadata) VALUES ('\(bad)',x'ff')", at: db)
        try checkBothReaders(expected.filter { $0.id != sessions[512].id })
    }

    /// 验证工坊数据包导入在世界书或 FTS 索引表写入失败时整事务原子回滚（不残留半成品角色或企划），故障解除后重试具备幂等性。
    func testStudioStatementFailureRollsBackEntitiesAndIndexThenRetryIsIdempotent() throws {
        let url = root.appendingPathComponent("studio.db")
        let db = KnowledgeDatabase(url: url)
        let card = CharacterCard(id: "character", name: "Test", persona: "sample")
        let group = CreationGroup(id: "project", name: "Project", characterIds: [card.id])
        let lore = ["first", "second"].map { WorldbookEntry(id: $0, groupId: group.id, title: $0, content: "content") }
        let package = StudioPackagePayload(group: group, characters: [card], worldbook: lore)
        try sql("""
            CREATE TRIGGER fail_second BEFORE INSERT ON worldbook_entries WHEN NEW.id = 'second'
            BEGIN SELECT RAISE(ABORT, 'test'); END;
            """, at: url)
        XCTAssertThrowsError(try db.importStudioPackage(package))
        let reopened = KnowledgeDatabase(url: url)
        XCTAssertTrue(reopened.loadAllCharacters().isEmpty)
        XCTAssertTrue(reopened.loadAllCreationGroups().isEmpty)
        XCTAssertTrue(reopened.loadAllWorldbookEntriesByGroup().isEmpty)
        try sql("DROP TRIGGER fail_second", at: url)
        try sql("""
            CREATE TRIGGER fail_index BEFORE INSERT ON knowledge_fts_docs
            BEGIN SELECT RAISE(ABORT, 'test'); END;
            """, at: url)
        XCTAssertThrowsError(try db.importStudioPackage(package))
        XCTAssertTrue(reopened.loadAllCharacters().isEmpty)
        try sql("DROP TRIGGER fail_index", at: url)
        try db.importStudioPackage(package)
        try db.importStudioPackage(package)
        XCTAssertEqual(reopened.loadAllCharacters().map(\.id), [card.id])
        XCTAssertEqual(reopened.loadAllCreationGroups().map(\.id), [group.id])
        XCTAssertEqual(reopened.loadAllWorldbookEntriesByGroup()[group.id]?.count, 2)
        let blocked = root.appendingPathComponent("file")
        try Data([1]).write(to: blocked)
        XCTAssertThrowsError(try KnowledgeDatabase(url: blocked.appendingPathComponent("studio.db")).importStudioPackage(package))
    }

    /// 验证 `KnowledgeWriteTransaction` 在提交阶段触发延迟外键约束（`DEFERRABLE INITIALLY DEFERRED`）失败时自动回滚并恢复 SQLite autocommit 状态。
    func testDeferredConstraintCommitFailureRollsBack() throws {
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &raw), SQLITE_OK)
        let db = try XCTUnwrap(raw)
        defer { sqlite3_close(db) }
        let tx = KnowledgeWriteTransaction(db: db)
        try tx.execute("PRAGMA foreign_keys = ON")
        try tx.execute("CREATE TABLE parent(id INTEGER PRIMARY KEY)")
        try tx.execute("CREATE TABLE child(id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)")
        XCTAssertThrowsError(try tx.commit { try $0.run("INSERT INTO child VALUES(?)", [.integer(1)]) })
        XCTAssertNotEqual(sqlite3_get_autocommit(db), 0)
        try tx.rows("SELECT COUNT(*) FROM child", []) { XCTAssertEqual(sqlite3_column_int($0, 0), 0) }
    }

    /// 验证单删与批删仅在清理日志提交成功后才收集待删文件，大小写不敏感地保护保留草稿及仍被存活会话共享的附件，且重复执行文件删除幂等。
    func testSingleAndBatchRemovalCollectEvictedFilesOnlyAfterCommitAndProtectSharedCopies() throws {
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: historyURL)
        func session(_ names: [String]) -> ChatSession {
            let files = names.map { FileAttachment(name: $0, size: 1, isImage: false, localFileName: $0) }
            return ChatSession(messages: [ChatMessage(role: .user, content: "q", files: files)])
        }
        let a = session(["a.pdf", "shared.pdf"]), b = session(["b.pdf", "shared.pdf"])
        let c = session(["c.pdf"]), survivor = session(["kept.pdf"])
        try writer.save([a, b, c, survivor], revisions: [:], legacyURL: historyURL)
        for name in ["a.pdf", "b.pdf", "c.pdf", "shared.pdf", "kept.pdf", "draft.pdf"] {
            try Data([1]).write(to: root.appendingPathComponent(name))
        }
        let sqlite = root.appendingPathComponent("sessions.sqlite3")
        try sql("CREATE TRIGGER stop_cleanup BEFORE INSERT ON history_cleanup BEGIN SELECT RAISE(ABORT, 'test'); END;", at: sqlite)
        XCTAssertThrowsError(try writer.commitDeletion(sessionIDs: [a.id], clearAll: false, localFileNames: [], legacyURL: historyURL))
        XCTAssertEqual(try ChatHistoryPersistence().load(legacyURL: historyURL).count, 4)
        try sql("DROP TRIGGER stop_cleanup", at: sqlite)
        _ = try writer.commitDeletion(sessionIDs: [a.id], clearAll: false, localFileNames: ["draft.pdf"], legacyURL: historyURL)
        let restart = ChatHistoryPersistence()
        XCTAssertEqual(try restart.load(legacyURL: historyURL).count, 3)
        let first = try XCTUnwrap(restart.pendingCleanup(legacyURL: historyURL).first)
        XCTAssertEqual(first.localFileNames, ["a.pdf", "draft.pdf"])
        try first.removeFiles(in: root, preserving: ["DRAFT.PDF"])
        try restart.acknowledgeCleanup(first.id, legacyURL: historyURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("a.pdf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("shared.pdf").path))
        _ = try restart.commitDeletion(sessionIDs: [b.id, c.id], clearAll: false, localFileNames: [], legacyURL: historyURL)
        _ = try restart.commitDeletion(sessionIDs: [], clearAll: false, localFileNames: ["draft.pdf", "kept.pdf"], legacyURL: historyURL)
        let reopened = ChatHistoryPersistence()
        XCTAssertEqual(try reopened.load(legacyURL: historyURL).map(\.id), [survivor.id])
        let pending = try reopened.pendingCleanup(legacyURL: historyURL)
        XCTAssertEqual(pending.count, 2)
        for job in pending {
            try job.removeFiles(in: root, preserving: [])
            try job.removeFiles(in: root, preserving: [])
            try reopened.acknowledgeCleanup(job.id, legacyURL: historyURL)
        }
        for name in ["b.pdf", "c.pdf", "shared.pdf", "draft.pdf"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("kept.pdf").path))
    }

    /// 验证清空会话在清理清单写库失败时整体回滚不删任何文件，提交后即使重启也能重放待办清理作业，同时拦截 `../` 路径穿越并保护新写入文件。
    func testHistoryDeletionCommitsBeforeCleaningFilesAndReplaysAfterRestart() throws {
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: historyURL)
        let name = "old.pdf"
        let file = FileAttachment(name: name, size: 1, isImage: false, localFileName: name)
        let session = ChatSession(messages: [ChatMessage(role: .user, content: "question", files: [file])])
        try db.save([session], revisions: [session.id: 1], legacyURL: historyURL)
        let old = root.appendingPathComponent(name)
        try Data([1]).write(to: old)
        let sqlite = root.appendingPathComponent("sessions.sqlite3")
        try sql("""
            CREATE TRIGGER fail_manifest BEFORE INSERT ON history_cleanup
            BEGIN SELECT RAISE(ABORT, 'test'); END;
            """, at: sqlite)
        XCTAssertThrowsError(try db.commitDeletion(sessionIDs: [session.id], clearAll: true, localFileNames: [], legacyURL: historyURL))
        XCTAssertEqual(try ChatHistoryPersistence().load(legacyURL: historyURL).map(\.id), [session.id])
        XCTAssertTrue(try db.pendingCleanup(legacyURL: historyURL).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        try sql("DROP TRIGGER fail_manifest", at: sqlite)
        _ = try db.commitDeletion(sessionIDs: [session.id], clearAll: true, localFileNames: ["../skip", ".", "kept"], legacyURL: historyURL)
        let fresh = root.appendingPathComponent("new.pdf")
        try Data([2]).write(to: fresh)
        let kept = root.appendingPathComponent("kept")
        try Data([2]).write(to: kept)
        let restarted = ChatHistoryPersistence()
        XCTAssertTrue(try restarted.load(legacyURL: historyURL).isEmpty)
        let job = try XCTUnwrap(restarted.pendingCleanup(legacyURL: historyURL).first)
        XCTAssertEqual(job.sessionIDs, [session.id])
        try job.removeFiles(in: root, preserving: ["kept"])
        try job.removeFiles(in: root, preserving: ["kept"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        try restarted.acknowledgeCleanup(job.id, legacyURL: historyURL)
        XCTAssertTrue(try restarted.pendingCleanup(legacyURL: historyURL).isEmpty)
    }

    /// 验证全量清空（`clearAll: true`）在遇到损坏 JSON 载荷行时不会崩溃，仍能连带删除坏行并收集已知完好会话的附件文件名。
    func testClearAllSkipsCorruptJSONWhileCollectingKnownAttachmentNames() throws {
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: historyURL)
        let file = FileAttachment(name: "valid.jpg", size: 10, isImage: true, localFileName: "valid.jpg")
        let valid = ChatSession(messages: [ChatMessage(role: .user, content: "valid", files: [file])])
        let broken = UUID()
        let malformed = UUID()
        try db.save([valid], revisions: [valid.id: 1], legacyURL: historyURL)
        try sql("""
            INSERT INTO sessions (id, payload) VALUES ('\(broken.uuidString)', CAST('broken' AS BLOB));
            INSERT INTO sessions (id, payload) VALUES ('\(malformed.uuidString)', CAST('{"messages":["bad",{"files":["bad"]}]}' AS BLOB));
            """, at: root.appendingPathComponent("sessions.sqlite3"))
        let work = try db.commitDeletion(sessionIDs: [valid.id], clearAll: true, localFileNames: [], legacyURL: historyURL)
        XCTAssertEqual(work.sessionIDs, [valid.id, broken, malformed])
        XCTAssertEqual(work.localFileNames, ["valid.jpg"])
        XCTAssertTrue(try ChatHistoryPersistence().load(legacyURL: historyURL).isEmpty)
    }

    /// 验证会话删除提交后同步清理角色会话绑定与子角色调用流水（保留角色卡本体），并清空对应搜索索引时间戳以允许同会话 ID 重新索引。
    func testCommittedDeletionClearsRoleRecordsAndAllowsSearchIndexReuse() throws {
        let studio = KnowledgeDatabase(url: root.appendingPathComponent("roles.db"))
        let card = CharacterCard(id: "role", name: "Test", persona: "sample")
        try studio.upsertCharacter(card)
        let session = ChatSession(title: "before", messages: [ChatMessage(role: .user, content: "sample")])
        let sid = session.id.uuidString
        let role = SessionCreationBinding(sessionId: sid, mode: .creationSession, groupId: "group")
        try studio.saveSessionBinding(role)
        try studio.upsertCharacterCall(CharacterInvocationRecord(
            sessionId: sid, assistantMessageId: "reply", characterId: card.id, characterName: card.name,
            injectedKnowledge: "knowledge", promptToCharacter: "prompt", characterReply: "answer"
        ))
        XCTAssertFalse(try studio.loadCharacterCalls(sessionId: sid).isEmpty)
        try studio.deleteSessionBindings([sid], clearAll: true)
        XCTAssertTrue(try studio.loadAllSessionBindings().isEmpty)
        XCTAssertTrue(try studio.loadCharacterCalls(sessionId: sid).isEmpty)
        XCTAssertEqual(studio.loadAllCharacters().count, 1)
        let index = SearchIndexStore(legacyURL: historyURL)
        _ = index.indexSessionIncrementalSync(session)
        XCTAssertNotNil(index.getIndexedTimestampsSync()[session.id])
        try index.removeCommittedSessions([session.id], clearAll: true)
        XCTAssertTrue(index.getIndexedTimestampsSync().isEmpty)
        _ = index.indexSessionIncrementalSync(session)
        XCTAssertNotNil(index.getIndexedTimestampsSync()[session.id])
    }

    /// 验证流式生成期间用户置顶会话时，`StreamCheckpoint.overlay` 不会把流式正文与思考块回退为空占位符，且流结束后的最终定稿正常覆盖检查点。
    func testPinAfterCheckpointDoesNotRevertTextOrThinkingAndFinalReplyWins() throws {
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: historyURL)
        let q = ChatMessage(role: .user, content: "question")
        let placeholder = ChatMessage(parentId: q.id, role: .assistant, content: "", status: .pending)
        var session = ChatSession(messages: [q, placeholder])
        var live = placeholder
        live.status = .streaming
        live.content = "first"
        live.reasoning = "thinking"
        live.blocks = [.thinking(id: UUID(), text: "thinking", signature: nil, startedAt: nil, endedAt: nil, elapsedSeconds: nil)]
        for step in 1...2 {
            if step == 2 { session.isPinned = true; live.content += " and second" }
            let snap = StreamCheckpoint.overlay([session], sessionID: session.id, assistantID: live.id, reply: live)
            try db.save(snap.sessions, revisions: [session.id: 1], forcedDirtyIDs: snap.checkpointed, legacyURL: historyURL)
        }
        let saved = try ChatHistoryPersistence.withSessionLoader(legacyURL: historyURL) { try $0(session.id) }
        XCTAssertTrue(saved.isPinned)
        XCTAssertEqual(saved.messages.last?.status, .stopped)
        XCTAssertEqual(saved.messages.last?.content, live.content)
        XCTAssertEqual(saved.messages.last?.fullThinkingContent, "thinking")
        session.messages[1].content = "final"
        session.messages[1].status = .done
        let final = StreamCheckpoint.overlay([session], sessionID: session.id, assistantID: live.id, reply: live)
        XCTAssertTrue(final.checkpointed.isEmpty)
        try db.save(final.sessions, revisions: [session.id: 1], legacyURL: historyURL)
        XCTAssertEqual(try ChatHistoryPersistence.withSessionLoader(legacyURL: historyURL) { try $0(session.id) }.messages.last?.content, "final")
    }

    /// 验证增量归档导入合并时保留本地既有消息 ID、附件 `serverId`/本地文件名及用户手改压缩摘要锚点，不误借新增轮次的同名附件且二次重放为空操作。
    func testIncrementalImportPreservesAnchorsWithoutBorrowingAnotherAttachment() throws {
        let original = FileAttachment(id: "first", serverId: "ref", serverIdScope: "scope",
                                      name: "notes.txt", size: 3, isImage: false, localFileName: "local.txt")
        let question = ChatMessage(role: .user, content: "same", files: [original])
        let reply = ChatMessage(role: .assistant, content: "reply")
        let memory = CompactionSpan(id: UUID(), startMessageId: question.id, endMessageId: reply.id,
                                    title: "edited", summary: "retain", keywords: [], editedByUser: true,
                                    source: .manual, coveredRounds: 1, originalTokensEstimate: 99,
                                    summaryTokensEstimate: 2, model: nil, createdAt: Date(), updatedAt: Date())
        let local = ChatSession(messages: [question, reply], compactions: [memory])
        let copy = FileAttachment(id: "first", name: "notes.txt", size: 3, isImage: false)
        let other = FileAttachment(id: "second", name: "notes.txt", size: 3, isImage: false)
        let incoming = ChatSession(id: local.id, messages: [
            ChatMessage(role: .user, content: "same", files: [copy]), ChatMessage(role: .assistant, content: "reply"),
            ChatMessage(role: .user, content: "new", files: [other]), ChatMessage(role: .assistant, content: "reply")
        ])
        guard case .extended(let updated) = SessionTreeMerge.compare(local: local, incoming: incoming) else {
            return XCTFail("Expected increment")
        }
        XCTAssertEqual(updated.messages[0].id, question.id)
        XCTAssertEqual(updated.messages[1].id, reply.id)
        XCTAssertEqual(updated.messages[2].parentId, reply.id)
        XCTAssertEqual(updated.messages[1].selectedChildId, updated.messages[2].id)
        XCTAssertEqual(updated.messages[0].files[0], original)
        XCTAssertEqual(updated.messages[2].files[0], other)
        let history = ChatHistoryPersistence()
        _ = try history.load(legacyURL: historyURL)
        try history.save([updated], revisions: [updated.id: 1], legacyURL: historyURL)
        let reopened = try history.loadSession(updated.id, revision: 1, legacyURL: historyURL)
        let projected = ContextCompaction.projectContextItems(history: reopened.messages, compactions: reopened.compactions)
        guard case .compaction(let span, _) = projected.first else { return XCTFail("Lost summary") }
        XCTAssertEqual(span.summary, "retain")
        XCTAssertEqual(span.editedByUser, true)
        guard case .identical = SessionTreeMerge.compare(local: reopened, incoming: incoming) else {
            return XCTFail("A second import should be a no-op")
        }
    }

    /// 验证旧会话删除提交后、文件清理执行前若有新保存（且未驻留内存）的会话复用了同一本地文件名，重启加载清理队列会自动剔除该共享文件。
    func testReplaySkipsANameReusedByAnUnloadedSession() throws {
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: historyURL)
        let name = "shared.pdf"
        let file = FileAttachment(name: name, size: 1, isImage: false, localFileName: name)
        let previous = ChatSession(messages: [ChatMessage(role: .user, content: "first", files: [file])])
        try db.save([previous], revisions: [previous.id: 1], legacyURL: historyURL)
        _ = try db.commitDeletion(sessionIDs: [previous.id], clearAll: true, localFileNames: [], legacyURL: historyURL)
        let replacement = ChatSession(messages: [ChatMessage(role: .user, content: "new", files: [file])])
        try db.save([replacement], revisions: [replacement.id: 2], legacyURL: historyURL)
        let reopened = ChatHistoryPersistence()
        _ = try reopened.load(legacyURL: historyURL)
        let work = try XCTUnwrap(reopened.pendingCleanup(legacyURL: historyURL).first)
        XCTAssertTrue(work.localFileNames.isEmpty)
        XCTAssertEqual(try reopened.referencedLocalFiles(legacyURL: historyURL), [name])
    }

    /// 验证执行全库清空压缩记忆（`updateAllCompactions(clearSpans: true)`）时，磁盘上仅含 `compactionRetry` 重试状态而无正式跨度的会话也会被一并清理。
    func testClearingAllMemoryAlsoClearsRetryOnlyRecordsOnDisk() throws {
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: historyURL)
        let messages = [ChatMessage(role: .user, content: "question"), ChatMessage(role: .assistant, content: "answer")]
        var session = ChatSession(messages: messages)
        let block = ContextCompaction.buildTarget(rawSlice: AIClient.contextRounds(messages), startOffset: 0, previousSummaries: [])
        session.compactionRetry = CompactionRetryState([block])
        try db.save([session], revisions: [session.id: 1], legacyURL: historyURL)
        XCTAssertEqual(try db.updateAllCompactions(clearSpans: true, legacyURL: historyURL), 1)
        let reopened = try db.loadSession(session.id, revision: 2, legacyURL: historyURL)
        XCTAssertNil(reopened.compactionRetry)
        XCTAssertEqual(reopened.messages.map(\.content), ["question", "answer"])
    }

    /// 验证即使两个附件具有完全相同的 ID、文件名与字节大小，只要底层磁盘文件实际字节内容不一致，会话合并必须判定为 `.divergent` 分叉。
    func testSameIDAndFileMetadataCannotOverrideDifferentBytes() throws {
        let firstName = UUID().uuidString
        let secondName = UUID().uuidString
        let firstURL = AttachmentStore.filesDirectory.appendingPathComponent(firstName)
        let secondURL = AttachmentStore.filesDirectory.appendingPathComponent(secondName)
        defer {
            try? FileManager.default.removeItem(at: firstURL)
            try? FileManager.default.removeItem(at: secondURL)
        }
        try Data([1, 2]).write(to: firstURL)
        try Data([3, 4]).write(to: secondURL)
        let file = FileAttachment(id: "same", serverId: "file-old", serverIdScope: "scope", name: "notes.txt",
                                  size: 2, isImage: false, localFileName: firstName)
        var different = file
        different.localFileName = secondName
        let local = ChatSession(messages: [ChatMessage(role: .user, content: "same", files: [file])])
        let incoming = ChatSession(id: local.id, messages: [
            ChatMessage(role: .user, content: "same", files: [different]), ChatMessage(role: .assistant, content: "new")
        ])
        guard case .divergent = SessionTreeMerge.compare(local: local, incoming: incoming) else {
            return XCTFail("Mismatched bytes require a separate branch")
        }
    }

    /// 验证当单个会话包含数百条（625 条）高频重复词条命中时，全文搜索不会被单会话刷屏截断而漏掉更早的历史会话，且支持会话数上限与取消令牌。
    func testSearchReturnsOlderConversationBeyondHundredsOfRepeatedPostings() throws {
        let persistence = ChatHistoryPersistence()
        _ = try persistence.load(legacyURL: historyURL)
        var older = ChatSession(title: "远航记录", messages: [ChatMessage(role: .user, content: "珊瑚图谱")])
        older.ensureTreeNormalized()
        var burst = ChatSession(title: "重复会话", messages: (0..<625).map {
            ChatMessage(role: .user, content: "珊瑚图谱编号 \($0)")
        })
        burst.ensureTreeNormalized()
        try persistence.save([older, burst], revisions: [:], legacyURL: historyURL)
        let index = SearchIndexStore(legacyURL: historyURL)
        XCTAssertEqual(index.indexSessionIncrementalSync(older), 2)
        XCTAssertEqual(index.indexSessionIncrementalSync(burst), 626)
        let hits = index.search(query: "珊瑚图谱", titleBySessionId: [:], cancellation: SearchCancellationToken())
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits[older.id]?.messageId, older.messages.first?.id)
        XCTAssertEqual(hits[burst.id]?.messageId, burst.messages.last?.id)
        XCTAssertEqual(hits[burst.id]?.roundNum, 625)
        let limited = index.search(query: "珊瑚图谱", limitSessions: 1, titleBySessionId: [:], cancellation: SearchCancellationToken())
        XCTAssertEqual(limited.count, 1)
        let token = SearchCancellationToken()
        token.cancel()
        XCTAssertTrue(index.search(query: "珊瑚图谱", titleBySessionId: [:], cancellation: token).isEmpty)
    }

    /// 验证摘要提取器在全角字符与多子句匹配下保留原始全角字形并高亮最早出现的匹配词，且当任一必选子句未命中时返回 `nil`。
    func testTitleSearchPreservesFullWidthAndEarliestHighlight() throws {
        let source = "雾岛　ＤＥＥＰＳＥＥＫ 珊瑚图谱"
        let snippet = try XCTUnwrap(SearchTokenizer.extractSnippet(source, clauses: ["图谱", "deepseek"]))
        let chars = Array(snippet.text)
        XCTAssertEqual(String(chars[snippet.highlightStart..<snippet.highlightEnd]), "ＤＥＥＰＳＥＥＫ")
        XCTAssertNil(SearchTokenizer.extractSnippet(source, clauses: ["图谱", "不存在"]))
    }

    /// 验证批量增量构建搜索索引在第 2 个会话写入失败时回滚整批文档与索引时间戳，故障恢复后重试成功且再次调用幂等返回 0。
    func testIndexBatchRollsBackSearchDocumentsAndRevisionOnSecondFailure() throws {
        let index = SearchIndexStore(legacyURL: historyURL)
        let existing = ChatSession(title: "Initial", messages: [ChatMessage(role: .user, content: "old")])
        XCTAssertEqual(index.indexSessionIncrementalSync(existing), 2)
        let first = ChatSession(title: "First", messages: [ChatMessage(role: .user, content: "ocean")])
        let second = ChatSession(title: "Second", messages: [ChatMessage(role: .user, content: "waves")])
        let url = root.appendingPathComponent("nuwa_search_index.sqlite3")
        try sql("""
            CREATE TRIGGER reject_index BEFORE INSERT ON indexed_sessions
            WHEN NEW.session_id = '\(second.id.uuidString)'
            BEGIN SELECT RAISE(ABORT, 'index write fault'); END;
            """, at: url)
        XCTAssertThrowsError(try index.indexSessionsIncrementalSync([first, second]))
        XCTAssertEqual(Set(index.getIndexedTimestampsSync().keys), [existing.id])
        try sql("DROP TRIGGER reject_index", at: url)
        XCTAssertEqual(try index.indexSessionsIncrementalSync([first, second]), 4)
        XCTAssertEqual(try index.indexSessionsIncrementalSync([first, second]), 0)
        XCTAssertEqual(index.getIndexedTimestampsSync().count, 3)
    }

    /// 验证后台索引回填仅处理已持久化的有效会话 ID（跳过不存在 ID），且仅异步更新会话标题不会虚假推进正文索引时间戳。
    func testBackfillReadsOnlyCommittedRowsAndPageTimestampsDoNotAdvanceOnRename() throws {
        let db = ChatHistoryPersistence()
        _ = try db.load(legacyURL: historyURL)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let first = ChatSession(title: "Alpha", messages: [ChatMessage(role: .user, content: "North")], updatedAt: date)
        let second = ChatSession(title: "Beta", messages: [ChatMessage(role: .user, content: "South")], updatedAt: date)
        try db.save([first, second], revisions: [:], legacyURL: historyURL)
        let index = SearchIndexStore(legacyURL: historyURL)
        let ids = [UUID(), first.id, UUID(), second.id]
        XCTAssertEqual(try index.backfillSessionsSync(ids[1...3]), 4)
        XCTAssertEqual(index.getIndexedTimestampsSync(for: [first.id]), [first.id: date.timeIntervalSince1970])
        XCTAssertTrue(index.getIndexedTimestampsSync(for: []).isEmpty)
        index.indexSessionTitleOnlyAsync(sessionId: first.id, title: "Renamed", updatedAt: date.timeIntervalSince1970 + 50)
        XCTAssertEqual(index.getIndexedTimestampsSync(for: [first.id]), [first.id: date.timeIntervalSince1970])
        let hit = index.search(query: "south", titleBySessionId: [:], cancellation: SearchCancellationToken())
        XCTAssertEqual(hit[second.id]?.messageId, second.messages.first?.id)
    }

    /// 验证全局停用记忆后迟到返回的异步会话快照不会清空原摘要跨度，而是全部保留并标为 `disabled = true`，同时基于变换后的会话重建 `ActiveTimeline`。
    func testGlobalDisablePreservesLateLoadedSpansAsDisabledAndRebuildsTimeline() throws {
        let q1 = ChatMessage(role: .user, content: "round 1")
        let a1 = ChatMessage(parentId: q1.id, role: .assistant, content: "reply 1", status: .done)
        let q2 = ChatMessage(parentId: a1.id, role: .user, content: "round 2")
        let a2 = ChatMessage(parentId: q2.id, role: .assistant, content: "reply 2", status: .done)
        let messages = [q1, a1, q2, a2]
        let spanId = UUID()
        let span = CompactionSpan(
            id: spanId,
            startMessageId: q1.id,
            endMessageId: a1.id,
            title: "前期记忆",
            summary: "保留摘要正文",
            keywords: ["线索"],
            editedByUser: true,
            disabled: nil,
            source: .manual,
            coveredRounds: 1,
            originalTokensEstimate: 120,
            summaryTokensEstimate: 16,
            model: "fixture",
            createdAt: Date(),
            updatedAt: Date()
        )
        let retryTarget = ContextCompaction.buildTarget(
            rawSlice: Array(AIClient.contextRounds(messages).suffix(1)),
            startOffset: 1,
            previousSummaries: [span]
        )
        var session = ChatSession(
            messages: messages,
            compactions: [span],
            autoCompact: true
        )
        session.compactionRetry = CompactionRetryState([retryTarget])
        session.ensureTreeNormalized()

        let staleTimeline = ChatStore.buildTimeline(for: session, version: 7)
        XCTAssertEqual(staleTimeline.contextStats.activeCompactions.count, 1)
        XCTAssertEqual(staleTimeline.compactionAfterMessage.count, 1)
        XCTAssertEqual(staleTimeline.contextStats.retryableBlockCount, 1)

        let unchanged = ChatStore.reconcilingLoadedSession(session, timeline: staleTimeline, version: 7, wipedDuringLoad: false)
        XCTAssertEqual(unchanged.session.compactions?.first?.disabled, nil)
        XCTAssertEqual(unchanged.timeline.contextStats.activeCompactions.count, 1)

        let reconciled = ChatStore.reconcilingLoadedSession(session, timeline: staleTimeline, version: 7, wipedDuringLoad: true)
        XCTAssertEqual(reconciled.session.autoCompact, false)
        XCTAssertNil(reconciled.session.compactionRetry)
        XCTAssertEqual(reconciled.session.compactions?.count, 1)
        let preserved = try XCTUnwrap(reconciled.session.compactions?.first)
        XCTAssertEqual(preserved.id, spanId)
        XCTAssertEqual(preserved.summary, "保留摘要正文")
        XCTAssertEqual(preserved.disabled, true)
        XCTAssertEqual(reconciled.timeline.version, 7)
        XCTAssertTrue(reconciled.timeline.contextStats.activeCompactions.isEmpty)
        XCTAssertEqual(reconciled.timeline.contextStats.disabledCompactions.count, 1)
        XCTAssertTrue(reconciled.timeline.compactionAfterMessage.isEmpty)
        XCTAssertEqual(reconciled.timeline.contextStats.retryableBlockCount, 0)

        let reenabled = ContextCompaction.enableDisabledSpans(in: reconciled.session.compactions)
        XCTAssertEqual(reenabled.enabledCount, 1)
        XCTAssertEqual(reenabled.spans?.first?.id, spanId)
        XCTAssertNil(reenabled.spans?.first?.disabled)
    }
}
