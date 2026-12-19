//
//  ArchiveReplayTests.swift
//  NuwaTests
//
//  模块职责：验证 ZIP 归档重复导入（Replay）幂等性、同胞回答分支消歧、本地会话树编辑防误跳过以及毫秒级时间戳保真度。
//  调用链与依赖：ArchiveReplayTests -> DeepSeekZipExporter / DeepSeekZipImporter ->
//              ArchiveImportStaging -> ChatStore.mergeSessions / SessionTreeMerge.compare -> ChatHistoryPersistence。
//  核心约束：
//  1. 含相同文本同胞子节点（Sibling Replies）的会话反复冷重启重放时，不得无限派生新分支或增长会话数；
//  2. 状态、原始线协议状态（`stopped` vs `pending`）、时间戳、`selectedChildId`、内容寻址图片字节或本地树结构一旦存在差异，
//     `SessionTreeMerge.compare` 必须判定为 `.divergent` 并安全分叉，严禁误判为重放跳过；
//  3. 归档中的毫秒级时间戳在暂存与 SQLite 目录重开后必须保持亚秒级相对顺序，且兼容旧版秒级 ISO-8601 记录重放。
//

import Foundation
import XCTest
@testable import Nuwa

/// 归档重放幂等性、同胞分支合并判定与毫秒级时间戳持久化测试套件。
final class ArchiveReplayTests: XCTestCase {
    private var root: URL!
    private let date = Date(timeIntervalSince1970: 1_700_000_000.125)

    /// 为每个测试用例创建独立的临时工作目录。
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// 清理临时工作目录及测试生成的 SQLite / 图片文件。
    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// 构造带两个相同文本同胞助手回复且显式选中第二个子节点的基准会话树。
    private func siblings() -> ChatSession {
        var question = ChatMessage(role: .user, content: "question", createdAt: date)
        let first = ChatMessage(parentId: question.id, role: .assistant, content: "same", createdAt: date)
        let second = ChatMessage(parentId: question.id, role: .assistant, content: "same", createdAt: date)
        question.selectedChildId = second.id
        return ChatSession(title: "versions", rootMessageId: question.id, messages: [question, first, second],
                           createdAt: date, updatedAt: date)
    }

    /// 模拟完整冷启动导入链路：从 SQLite 加载现有目录 -> 解包暂存 -> 按需加载会话树合并 -> 落盘保存。
    /// - Parameters:
    ///   - zip: 待导入的归档字节流。
    ///   - url: 绑定持久化存储的 legacy 路径锚点。
    /// - Returns: 合并后总会话数、按需读取旧会话树次数以及本次导入统计结果。
    private func restore(_ zip: Data, at url: URL) throws -> (count: Int, reads: Int, outcome: SessionImportOutcome) {
        let db = ChatHistoryPersistence()
        let existing = try db.load(legacyURL: url)
        let batch = try DeepSeekZipImporter.prepareArchive(zip)
        let staging = try XCTUnwrap(batch.staging).open()
        var reads = 0
        return try staging.withPublishedImages(to: root) {
            let result = try ChatHistoryPersistence.withSessionLoader(legacyURL: url) { read in
                try ChatStore.mergeSessions(batch.records, into: existing, staging: staging) { id in
                    reads += 1
                    return try read(id)
                }
            }
            try db.save(result.sessions, revisions: [:], forcedDirtyIDs: result.changed, legacyURL: url) {
                try staging.payload(for: $0)
            }
            return (result.sessions.count, reads, result.outcome)
        }
    }

    /// 验证含同内容同胞回复的归档在连续 5 次冷重启导入下保持会话数为 1 且选中分支不变。
    func testIdenticalSiblingZipReplayDoesNotGrowAfterReopen() throws {
        let source = siblings()
        let zip = try DeepSeekZipExporter.exportSessionsToZip([source])
        let url = root.appendingPathComponent("sessions.json")
        let first = try restore(zip, at: url)
        XCTAssertEqual(first.outcome.addedCount, 1)
        let db = ChatHistoryPersistence()
        let saved = try db.loadSession(source.id, revision: 1, legacyURL: url)
        XCTAssertEqual(saved.messages.count, 3)
        XCTAssertEqual(saved.messages[0].selectedChildId, saved.messages[2].id)
        var counts = [first.count], reads = [first.reads]
        for _ in 0..<4 {
            let repeatImport = try restore(zip, at: url)
            counts.append(repeatImport.count)
            reads.append(repeatImport.reads)
        }
        XCTAssertEqual(counts, [1, 1, 1, 1, 1])
        XCTAssertEqual(reads, [0, 1, 1, 1, 1])
        XCTAssertEqual(try ChatHistoryPersistence().loadSession(source.id, revision: 2, legacyURL: url), saved)
    }

