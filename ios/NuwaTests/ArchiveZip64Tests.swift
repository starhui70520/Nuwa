import Foundation
import XCTest
@testable import Nuwa

final class ArchiveZip64Tests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func chat(_ title: String, id: UUID = UUID(), answer: String = "reply") -> ChatSession {
        let user = ChatMessage(role: .user, content: "question")
        let assistant = ChatMessage(parentId: user.id, role: .assistant, content: answer, status: .done)
        var session = ChatSession(id: id, title: title, messages: [user, assistant])
        session.ensureTreeNormalized()
        return session
    }

    /// Put the session entries last in central-directory order, after the 16-bit
    /// boundary. Padding files have valid distinct local headers and no payload.
    private func paddedArchive() throws -> (bytes: Data, directory: Range<Int>, firstSession: Int) {
        let source = try DeepSeekZipExporter.exportSessionsToZip([chat("first"), chat("last")])
        let bounds = try ArchiveZipDirectory.bounds(source)
        var bytes = Data(source.prefix(bounds.start))
        var directory = Data()
        for n in 0..<(65_536 - bounds.count) {
            let name = Data("f\(n)".utf8)
            var header = Data(count: 30)
            header[0] = 0x50
            header[1] = 0x4B
            header[2] = 3
            header[3] = 4
            header[4] = 20
            header[26] = UInt8(name.count)
            var record = Data(count: 42)
            record[0] = 0x50
            record[1] = 0x4B
            record[2] = 1
            record[3] = 2
            record[4] = 20
            record[6] = 20
            record[28] = UInt8(name.count)
            record.appendZipLE(UInt32(bytes.count))
            bytes.append(header)
            bytes.append(name)
            directory.append(record)
            directory.append(name)
        }
        let offset = bytes.count
        let firstSession = offset + directory.count + 46 + "manifest.json".utf8.count
        directory.append(source[bounds.start..<bounds.end])
        bytes.append(directory)
        let end = bytes.count
        bytes.append(try ArchiveZipDirectory.footer(count: 65_536, size: UInt64(directory.count), offset: UInt64(offset)))
        return (bytes, offset..<end, firstSession)
    }

    func testExternalIDsUseStableCrossClientUUIDsWithoutLegacyCollisions() throws {
        let vectors = [
            ("scale-10", "abfdb13f-a4bf-8f17-aedf-4029d2d85177"),
            ("scale-108", "b163440f-7345-84a9-88fe-febc3bd2ddd7"),
            (" hello 中文 ", "4b72ca24-93eb-8768-ae7a-ccbf2b0df627")
        ]
        for (raw, expected) in vectors {
            XCTAssertEqual(DeepSeekZipImporter.archiveSessionID(raw).uuidString.lowercased(), expected)
            XCTAssertEqual(DeepSeekZipImporter.archiveSessionID("\n\t\(raw) "), UUID(uuidString: expected))
        }
        let uuid = UUID()
        XCTAssertEqual(DeepSeekZipImporter.archiveSessionID(uuid.uuidString), uuid)
        XCTAssertEqual(DeepSeekZipImporter.archiveSessionID(" \(uuid.uuidString.lowercased()) "), uuid)
        XCTAssertNotEqual(DeepSeekZipImporter.archiveSessionID(nil), DeepSeekZipImporter.archiveSessionID(nil))
        XCTAssertNotEqual(DeepSeekZipImporter.archiveSessionID("  "), DeepSeekZipImporter.archiveSessionID(""))
    }

    func testBranchLookupIsScopedAndSurvivesRenameAndConflictingEdits() throws {
        let id = try XCTUnwrap(UUID(uuidString: "38d3aa65-d078-4a98-96c7-d40788dc3b87"))
        let otherID = UUID()
        var first = chat("same", id: id)
        first.messages[0].content = "分叉👋"
        var second = chat("same", id: otherID)
        second.messages[0].content = first.messages[0].content
        let original = [chat("same", id: id, answer: "original"), chat("same", id: otherID, answer: "original")]
        let incoming = [first, second]
        let old = chat("D分支·same").metadataOnly
        let initial = try ChatStore.mergeSessions(incoming, into: original + [old]) { _ in
            throw DeepSeekZipError.incompleteBackup
        }
        XCTAssertEqual(initial.outcome.branchedCount, 2)
        XCTAssertEqual(Set(initial.sessions.map(\.id)).count, 5)
        guard initial.sessions.count == 5 else { return }
        var renamed = initial.sessions
        let expected = "e5bcce51-57aa-8e4e-b501-1e605b102450"
        XCTAssertEqual(renamed[3].id.uuidString.lowercased(), expected)
        renamed[3].title = "renamed"
        let repeated = try ChatStore.mergeSessions(incoming, into: renamed) { _ in
            throw DeepSeekZipError.incompleteBackup
        }
        XCTAssertEqual(repeated.outcome.skippedCount, 2)
        XCTAssertTrue(repeated.changed.isEmpty)
        renamed[3].messages[1].content = "edited"
        let afterEdit = try ChatStore.mergeSessions(incoming, into: renamed) { _ in
            throw DeepSeekZipError.incompleteBackup
        }
        XCTAssertEqual(afterEdit.sessions[3], renamed[3])
        XCTAssertEqual(afterEdit.outcome.branchedCount, 1)
        let final = try ChatStore.mergeSessions(incoming, into: afterEdit.sessions) { _ in
            throw DeepSeekZipError.incompleteBackup
        }
        XCTAssertTrue(final.changed.isEmpty)
    }

    func testExternalIDsPreserveUnverifiableLegacyRecordAndSkipRepeats() throws {
        // Both Android keys previously folded to this same identifier.
        let oldID = try XCTUnwrap(UUID(uuidString: "7364636f-6932-4737-8000-000000000000"))
        let legacy = chat("Existing local record", id: oldID)
        let first = chat("Ten", id: DeepSeekZipImporter.archiveSessionID("scale-10"))
        let second = chat("One hundred and eight", id: DeepSeekZipImporter.archiveSessionID("scale-108"))
        let incoming = [first, second]
        let initial = try ChatStore.mergeSessions(incoming, into: [legacy]) { _ in
            throw DeepSeekZipError.incompleteBackup
        }
        let repeated = try ChatStore.mergeSessions(incoming, into: initial.sessions) { _ in
            throw DeepSeekZipError.incompleteBackup
        }
        XCTAssertEqual(initial.outcome.addedCount, 2)
        XCTAssertEqual(initial.sessions, [legacy, first, second])
        XCTAssertEqual(repeated.outcome.skippedCount, 2)
        XCTAssertEqual(repeated.outcome.importedCount, 0)
        XCTAssertEqual(repeated.sessions, initial.sessions)
        XCTAssertTrue(repeated.changed.isEmpty)
    }

    func testArchiveDatesAreBoundedAndPreserveFractionOffsetAndInvalidFallback() {
        let dates = DeepSeekZipImporter.ArchiveDateParser()
        let utc = dates.parse("2024-10-27T03:33:20Z")
        let fraction = dates.parse("2024-10-27T03:33:20.125Z")
        XCTAssertEqual(fraction.timeIntervalSince(utc), 0.125, accuracy: 0.0001)
        XCTAssertEqual(dates.parse("2024-10-27T11:33:20.125+08:00"), fraction)
        XCTAssertEqual(dates.parse("2024-10-27T03:33:20+08:00").timeIntervalSince(utc), -28_800)
        XCTAssertEqual(dates.parse("2024-10-27T03:33:20.125Z"), fraction)
        XCTAssertEqual(dates.cachedDateCount, 4)
        let start = Date()
        let fallback = [dates.parse("invalid"), dates.parse(nil), dates.parse("invalid")]
        let end = Date()
        XCTAssertTrue(fallback.allSatisfy { start <= $0 && $0 <= end })
        XCTAssertEqual(dates.cachedDateCount, 4)
        for n in 0..<300 {
            _ = dates.parse(String(format: "2024-10-27T03:33:20.%03dZ", n))
            XCTAssertLessThanOrEqual(dates.cachedDateCount, 128)
        }
        XCTAssertEqual(dates.parse("2024-10-27T03:33:20.125Z"), fraction)
        XCTAssertEqual(DeepSeekZipImporter.ArchiveDateParser().cachedDateCount, 0)
    }

    func testLegacyAndV3ImportsUseSameExternalIDAndTimeRules() throws {
        let legacy = Data(#"[{"id":"scale-10","mapping":{},"inserted_at":"2024-10-27T03:33:20.125Z","updated_at":"2024-10-27T03:33:21Z"}]"#.utf8)
        let current = Data(#"{"id":" scale-10 ","messages":[],"inserted_at":"2024-10-27T11:33:20.125+08:00","updated_at":"2024-10-27T11:33:21+08:00","pinned":true,"pinned_at":"2024-10-27T03:33:21Z"}"#.utf8)
        let a = try XCTUnwrap(DeepSeekZipImporter.parseDirectJsonData(legacy).first)
        let b = try XCTUnwrap(DeepSeekZipImporter.parseDirectJsonData(current).first)
        XCTAssertEqual(a.id.uuidString.lowercased(), "abfdb13f-a4bf-8f17-aedf-4029d2d85177")
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(a.createdAt, b.createdAt)
        XCTAssertEqual(a.updatedAt, b.updatedAt)
        XCTAssertEqual(b.pinnedAt, a.updatedAt)
        XCTAssertEqual(a.updatedAt.timeIntervalSince(a.createdAt), 0.875, accuracy: 0.0001)
    }

    func testZip64AndWrappedClassicCountRestoreSessionsPast65535() throws {
        let fixture = try paddedArchive()
        let bounds = try ArchiveZipDirectory.bounds(fixture.bytes)
        XCTAssertTrue(bounds.zip64)
        XCTAssertEqual(bounds.count, 65_536)
        XCTAssertEqual(bounds.start..<bounds.end, fixture.directory)
        var legacy = Data(fixture.bytes.prefix(fixture.directory.upperBound))
        // Old iOS wrote 65,536 as zero, with otherwise complete directory bytes.
        legacy.append(try ArchiveZipDirectory.footer(
            count: 0, size: UInt64(fixture.directory.count), offset: UInt64(fixture.directory.lowerBound)
        ))
        for data in [fixture.bytes, legacy] {
            XCTAssertEqual(DeepSeekZipImporter.inspectZipData(data).backupSessionCount, 2)
            let batch = try DeepSeekZipImporter.prepareArchive(data)
            XCTAssertEqual(batch.records.map(\.title), ["first", "last"])
            XCTAssertTrue(batch.records.allSatisfy { !$0.hasLoadedMessages && $0.messages.isEmpty })
            let staged = try XCTUnwrap(batch.staging).open()
            let last = try staged.materialize(XCTUnwrap(batch.records.last))
            XCTAssertEqual(last.messages.last?.content, "reply")
            XCTAssertEqual(last.messages.last?.parentId, last.messages.first?.id)
            XCTAssertNil(staged.recoveryNote)
        }
        var badLocator = fixture.bytes
        badLocator[badLocator.count - 34] ^= 1
        XCTAssertThrowsError(try DeepSeekZipImporter.prepareArchive(badLocator))
        var badCRC = fixture.bytes
        badCRC[fixture.firstSession + 16] ^= 1
        XCTAssertThrowsError(try DeepSeekZipImporter.prepareArchive(badCRC))
        legacy[legacy.count - 14] = 1
        legacy[legacy.count - 12] = 1
        XCTAssertThrowsError(try DeepSeekZipImporter.prepareArchive(legacy))
    }

    func testZip64OffsetAndExtraFieldBoundaries() throws {
        let offset = UInt64(UInt32.max) + 168
        let footer = try ArchiveZipDirectory.footer(count: 1, size: 67, offset: offset)
        XCTAssertEqual(footer.count, 98)
        XCTAssertEqual(ArchiveZipDirectory.u32(footer, 48), 167)
        XCTAssertEqual(ArchiveZipDirectory.u32(footer, 52), 1)
        XCTAssertEqual(ArchiveZipDirectory.u32(footer, 92), Int(UInt32.max))
        var entry = Data(count: 42)
        entry.appendZipLE(UInt32.max)
        entry.appendZipLE(UInt16(1))
        entry.appendZipLE(UInt16(8))
        entry.appendZipLE(offset)
        let sizes = try ArchiveZipDirectory.entrySizes(entry, at: 0, extra: 46..<entry.count)
        XCTAssertEqual(sizes.localOffset, Int(offset))
        XCTAssertThrowsError(try ArchiveZipDirectory.entrySizes(entry, at: 0, extra: 46..<57))
        entry[57] = 0x80
        XCTAssertThrowsError(try ArchiveZipDirectory.entrySizes(entry, at: 0, extra: 46..<58))
        XCTAssertThrowsError(try ArchiveZipDirectory.footer(count: 1, size: 2, offset: UInt64.max))
    }

    func testIncompleteDirectoryFailsInsteadOfReturningPrefixAndClassicRecoveryIsVisible() throws {
        let source = try DeepSeekZipExporter.exportSessionsToZip([chat("healthy"), chat("also healthy")])
        let bounds = try ArchiveZipDirectory.bounds(source)
        XCTAssertFalse(bounds.zip64)
        var malformed = source
        malformed[bounds.end + 12] ^= 1
        XCTAssertThrowsError(try DeepSeekZipImporter.prepareArchive(malformed))
        var wrongCount = source
        wrongCount[bounds.end + 8] -= 1
        wrongCount[bounds.end + 10] -= 1
        XCTAssertThrowsError(try DeepSeekZipImporter.prepareArchive(wrongCount))
        let recovered = try DeepSeekZipImporter.prepareArchive(Data(source.prefix(bounds.start)))
        XCTAssertEqual(recovered.records.count, 2)
        XCTAssertNotNil(recovered.staging?.recoveryNote)
    }

    func testDamagedStagedPayloadAndRepeatedIDsFailBeforePublish() throws {
        let staging = try ArchiveImportStaging(parent: root)
        let original = chat("sample")
        let metadata = try staging.append(original)
        XCTAssertThrowsError(try staging.append(original))
        try staging.flush()
        let records = staging.images.deletingLastPathComponent().appendingPathComponent("records")
        let file = try FileHandle(forWritingTo: records)
        try file.truncate(atOffset: 5)
        try file.close()
        XCTAssertThrowsError(try staging.materialize(metadata))
    }

    func testFailedExportKeepsOldArchiveAndRemovesScratchFiles() throws {
        let target = root.appendingPathComponent("original.zip")
        let old = chat("original")
        let next = chat("next")
        try DeepSeekZipExporter.exportSessionsToZipFile(at: target, sessions: [old])
        let prior = try Data(contentsOf: target)
        XCTAssertThrowsError(try DeepSeekZipExporter.exportSessionsToZipFile(at: target, sessions: [old, next]) {
            if $0.id == next.id { throw CocoaError(.fileReadCorruptFile) }
            return $0
        })
        XCTAssertThrowsError(try DeepSeekZipExporter.exportSessionsToZipFile(at: target, sessions: [old.metadataOnly]))
        XCTAssertThrowsError(try DeepSeekZipExporter.exportSessionsToZipFile(at: target, sessions: [old, old]))
        var missing = next
        missing.messages[0].files = [FileAttachment(
            id: "image", name: "photo.png", size: 20, isImage: true,
            mimeType: "image/png", localFileName: UUID().uuidString + ".png"
        )]
        XCTAssertThrowsError(try DeepSeekZipExporter.exportSessionsToZipFile(at: target, sessions: [missing]))
        XCTAssertEqual(try Data(contentsOf: target), prior)
        try DeepSeekZipExporter.exportSessionsToZipFile(at: target, sessions: [next])
        let replaced = try DeepSeekZipImporter.prepareArchive(Data(contentsOf: target))
        XCTAssertEqual(replaced.records.map(\.title), ["next"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["original.zip"])
    }

    func testStagedMergePreservesConflictsAndOnlyCommitsCompleteBatches() throws {
        let url = root.appendingPathComponent("sessions.json")
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: url)
        let complete = chat("extend")
        var brief = complete
        brief.messages.removeLast()
        brief.messages[0].selectedChildId = nil
        let divergent = chat("local", answer: "local reply")
        let same = chat("unchanged")
        let existing = [brief, divergent, same]
        try writer.save(existing, revisions: [:], legacyURL: url)
        let other = chat("imported", id: divergent.id, answer: "imported reply")
        let added = chat("new")
        let source = try DeepSeekZipExporter.exportSessionsToZip([complete, other, same, added])
        let batch = try DeepSeekZipImporter.prepareArchive(source)
        let staging = try XCTUnwrap(batch.staging).open()
        let result = try ChatStore.mergeSessions(batch.records, into: existing.map(\.metadataOnly), staging: staging) {
            try writer.loadSession($0, revision: 1, legacyURL: url)
        }
        XCTAssertEqual(result.outcome.addedCount, 1)
        XCTAssertEqual(result.outcome.updatedCount, 1)
        XCTAssertEqual(result.outcome.branchedCount, 1)
        XCTAssertEqual(result.outcome.skippedCount, 1)
        XCTAssertNil(try staging.payload(for: divergent.id))
        XCTAssertNil(try staging.payload(for: same.id))
        let branch = try XCTUnwrap(result.sessions.first { $0.title.hasPrefix("D分支·") })
        XCTAssertEqual(try staging.materialize(branch).messages.last?.content, "imported reply")
        let files = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging.images, withIntermediateDirectories: true)
        let kept = files.appendingPathComponent("shared.png")
        let moved = files.appendingPathComponent("new.png")
        try Data([1]).write(to: kept)
        try Data([1]).write(to: staging.images.appendingPathComponent("shared.png"))
        try Data([2]).write(to: staging.images.appendingPathComponent("new.png"))
        XCTAssertThrowsError(try staging.withPublishedImages(to: files) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
            try writer.save(result.sessions, revisions: [:], forcedDirtyIDs: result.changed, legacyURL: url) { id in
                if id == added.id { throw CancellationError() }
                return try staging.payload(for: id)
            }
        })
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertEqual(try Data(contentsOf: kept), Data([1]))
        let reopened = ChatHistoryPersistence()
        XCTAssertEqual(try reopened.load(legacyURL: url).count, existing.count)
        XCTAssertEqual(try reopened.loadSession(brief.id, revision: 2, legacyURL: url).messages.count, 1)
        XCTAssertEqual(try reopened.loadSession(divergent.id, revision: 2, legacyURL: url).title, "local")

        try writer.save(result.sessions, revisions: [:], forcedDirtyIDs: result.changed, legacyURL: url) {
            try staging.payload(for: $0)
        }
        let final = ChatHistoryPersistence()
        XCTAssertEqual(try final.load(legacyURL: url).count, 5)
        let restored = try final.loadSession(brief.id, revision: 3, legacyURL: url)
        XCTAssertEqual(restored.messages.first?.id, brief.messages.first?.id)
        XCTAssertEqual(restored.messages.last?.content, "reply")
        let original = try final.loadSession(divergent.id, revision: 3, legacyURL: url)
        XCTAssertTrue(original.title.hasPrefix("N分支·"))
        XCTAssertEqual(original.messages.last?.content, "local reply")
        XCTAssertEqual(try final.loadSession(branch.id, revision: 3, legacyURL: url).messages.last?.content, "imported reply")
    }
}
