import CryptoKit
import Foundation
import XCTest
@testable import Nuwa

/// These four synthetic backups were produced by the respective platform
/// exporters. Keep each test independent of the other platforms and the app's
/// own attachment directory.
final class ArchiveInteroperabilityTests: XCTestCase {
    func testAndroidFullBackup() throws { try verify("android-full") }
    func testHarmonyFullBackup() throws { try verify("harmony-full") }
    func testIOSFullBackup() throws { try verify("ios-full") }
    func testWebFullBackup() throws { try verify("web-full") }

    private func verify(_ name: String) throws {
        let bundle = Bundle(for: ArchiveInteroperabilityTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "zip", subdirectory: "Fixtures"))
        let batch = try DeepSeekZipImporter.prepareArchive(Data(contentsOf: url))
        XCTAssertEqual(batch.records.count, 1)
        let metadata = try XCTUnwrap(batch.records.first)
        let stage = try XCTUnwrap(batch.staging).open()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = try stage.withPublishedImages(to: directory) { try stage.materialize(metadata) }
        guard chat.messages.count == 8 else { return XCTFail("Expected eight messages") }

        XCTAssertEqual(chat.compactions?.count, 1)
        let span = try XCTUnwrap(chat.compactions?.first)
        XCTAssertEqual(span.startMessageId, chat.messages[0].id)
        XCTAssertEqual(span.endMessageId, chat.messages[3].id)
        XCTAssertEqual(span.archiveCreatedAtMS, 1_767_323_045_987)
        XCTAssertEqual(chat.archiveCompactionsUpdatedAtMS, 1_767_323_045_987)
        for timestamp in [chat.createdAt, chat.updatedAt, chat.messages[0].createdAt] {
            XCTAssertEqual(timestamp.timeIntervalSince1970, 1_767_323_045.987, accuracy: 0.0001)
        }
        XCTAssertNotEqual(chat.autoCompact, true)

        let files = chat.messages[0].files
        guard files.count == 2 else { return XCTFail("Expected a document and an image") }
        XCTAssertFalse(files[0].isImage)
        XCTAssertEqual(files[0].excludeFromMemory, true)
        XCTAssertTrue(files[1].isImage)
        XCTAssertTrue(files.allSatisfy { $0.serverId == nil && $0.serverIdScope == nil })
        let visible = try XCTUnwrap(AIClient.contextRounds(chat.messages).first?.question.files)
        XCTAssertEqual(visible.map(\.id), [files[1].id])

        func digest(_ file: FileAttachment) throws -> String {
            let filename = try XCTUnwrap(file.localFileName)
            let bytes = try Data(contentsOf: directory.appendingPathComponent(filename))
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        XCTAssertEqual(try digest(files[0]), "412278f6354d29a123ad5eec164bffedfceb36b06b3612d436d9277a2b114441")
        XCTAssertEqual(try digest(files[1]), "431ced6916a2a21a156e38701afe55bbd7f88969fbbfc56d7fe099d47f265460")
    }
}