    /// 验证同胞节点在消息状态、毫秒时间戳或选中子节点变化时仍能触发分叉，且分叉再次重放时幂等跳过。
    func testSiblingRecordWithDifferentStatusTimeOrSelectionStillBranches() throws {
        let original = siblings()
        let zip = try DeepSeekZipExporter.exportSessionsToZip([original])
        var status = original
        status.messages[2].status = .error
        var later = original
        later.messages[2].createdAt = date.addingTimeInterval(0.250)
        var selected = original
        selected.messages[0].selectedChildId = original.messages[1].id
        for variant in [status, later, selected] {
            let url = root.appendingPathComponent("\(UUID()).json")
            _ = try restore(zip, at: url)
            let changed = try DeepSeekZipExporter.exportSessionsToZip([variant])
            let fork = try restore(changed, at: url)
            XCTAssertEqual(fork.outcome.branchedCount, 1)
            XCTAssertEqual(fork.count, 2)
            let replay = try restore(changed, at: url)
            XCTAssertEqual(replay.outcome.skippedCount, 1)
            XCTAssertEqual(replay.count, 2)
        }
    }

    /// 验证原始线协议状态不同（`.stopped` 与 `.pending`）即使导入后均归一化为 `.stopped`，在树比对时仍识别为分歧而非重放。
    func testDistinctRawStatusesCannotCoalesceAfterImportNormalizesBothToStopped() throws {
        var first = siblings()
        first.messages[1].status = .stopped
        var second = first
        second.messages[1].status = .pending
        let a = try XCTUnwrap(DeepSeekZipImporter.parseZipData(DeepSeekZipExporter.exportSessionsToZip([first])).first)
        let b = try XCTUnwrap(DeepSeekZipImporter.parseZipData(DeepSeekZipExporter.exportSessionsToZip([second])).first)
        XCTAssertEqual(a.messages[1].status, .stopped)
        XCTAssertEqual(b.messages[1].status, .stopped)
        guard case .divergent = SessionTreeMerge.compare(local: a, incoming: b) else {
            return XCTFail("Different wire states cannot prove a replay")
        }
    }

    /// 验证本地会话树发生任意结构、推理文本、时间戳、模板块或附件修改后，不能凭借旧重放指纹误跳过导入。
    func testEditedLocalTreeCannotUseStaleReplayEvidence() throws {
        let zip = try DeepSeekZipExporter.exportSessionsToZip([siblings()])
        let local = try XCTUnwrap(DeepSeekZipImporter.parseZipData(zip).first)
        let replay = try XCTUnwrap(DeepSeekZipImporter.parseZipData(zip).first)
        XCTAssertNotEqual(local.messages[0].id, replay.messages[0].id)
        XCTAssertNotEqual(local.messages[1].blocks.first?.id, replay.messages[1].blocks.first?.id)
        func stillBranches(_ edit: (inout ChatSession) -> Void, line: UInt = #line) {
            var changed = local
            edit(&changed)
            guard case .divergent = SessionTreeMerge.compare(local: changed, incoming: replay) else {
                return XCTFail("A modified tree cannot be skipped", line: line)
            }
        }
        stillBranches { $0.rootMessageId = $0.messages[1].id }
        stillBranches { $0.messages[2].status = .stopped }
        stillBranches { $0.messages[2].reasoning = "local thought" }
        stillBranches { $0.messages[2].createdAt.addTimeInterval(0.125) }
        stillBranches { $0.updatedAt.addTimeInterval(1) }
        stillBranches { $0.messages[2].parentId = $0.messages[1].id }
        stillBranches { $0.messages[0].selectedChildId = $0.messages[1].id }
        stillBranches { $0.messages[2] = ChatMessage(parentId: $0.messages[0].id, role: .user, content: "same", createdAt: self.date) }
        stillBranches { $0.messages[2].blocks = [.text(id: UUID(), text: "same", citations: [], isTemplate: true)] }
        stillBranches { $0.messages[2].files = [FileAttachment(name: "a.pdf", size: 1, isImage: false)] }
        stillBranches { $0.messages.append(ChatMessage(parentId: $0.messages[1].id, role: .user, content: "more")) }
    }

