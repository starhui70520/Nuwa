import Foundation
import XCTest
@testable import Nuwa

final class MigrationIntegrityTests: XCTestCase {
    func testBrowserAndChatLinkPoliciesRequireTheAppropriateOrigin() throws {
        let page = try XCTUnwrap(URL(string: "https://chat.deepseek.com/"))
        XCTAssertTrue(MigrationPolicy.permitsNavigation(page))
        XCTAssertTrue(MigrationPolicy.permitsNavigation(URL(string: "https://platform.deepseek.com/")))
        XCTAssertFalse(MigrationPolicy.permitsNavigation(URL(string: "https://other.test.invalid/")))
        XCTAssertFalse(MigrationPolicy.permitsNavigation(URL(string: "http://chat.deepseek.com/")))
        XCTAssertTrue(MigrationPolicy.permitsBridge(page: page, mainFrame: true, scheme: "https", host: "chat.deepseek.com", port: 0))
        XCTAssertFalse(MigrationPolicy.permitsBridge(page: page, mainFrame: false, scheme: "https", host: "chat.deepseek.com", port: 0))
        XCTAssertFalse(MigrationPolicy.permitsBridge(page: page, mainFrame: true, scheme: "https", host: "other.test.invalid", port: 443))
        XCTAssertFalse(MigrationPolicy.permitsBridge(page: page, mainFrame: true, scheme: "https", host: "chat.deepseek.com", port: 8443))
        XCTAssertTrue(MigrationPolicy.permitsBlob(try XCTUnwrap(URL(string: "blob:https://chat.deepseek.com/fixture")), page: page))
        XCTAssertTrue(WebLinkPolicy.allows(page))
        XCTAssertFalse(WebLinkPolicy.allows(URL(fileURLWithPath: "fixture")))
        let app = try XCTUnwrap(NuwaShareGroup.deepLinkURL(token: UUID().uuidString, mode: .chat))
        XCTAssertFalse(WebLinkPolicy.allows(app))
    }

    func testShareMustOwnACompleteMatchingManifestAndOnlyKnownTokensCanBeRemoved() throws {
        let fm = FileManager.default
        let inbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: inbox) }
        let value = UUID().uuidString
        let url = try XCTUnwrap(NuwaShareGroup.deepLinkURL(token: value, mode: .import))
        XCTAssertEqual(NuwaShareGroup.token(from: url), value)
        XCTAssertNil(NuwaShareGroup.deepLinkURL(token: "unregistered", mode: .chat))
        XCTAssertNil(NuwaShareGroup.folderURL(forToken: "not-a-uuid", in: inbox))
        let folder = try XCTUnwrap(NuwaShareGroup.folderURL(forToken: value, in: inbox))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        func write(_ token: String) throws {
            let manifest = NuwaShareGroup.HandoffManifest(token: token, mode: .import, fileNames: ["file.txt"],
                                                         text: nil, createdAt: Date().timeIntervalSince1970)
            try JSONEncoder().encode(manifest).write(to: NuwaShareGroup.manifestURL(in: folder))
        }
        try write(value)
        XCTAssertNil(NuwaShareGroup.handoff(forToken: value, in: inbox))
        try Data([1]).write(to: folder.appendingPathComponent("file.txt"))
        XCTAssertEqual(NuwaShareGroup.handoff(forToken: value, in: inbox)?.files.count, 1)
        try write(UUID().uuidString)
        XCTAssertNil(NuwaShareGroup.handoff(forToken: value, in: inbox))
        let link = UUID().uuidString
        try fm.createSymbolicLink(at: inbox.appendingPathComponent(link), withDestinationURL: folder)
        XCTAssertNil(NuwaShareGroup.folderURL(forToken: link, in: inbox))
        NuwaShareGroup.removeHandoff(forToken: link, in: inbox)
        XCTAssertTrue(fm.fileExists(atPath: folder.path))
        NuwaShareGroup.removeHandoff(forToken: value, in: inbox)
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
    }

    func testURLAndLongImageRepresentationRemainAvailable() {
        XCTAssertTrue(NuwaShareGroup.prefersURL(hasURL: true, fileURL: false, image: false, archive: false))
        XCTAssertFalse(NuwaShareGroup.prefersURL(hasURL: true, fileURL: true, image: false, archive: false))
        XCTAssertTrue(NuwaShareGroup.preserveImageSource(isPNG: true, width: 4800, height: 3600))
        XCTAssertTrue(NuwaShareGroup.preserveImageSource(isPNG: false, width: 920, height: 14400))
        XCTAssertFalse(NuwaShareGroup.preserveImageSource(isPNG: false, width: 4032, height: 3024))
    }

    func testTransferRequiresAnAcknowledgedContiguousChunkAndNeverAdvancesAReplacement() throws {
        let encoded = Data(repeating: 1, count: 24).base64EncodedString()
        var transfer = MigrationTransfer()
        XCTAssertFalse(transfer.begin(total: MigrationPolicy.maxBytes + 1))
        XCTAssertTrue(transfer.begin(total: 48))
        XCTAssertNil(transfer.reserve(encoded: encoded, loaded: 25, total: 48))
        let first = try XCTUnwrap(transfer.reserve(encoded: encoded, loaded: 24, total: 48))
        XCTAssertNil(transfer.reserve(encoded: encoded, loaded: 48, total: 48))
        XCTAssertNil(transfer.finish(total: 48))
        XCTAssertTrue(transfer.acknowledge(first.id))
        XCTAssertFalse(transfer.acknowledge(first.id))
        let second = try XCTUnwrap(transfer.reserve(encoded: encoded, loaded: 48, total: 48))
        XCTAssertTrue(transfer.acknowledge(second.id))
        XCTAssertEqual(transfer.finish(total: 48), first.id)
        XCTAssertNil(transfer.finish(total: 48))
        transfer = MigrationTransfer()
        XCTAssertTrue(transfer.begin(total: 24))
        let new = try XCTUnwrap(transfer.reserve(encoded: encoded, loaded: 24, total: 24))
        XCTAssertFalse(transfer.acknowledge(first.id))
        XCTAssertTrue(transfer.acknowledge(new.id))
    }

    func testIncompleteMigrationCannotOverwriteAnotherCompletedArchive() async throws {
        let data = try DeepSeekZipExporter.exportSessionsToZip([ChatSession(title: "fixture")])
        let writer = MigrationBlobStreamWriter()
        func append(_ bytes: Data) async -> Bool {
            await withCheckedContinuation { continuation in
                writer.appendBase64Chunk(bytes.base64EncodedString(), size: bytes.count) { continuation.resume(returning: $0) }
            }
        }
        func finish() async -> MigrationBlobStreamWriter.EndOutcome {
            await withCheckedContinuation { continuation in
                writer.finishStream { continuation.resume(returning: $0) }
            }
        }
        writer.startStream(fileName: "one.zip", total: data.count)
        let first = await append(data.prefix(24))
        let second = await append(data.dropFirst(24))
        XCTAssertTrue(first && second)
        guard case .success(let file, _) = await finish() else { return XCTFail("Expected a valid archive") }
        defer { try? FileManager.default.removeItem(at: file) }
        writer.startStream(fileName: "two.zip", total: data.count)
        _ = await append(data.prefix(24))
        guard case .failed = await finish() else { return XCTFail("Incomplete archive was published") }
        writer.startStream(fileName: "three.zip", total: data.count)
        writer.cancel()
        let cancelled = await append(data)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
