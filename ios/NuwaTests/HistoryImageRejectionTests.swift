import Foundation
import XCTest
@testable import Nuwa

final class HistoryImageRejectionTests: XCTestCase {
    private func file(_ id: String, image: Bool = true) -> FileAttachment {
        var value = FileAttachment(serverId: id, name: id + (image ? ".png" : ".pdf"), size: 10, isImage: image)
        value.serverIdScope = "scope"
        return value
    }

    private var current: [FileAttachment] { [file("now-doc", image: false), file("now-image")] }

    private func sent() throws -> [[String: Any]] {
        let old = ChatMessage(role: .user, content: "caption",
                              files: [file("kept"), file("doc", image: false), file("rejected")])
        let history = try XCTUnwrap(AIClient.buildAnthropicUserMessage(old, rejectedFileIds: [], currentScope: "scope"))
        let question = try AIClient.buildCurrentAnthropicTurn(
            ChatMessage(role: .user, content: "new", files: current), currentScope: "scope", imageCap: 3
        )
        return [
            ["role": "latest_reminder", "content": "reminder"],
            history.0,
            ["role": "assistant", "content": "answer"],
            ["role": "latest_reminder", "content": "reminder"],
            question.0,
            ["role": "assistant", "content": "prefix"]
        ]
    }

    private func rejection(_ description: String, sent: [[String: Any]], excluded: Set<String> = []) -> Error? {
        HistoryImageRejection.resolve(
            .httpError(400, description), sent: sent, current: current, excluded: excluded
        )
    }

    func testMatchesTheImageAtTheExactSentPositionIncludingReminderAndDocument() throws {
        let messages = try sent()
        for path in ["messages.1.content.2", "messages[1].content[2]"] {
            let error = try XCTUnwrap(rejection(path + ": unsupported image", sent: messages) as? AIClientError)
            guard case .unsupportedImage(let ids, _) = error else { return XCTFail("Expected one image") }
            XCTAssertEqual(ids, ["rejected"])
        }
        let now = try XCTUnwrap(rejection("messages.4.content.1: invalid image", sent: messages) as? AttachmentDeliveryError)
        XCTAssertEqual(now.fileName, "now-image.png")
    }

    func testUnknownPositionsNeverGuessANearbyImageOrDropTheWholeTurn() throws {
        let messages = try sent()
        for message in [
            "messages.0.content.0: invalid image", "messages.2.content.0: unsupported image",
            "messages.1.content.1: invalid image", "messages.1.content.3: invalid image",
            "messages.1.content.9: unsupported image", "messages.4.content.0: unsupported image",
            "messages.1.content.0 and messages.1.content.2: invalid image", "invalid image"
        ] {
            let failure = try XCTUnwrap(rejection(message, sent: messages) as? AIClientError)
            guard case .httpError(400, _) = failure else { return XCTFail("Ambiguous position was retried") }
        }
    }

    func testRepeatedOrAlreadyExcludedIDsCannotBeSilentlyRemoved() throws {
        var duplicate = try sent()
        duplicate.insert(duplicate[1], at: 2)
        let message = "messages.1.content.2: unsupported image"
        for result in [rejection(message, sent: duplicate), rejection(message, sent: try sent(), excluded: ["rejected"])] {
            let failure = try XCTUnwrap(result as? AIClientError)
            guard case .httpError(400, _) = failure else { return XCTFail("Ambiguous ID was removed") }
        }
        let old = ChatMessage(role: .user, content: "a", files: [file("reused")])
        XCTAssertNil(HistoryImageRejection.eligible(["reused"], in: [old, old], current: [], excluded: []))
        XCTAssertNil(HistoryImageRejection.eligible(["reused"], in: [old], current: [file("reused")], excluded: []))
    }

    func testExclusionAppliesToOneAttemptAndDoesNotCarryToANewRequest() throws {
        let prior = ChatMessage(role: .user, content: "old", files: [file("rejected"), file("kept")])
        let params = AIClient.StreamParams(
            history: [prior], compactions: nil, question: ChatMessage(role: .user, content: "new"),
            prefixReply: nil, useAccount: false, apiProtocol: .anthropic, baseUrl: "https://test.invalid",
            secret: UUID().uuidString, model: "demo", customSystemPrompt: "", thinkingEnabled: false,
            searchEnabled: false, wantsTitle: false, latestReminder: nil, omitExtendedFor1M: false,
            rejectedFileIds: [], imageCap: 3
        )
        var first = DirectorAttempt(params)
        let rejection = AIClientError.unsupportedImage(historyFileIds: ["rejected"], message: "")
        XCTAssertEqual(first.recover(rejection), .retry)
        XCTAssertEqual(first.recover(rejection), .stop)
        let retry = try XCTUnwrap(AIClient.buildAnthropicUserMessage(
            prior, rejectedFileIds: first.request.rejectedFileIds, currentScope: "scope"
        ))
        let parts = try XCTUnwrap(retry.0["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual((parts.first?["source"] as? [String: Any])?["file_id"] as? String, "kept")
        let next = DirectorAttempt(params)
        XCTAssertTrue(next.request.rejectedFileIds.isEmpty)
        let synthesis = DirectorContext.synthesis(from: first.request, prompt: "next", model: "second")
        XCTAssertTrue(synthesis.rejectedFileIds.isEmpty)
        let sentAgain = try XCTUnwrap(AIClient.buildAnthropicUserMessage(
            prior, rejectedFileIds: next.request.rejectedFileIds, currentScope: "scope"
        ))
        XCTAssertEqual((sentAgain.0["content"] as? [[String: Any]])?.count, 3)
    }

    func testOldGlobalCacheIsDiscardedWithoutChangingOtherPreferences() throws {
        let suite = "images-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["reused"], forKey: "nuwa_rejected_history_images")
        defaults.set(true, forKey: "unrelated")
        HistoryImageRejection.discardLegacyCache(in: defaults)
        HistoryImageRejection.discardLegacyCache(in: defaults)
        XCTAssertNil(defaults.object(forKey: "nuwa_rejected_history_images"))
        XCTAssertTrue(defaults.bool(forKey: "unrelated"))
    }
}