    /// 验证挂载在同胞分支下的图片附件即使文件名、大小与 ID 相同，只要底层内容寻址字节改变就必须触发分歧判定。
    func testChangedImageBytesBelowAmbiguousSiblingsCannotBeSkipped() throws {
        var source = siblings()
        let name = "\(UUID()).png"
        let file = FileAttachment(name: "a.png", size: 12, isImage: true, localFileName: name)
        let url = AttachmentStore.filesDirectory.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: url) }
        let followUp = ChatMessage(parentId: source.messages[2].id, role: .user, content: "image",
                                   files: [file], createdAt: date)
        source.messages[2].selectedChildId = followUp.id
        source.messages.append(followUp)
        try Data(repeating: 1, count: 12).write(to: url)
        let zip = try DeepSeekZipExporter.exportSessionsToZip([source])
        let original = try DeepSeekZipImporter.prepareArchive(zip)
        let staging = try XCTUnwrap(original.staging).open()
        let local = try staging.materialize(XCTUnwrap(original.records.first))
        let repeatBatch = try DeepSeekZipImporter.prepareArchive(zip)
        let repeated = try XCTUnwrap(repeatBatch.staging).open().materialize(XCTUnwrap(repeatBatch.records.first))
        guard case .identical = SessionTreeMerge.compare(local: local, incoming: repeated) else {
            return XCTFail("Unchanged attachment should replay")
        }
        var edited = local
        edited.messages[3].files[0].localFileName = "different-image.png"
        guard case .divergent = SessionTreeMerge.compare(local: edited, incoming: repeated) else {
            return XCTFail("Different local image content addresses cannot be skipped")
        }
        try Data(repeating: 2, count: 12).write(to: url)
        let other = try DeepSeekZipImporter.prepareArchive(DeepSeekZipExporter.exportSessionsToZip([source]))
        let different = try XCTUnwrap(other.staging).open().materialize(XCTUnwrap(other.records.first))
        XCTAssertNotEqual(local.messages[3].files[0].localFileName, different.messages[3].files[0].localFileName)
        guard case .divergent = SessionTreeMerge.compare(local: local, incoming: different) else {
            return XCTFail("Different bytes with matching file IDs, names and sizes cannot be skipped")
        }
    }

    /// 验证无法读取重放证据的旧版会话仅分叉一次，且合法前缀扩展合并会保留本地既有问题消息 UUID。
    func testUnprovenLegacyTreeForksOnceAndValidExtensionKeepsItsLocalIDs() throws {
        let source = siblings()
        let zip = try DeepSeekZipExporter.exportSessionsToZip([source])
        let imported = try XCTUnwrap(DeepSeekZipImporter.parseZipData(zip).first)
        let replay = try XCTUnwrap(DeepSeekZipImporter.parseZipData(zip).first)
        let legacy = try ChatStore.mergeSessions([imported], into: [source]) { _ in throw DeepSeekZipError.invalidArchive }
        XCTAssertEqual(legacy.outcome.branchedCount, 1)
        XCTAssertEqual(legacy.sessions[0].messages, source.messages)
        let second = try ChatStore.mergeSessions([replay], into: legacy.sessions) { _ in throw DeepSeekZipError.invalidArchive }
        XCTAssertEqual(second.outcome.skippedCount, 1)
        XCTAssertTrue(second.changed.isEmpty)

        var shorter = imported
        shorter.messages = [shorter.messages[0].reidentified(as: UUID())]
        shorter.rootMessageId = shorter.messages[0].id
        shorter.messages[0].selectedChildId = nil
        guard case .extended(let longer) = SessionTreeMerge.compare(local: shorter, incoming: replay) else {
            return XCTFail("A unique extension should keep the local question")
        }
        XCTAssertEqual(longer.messages[0].id, shorter.messages[0].id)
        guard case .identical = SessionTreeMerge.compare(local: longer, incoming: imported) else {
            return XCTFail("A replay of a compatible extension should not branch")
        }
        guard case .localAhead = SessionTreeMerge.compare(local: longer, incoming: shorter) else {
            return XCTFail("An older prefix must not replace the local tree")
        }
    }

    /// 验证毫秒级创建/更新/置顶时间戳在暂存与 SQLite 目录重开后保留同一秒内的先后顺序，并与旧版秒级 ISO-8601 记录兼容。
    func testArchiveMillisecondsSurviveStagingAndCatalogReopenWithSameSecondOrdering() throws {
        let base = Date(timeIntervalSince1970: 1_767_323_045)
        var source = siblings()
        source.createdAt = base.addingTimeInterval(0.123)
        source.updatedAt = base.addingTimeInterval(0.987)
        source.pinnedAt = base.addingTimeInterval(0.456)
        source.isPinned = true
        for i in source.messages.indices { source.messages[i].createdAt = base.addingTimeInterval(0.234 + Double(i) / 10) }
        let zip = try DeepSeekZipExporter.exportSessionsToZip([source])
        let url = root.appendingPathComponent("precise.json")
        _ = try restore(zip, at: url)
        let db = ChatHistoryPersistence()
        let cold = try XCTUnwrap(db.load(legacyURL: url).first)
        XCTAssertEqual(cold.updatedAt.timeIntervalSince1970, source.updatedAt.timeIntervalSince1970, accuracy: 0.0001)
        XCTAssertEqual(cold.createdAt.timeIntervalSince1970, source.createdAt.timeIntervalSince1970, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(cold.pinnedAt).timeIntervalSince1970, try XCTUnwrap(source.pinnedAt).timeIntervalSince1970, accuracy: 0.0001)
        let loaded = try db.loadSession(source.id, revision: 1, legacyURL: url)
        for i in loaded.messages.indices {
            XCTAssertEqual(loaded.messages[i].createdAt.timeIntervalSince1970, source.messages[i].createdAt.timeIntervalSince1970, accuracy: 0.0001)
        }
        XCTAssertLessThan(loaded.messages[1].createdAt, loaded.messages[2].createdAt)
        let second = try restore(zip, at: url)
        XCTAssertEqual(second.count, 1)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode(ChatSession.self, from: encoder.encode(HistoryRecord(loaded)))
        XCTAssertEqual(old.createdAt, base)
        XCTAssertEqual(try decoder.decode(HistoryRecord.self, from: encoder.encode(old)).session, old)
        guard case .identical = SessionTreeMerge.compare(local: old, incoming: loaded) else { return XCTFail("Legacy replay duplicated") }
    }
}
