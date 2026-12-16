import XCTest
@testable import Nuwa

final class PublicationIntegrityTests: XCTestCase {
    private enum Interrupted: Error { case forced }
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func interrupt(at phase: ArchiveImportStaging.PublicationStep) throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let files = directory.appendingPathComponent("files", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("history.json")
        let keep = files.appendingPathComponent("shared.png")
        try Data([9]).write(to: keep)
        let staging = try ArchiveImportStaging(parent: directory)
        try fm.createDirectory(at: staging.images, withIntermediateDirectories: true)
        try Data([9]).write(to: staging.images.appendingPathComponent("shared.png"))
        try Data([1]).write(to: staging.images.appendingPathComponent("new.png"))
        try Data([2]).write(to: staging.images.appendingPathComponent("unused.txt"))
        let file = FileAttachment(name: "new.png", size: 1, isImage: true, localFileName: "new.png")
        let session = ChatSession(title: "incoming", messages: [ChatMessage(role: .user, content: "draft", files: [file])])
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: url)
        XCTAssertThrowsError(try staging.withJournaledFiles(
            to: files, persistence: writer, legacyURL: url, checkpoint: { step in
                if step == phase { throw Interrupted.forced }
            }, commit: {
                try writer.save([session], revisions: [:], legacyURL: url)
            }
        )) { XCTAssertTrue($0 is Interrupted) }

        // Rebuild state only from disk. There is no synchronous undo after the
        // injected interruption, just as on the next cold application launch.
        let reopened = ChatHistoryPersistence()
        let persisted = try reopened.load(legacyURL: url)
        XCTAssertEqual(persisted.count, phase == .committed ? 1 : 0)
        let pending = try reopened.pendingCleanup(legacyURL: url)
        XCTAssertEqual(pending.count, 1)
        for job in pending {
            XCTAssertFalse(job.localFileNames.contains("shared.png"))
            let keep = try reopened.referencedLocalFiles(legacyURL: url)
            try job.removeFiles(in: files, preserving: keep)
            try job.removeFiles(in: files, preserving: keep)
            try reopened.acknowledgeCleanup(job.id, legacyURL: url)
        }
        XCTAssertEqual(try Data(contentsOf: keep), Data([9]))
        XCTAssertEqual(fm.fileExists(atPath: files.appendingPathComponent("new.png").path), phase == .committed)
        XCTAssertFalse(fm.fileExists(atPath: files.appendingPathComponent("unused.txt").path))
        XCTAssertTrue(try ChatHistoryPersistence().pendingCleanup(legacyURL: url).isEmpty)
        if phase == .committed {
            let chat = try reopened.loadSession(session.id, revision: 1, legacyURL: url)
            XCTAssertEqual(chat.messages.first?.files.first?.localFileName, "new.png")
            XCTAssertEqual(try Data(contentsOf: files.appendingPathComponent("new.png")), Data([1]))
        }
    }

    func testRestartImmediatelyAfterDurableRecord() throws { try interrupt(at: .recorded) }
    func testRestartAfterFirstFileMoved() throws { try interrupt(at: .moved(1)) }
    func testRestartAfterAllFilesBeforeDatabaseCommit() throws { try interrupt(at: .moved(2)) }
    func testRestartImmediatelyAfterCommitBeforeAcknowledgement() throws { try interrupt(at: .committed) }

    func testColdLaunchRecognizesOnlyOwnUnlinkedSpoolDirectories() throws {
        let fm = FileManager.default
        func spool(_ name: String = "NuwaImport-" + UUID().uuidString) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data([3]).write(to: dir.appendingPathComponent("records"))
            return dir
        }
        let abandoned = try spool()
        let unrelated = try spool("NuwaImport-not-a-run")
        let extra = try spool()
        try Data([4]).write(to: extra.appendingPathComponent("unrelated"))
        let linked = try spool()
        try fm.createSymbolicLink(at: linked.appendingPathComponent("images"), withDestinationURL: unrelated)
        let alias = root.appendingPathComponent("NuwaImport-" + UUID().uuidString)
        try fm.createSymbolicLink(at: alias, withDestinationURL: unrelated)

        XCTAssertEqual(try ArchiveImportStaging.removeInterruptedWorkspaces(in: root), 1)
        XCTAssertEqual(try ArchiveImportStaging.removeInterruptedWorkspaces(in: root), 0)
        XCTAssertFalse(fm.fileExists(atPath: abandoned.path))
        for kept in [unrelated, extra, linked, alias] {
            XCTAssertEqual(try Data(contentsOf: kept.appendingPathComponent("records")), Data([3]))
        }
    }

    func testExistingDifferentContentIsNeverReplacedOrIncludedInCleanup() throws {
        let files = root.appendingPathComponent("files", isDirectory: true)
        let url = root.appendingPathComponent("local.json")
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: url)
        let staging = try ArchiveImportStaging(parent: root)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging.images, withIntermediateDirectories: true)
        let shared = files.appendingPathComponent("shared.png")
        try Data([1]).write(to: shared)
        try Data([2]).write(to: staging.images.appendingPathComponent("shared.png"))
        var attempted = false
        XCTAssertThrowsError(try staging.withJournaledFiles(
            to: files, persistence: writer, legacyURL: url, commit: { attempted = true }
        ))
        XCTAssertFalse(attempted)
        XCTAssertEqual(try Data(contentsOf: shared), Data([1]))
        XCTAssertTrue(try writer.pendingCleanup(legacyURL: url).isEmpty)
    }
}
