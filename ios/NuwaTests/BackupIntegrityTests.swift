import Foundation
import XCTest
@testable import Nuwa

final class BackupIntegrityTests: XCTestCase {
    private var temporary: [URL] = []

    override func tearDownWithError() throws {
        for url in temporary { try? FileManager.default.removeItem(at: url) }
    }

    private func attachment(_ name: String, bytes: Data, image: Bool, excluded: Bool) throws -> FileAttachment {
        let local = UUID().uuidString + (image ? ".png" : ".txt")
        let url = AttachmentStore.filesDirectory.appendingPathComponent(local)
        try bytes.write(to: url)
        temporary.append(url)
        return FileAttachment(id: "reused", name: name, size: bytes.count, isImage: image, localFileName: local,
                              excludeFromMemory: excluded ? true : nil)
    }

    private func chat(_ files: [FileAttachment] = []) -> ChatSession {
        let messages = (0..<6).map { ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant, content: "turn \($0)",
                                               files: $0 == 0 ? files : []) }
        var session = ChatSession(title: "test", messages: messages)
        session.ensureTreeNormalized()
        let stamp = Date(timeIntervalSince1970: 1_767_323_045.987)
        session.compactions = [
            CompactionSpan(id: UUID(), startMessageId: messages[0].id, endMessageId: messages[3].id, title: "title",
                           summary: "first two rounds", keywords: ["规则甲乙", "Project Pine"], editedByUser: true,
                           source: .manual, coveredRounds: 2, originalTokensEstimate: 200, summaryTokensEstimate: 40,
                           model: nil, createdAt: stamp, updatedAt: stamp)
        ]
        session.compactionsUpdatedAt = stamp
        session.autoCompact = true
        return session
    }

    func testCompleteBackupRestoresDocumentsImagesExclusionsAndSpansWithoutBroadeningShare() throws {
        let a = Data("a-\(UUID().uuidString)".utf8), b = Data("b-\(UUID().uuidString)".utf8)
        let picture = Data([0x89, 0x50, 0x4E, 0x47]) + Data(UUID().uuidString.utf8)
        let files = [
            try attachment(#"test\a.txt"#, bytes: a, image: false, excluded: true),
            try attachment("test/a.txt", bytes: b, image: false, excluded: false),
            try attachment(#"folder\image.png"#, bytes: picture, image: true, excluded: false)
        ]
        let session = chat(files)
        let shared = try DeepSeekZipExporter.exportSessionsToZip([session])
        let standard = try XCTUnwrap(DeepSeekZipImporter.parseZipData(shared).first)
        let previews = try XCTUnwrap(standard.messages.first?.files)
        XCTAssertNil(previews[0].localFileName)
        XCTAssertNil(previews[1].localFileName)
        XCTAssertEqual(previews[0].excludeFromMemory, true)
        XCTAssertNil(standard.compactions)
        XCTAssertNil(standard.archiveAutoCompact)
        let image = try XCTUnwrap(AttachmentStore.localURL(for: previews[2]))
        temporary.append(image)
        XCTAssertEqual(try Data(contentsOf: image), picture)
        let complete = try DeepSeekZipExporter.exportSessionsToZip([session], includePrivateData: true)
        let restored = try XCTUnwrap(DeepSeekZipImporter.parseZipData(complete).first)
        let copies = try XCTUnwrap(restored.messages.first?.files)
        XCTAssertEqual(copies.map(\.isImage), [false, false, true])
        XCTAssertEqual(copies.map(\.name), files.map(\.name))
        XCTAssertEqual(copies[0].excludeFromMemory, true)
        XCTAssertTrue(copies.allSatisfy { $0.serverId == nil && $0.serverIdScope == nil })
        for (file, bytes) in zip(copies, [a, b, picture]) {
            let url = try XCTUnwrap(AttachmentStore.localURL(for: file))
            temporary.append(url)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        XCTAssertEqual(restored.archiveAutoCompact, true)
        XCTAssertNotEqual(restored.autoCompact, true)
        let span = try XCTUnwrap(restored.compactions?.first)
        XCTAssertEqual(span.startMessageId, restored.messages[0].id)
        XCTAssertEqual(span.endMessageId, restored.messages[3].id)
        XCTAssertEqual(span.archiveCreatedAtMS, 1_767_323_045_987)
        XCTAssertEqual(restored.archiveCompactionsUpdatedAtMS, 1_767_323_045_987)
        XCTAssertEqual(span.keywords, ["规则甲乙", "Project Pine"])
        XCTAssertEqual(AIClient.contextRounds(restored.messages).first?.question.files.map(\.name), files.dropFirst().map(\.name))
        XCTAssertEqual(restored.messages[0].files.count, 3)
        guard case .extended(let merged) = SessionTreeMerge.compare(local: standard, incoming: restored) else {
            return XCTFail("Restoring originals must enrich the existing tree")
        }
        XCTAssertEqual(merged.messages.map(\.id), standard.messages.map(\.id))
        XCTAssertEqual(merged.compactions?.first?.startMessageId, standard.messages[0].id)
        XCTAssertEqual(merged.messages[0].files[0].localFileName, copies[0].localFileName)
        guard case .identical = SessionTreeMerge.compare(local: merged, incoming: restored) else {
            return XCTFail("A complete archive must remain idempotent")
        }
        guard case .identical = SessionTreeMerge.compare(local: merged, incoming: standard) else {
            return XCTFail("A metadata-only replay must not remove existing data")
        }
    }

    func testMergePreservesNewLocalTurnsEditedSummaryAndExplicitMemoryExclusion() throws {
        var local = chat([FileAttachment(id: "id", name: "doc", size: 5, isImage: false, excludeFromMemory: true)])
        local.autoCompact = false
        let backup = try DeepSeekZipExporter.exportSessionsToZip([local], includePrivateData: true)
        var older = try XCTUnwrap(DeepSeekZipImporter.parseZipData(backup).first)
        older.messages[0].files[0].excludeFromMemory = nil
        older.messages.removeLast(2)
        older.messages[3].selectedChildId = nil
        older.archiveAutoCompact = true
        local.compactions?[0].summary = "edited locally"
        guard case .localAhead = SessionTreeMerge.compare(local: local, incoming: older) else {
            return XCTFail("An old overlapping summary cannot replace an edit or reactivate exclusions")
        }
        local.compactions = nil
        guard case .extended(let merged) = SessionTreeMerge.compare(local: local, incoming: older) else {
            return XCTFail("A short archive can still restore an absent summary")
        }
        XCTAssertEqual(merged.messages.count, 6)
        XCTAssertEqual(merged.autoCompact, false)
        XCTAssertEqual(merged.messages[0].files[0].excludeFromMemory, true)
        XCTAssertEqual(merged.compactions?.first?.endMessageId, merged.messages[3].id)
    }

    func testSpanWireNumbersAreNotOffsetsAndCrossBranchOrMalformedRangesAreIgnored() throws {
        var target = chat()
        target.compactions = nil
        var branched = ChatMessage(parentId: target.messages[0].id, role: .assistant, content: "branch")
        branched.selectedChildId = nil
        target.messages.append(branched)
        let indices = [7: 0, 9: 1, 12: 2, 55: 3, 99: 6]
        func raw(_ start: String, _ end: String, _ rounds: Int) -> [String: Any] {
            ["id": UUID().uuidString, "startMessageId": start, "endMessageId": end, "summary": "summary",
             "title": "t", "createdAt": 1000, "coveredRounds": rounds]
        }
        let entries = [raw("0", "3", 2), raw("12", "99", 1), raw("7", "12", 1), raw("7", "55", 1),
                       raw("7", "55", 2), raw("7", "55", 2)]
        ArchiveMemory.restore(["nuwa_compactions": entries], into: &target, indices: indices)
        XCTAssertEqual(target.compactions?.count, 1)
        XCTAssertEqual(target.compactions?.first?.startMessageId, target.messages[0].id)
        XCTAssertEqual(target.compactions?.first?.endMessageId, target.messages[3].id)
    }

    func testFilePathsAreScopedAndCollisionFreeAndMissingOriginalCannotReplacePublishedBackup() throws {
        let prefix = try XCTUnwrap(ArchiveAttachments.prefix(forSessionPath: "chat_sessions/abc.json"))
        XCTAssertNil(ArchiveAttachments.prefix(forSessionPath: "chat_sessions/../abc.json"))
        XCTAssertNil(ArchiveAttachments.normalizedPath("chat_sessions/other_files/a.txt", prefix: prefix))
        for name in ["..", "../outside", "/root", #"bad\..\a"#, "a/b", "C:bad", "bad\0"] {
            XCTAssertNil(ArchiveAttachments.normalizedPath(prefix + name, prefix: prefix))
        }
        XCTAssertEqual(ArchiveAttachments.normalizedPath(prefix + #"id_a\b.png"#, prefix: prefix), prefix + "id_a/b.png")
        let missing = FileAttachment(name: "missing.txt", size: 1, isImage: false, localFileName: UUID().uuidString)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        temporary.append(destination)
        try Data([42]).write(to: destination)
        XCTAssertThrowsError(try DeepSeekZipExporter.exportSessionsToZipFile(at: destination, sessions: [chat([missing])],
                                                                           includePrivateData: true))
        XCTAssertEqual(try Data(contentsOf: destination), Data([42]))
    }
}
