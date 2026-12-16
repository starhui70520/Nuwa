import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Nuwa

final class StreamRetryTests: XCTestCase {
    private let lengthError = "user input too long, exceeds max 32768 tokens"
    private let rejection = "messages.0.content.0: unsupported image"

    private func file(_ id: String, in params: AIClient.StreamParams, image: Bool = true) -> FileAttachment {
        var file = FileAttachment(serverId: "file-fixture-" + id, name: id + (image ? ".png" : ".pdf"), size: 8, isImage: image)
        file.serverIdScope = AIClient.providerScope(
            apiProtocol: params.apiProtocol, useAccount: false, baseUrl: params.baseUrl, secret: params.secret
        )
        return file
    }

    // The final scripted response is always success. A no-retry case must
    // actually terminate on the earlier failure without consuming it.
    private func send(
        _ api: ApiProtocol, failures: [String], expectSuccess: Bool = true,
        configure: (inout AIClient.StreamParams) -> Void
    ) async throws -> [ScriptedStream.Observation] {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedStream.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let host = "capture." + UUID().uuidString.lowercased() + ".test.invalid"
        var params = ScriptedStream.request(api, host: host)
        configure(&params)
        ScriptedStream.replies.withLock {
            $0[host] = .init(status: 200, body: ScriptedStream.complete(api), failures: failures)
        }
        defer { ScriptedStream.replies.withLock { $0[host] = nil } }
        let request = params
        do {
            try await AIClient.$streamSession.withValue(session) {
                _ = try await CharacterCreationService.receiveDirectorResponse(
                    request, refresh: { _, previous in (previous.history, previous.question) }
                ) { _ in }
            }
            XCTAssertTrue(expectSuccess, "A non-recoverable failure reached the success response")
        } catch is AIClientError {
            XCTAssertFalse(expectSuccess, "A changed request should have reached the success response")
        }
        let result = try XCTUnwrap(ScriptedStream.replies.withLock { $0[host] })
        XCTAssertEqual(result.calls, failures.count + (expectSuccess ? 1 : 0))
        XCTAssertEqual(result.calls, result.observations.count)
        return result.observations
    }

    private func attach(_ params: inout AIClient.StreamParams) {
        let earlier = ["old", "middle", "latest"].map { file($0, in: params) }
        params.history = [
            ChatMessage(role: .user, content: "history", files: earlier),
            ChatMessage(role: .assistant, content: "reply")
        ]
        let current = ["current1", "current2"].map { file($0, in: params) }
        params.question.files = current
    }

    func testConsecutiveRefusalsOnlyNarrowActualHistoryAndKeepAllCurrentImages() async throws {
        let events = try await send(.anthropic, failures: [rejection, rejection]) { params in
            attach(&params)
            params.imageCap = 4
        }
        let current = ["file-fixture-current1", "file-fixture-current2"]
        XCTAssertEqual(events.map(\.files), [
            ["file-fixture-middle", "file-fixture-latest"] + current,
            ["file-fixture-latest"] + current, current
        ])
    }

    func testReducedLimitThenRefusalCannotRefillVacancyWithOlderImages() async throws {
        let result = try await send(.anthropic, failures: ["Too many images: max 3 images", rejection]) {
            attach(&$0)
        }
        let current = ["file-fixture-current1", "file-fixture-current2"]
        XCTAssertEqual(result.map(\.files), [
            ["file-fixture-old", "file-fixture-middle", "file-fixture-latest"] + current,
            ["file-fixture-latest"] + current, current
        ])
    }

    func testOpenAIInlineFallbackCannotBringBackAnOlderImageOutsideTheInitialLimit() async throws {
        let data = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let name = UUID().uuidString + ".png"
        let url = AttachmentStore.filesDirectory.appendingPathComponent(name)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let older = FileAttachment(name: name, size: data.count, isImage: true, mimeType: "image/png", localFileName: name)
        let result = try await send(.openai, failures: ["unsupported content type file"]) { params in
            let recent = file("latest", in: params)
            params.imageCap = 1
            params.openAIFileBlockStyle = .openaiNested
            params.history = [
                ChatMessage(role: .user, content: "first", files: [older]),
                ChatMessage(role: .assistant, content: "reply"),
                ChatMessage(role: .user, content: "last", files: [recent]),
                ChatMessage(role: .assistant, content: "reply")
            ]
        }
        XCTAssertEqual(result.map(\.files), [["file-fixture-latest"], []])
    }

    func testAdvertisedCapMustRemoveASentImageWithoutRemovingCurrentFiles() async throws {
        for api: ApiProtocol in [.anthropic, .openai] {
            for cap in [1, 2, 4] {
                let result = try await send(api, failures: ["Too many images: max \(cap) images"], expectSuccess: false) {
                    attach(&$0)
                    $0.history = []
                }
                XCTAssertEqual(result.map(\.files), [["file-fixture-current1", "file-fixture-current2"]])
            }
        }
    }

    func testDisabledSearchAndAbsentThinkingOptionsCannotReplayTheSameRequest() async throws {
        for api: ApiProtocol in [.openai, .gemini] {
            for failure in [lengthError, "tools not supported", "unknown parameter thinking and thinkingConfig"] {
                let result = try await send(api, failures: [failure], expectSuccess: false) {
                    $0.openAISearchMode = .none
                    $0.searchEnabled = false
                    $0.openAIIncludeThinking = false
                    $0.thinkingEnabled = false
                }
                XCTAssertEqual(result.map(\.hasSearch), [false])
                XCTAssertEqual(result.map(\.hasThinking), [false])
            }
        }
        let document = try await send(.anthropic, failures: [lengthError], expectSuccess: false) { params in
            params.searchEnabled = false
            let doc = file("document", in: params, image: false)
            params.question.files = [doc]
        }
        XCTAssertEqual(document.map(\.hasSearch), [false])
    }

    func testLongContextCanRetryWhenItActuallyRemovesTools() async throws {
        for api: ApiProtocol in [.anthropic, .openai, .gemini] {
            let result = try await send(api, failures: [lengthError]) { _ in }
            XCTAssertEqual(result.map(\.hasSearch), [true, false])
        }
    }

    func testNestedCompatibilityRetriesUseTheMostRecentSerializedOptions() async throws {
        let gemini = try await send(.gemini, failures: ["google_search not supported", lengthError], expectSuccess: false) { _ in }
        XCTAssertEqual(gemini.map(\.hasSearch), [true, false])
        let noThinking = try await send(.gemini, failures: ["unsupported thinkingConfig", lengthError]) { _ in }
        XCTAssertEqual(noThinking.map(\.hasThinking), [true, false, false])
        XCTAssertEqual(noThinking.map(\.hasSearch), [true, true, false])
        let openAI = try await send(.openai, failures: ["unknown stream_options", "unsupported parameter thinking"]) { _ in }
        XCTAssertEqual(openAI.map(\.hasUsage), [true, false, false])
        XCTAssertEqual(openAI.map(\.hasThinking), [true, true, false])
    }

    func testUnchangedFileRefreshDoesNotIssueAnotherPost() async throws {
        let result = try await send(.anthropic, failures: ["invalid file_id: file-fixture-old"], expectSuccess: false) { params in
            let existing = file("old", in: params)
            XCTAssertFalse(AttachmentRecovery.changesReference("file-fixture-old", replacing: existing))
            XCTAssertFalse(AttachmentRecovery.changesReference(" ", replacing: existing))
            XCTAssertTrue(AttachmentRecovery.changesReference("file-fixture-fresh", replacing: existing))
            params.question.files = [existing]
        }
        XCTAssertEqual(result.map(\.files), [["file-fixture-old"]])
    }

    func testCanonicalBodyAlreadySentInThisAttemptCannotBeReplayedAfterAnotherVariant() throws {
        let scope = StreamRequestScope()
        let first: [String: Any] = ["messages": [["role": "user", "content": "body"]], "stream": true]
        let equivalent: [String: Any] = ["stream": true, "messages": [["content": "body", "role": "user"]]]
        _ = try scope.encode(first, images: scope.beginImages(), canDropExtendedFields: false)
        _ = try scope.encode(["messages": []], images: scope.beginImages(), canDropExtendedFields: false)
        XCTAssertThrowsError(try scope.encode(equivalent, images: scope.beginImages(), canDropExtendedFields: false))
        let nextSend = StreamRequestScope()
        XCTAssertNoThrow(try nextSend.encode(equivalent, images: nextSend.beginImages(), canDropExtendedFields: false))
    }

    func testImageIdentitySurvivesReferenceRefreshButCannotMoveToAnotherPosition() throws {
        let scope = StreamRequestScope()
        let first = scope.beginImages()
        var image = FileAttachment(serverId: "file-fixture-before", name: "same.png", size: 8, isImage: true)
        first.turn(1).included(image, at: 2)
        _ = try scope.encode(["attempt": 1], images: first, canDropExtendedFields: false)
        image.serverId = "file-fixture-after"
        let retry = scope.beginImages()
        XCTAssertTrue(retry.turn(1).allows(image, at: 2))
        XCTAssertFalse(retry.turn(0).allows(image, at: 2))
        XCTAssertFalse(retry.turn(1).allows(image, at: 1))
        let replacement = FileAttachment(serverId: image.serverId, name: image.name, size: 8, isImage: true)
        XCTAssertFalse(retry.turn(1).allows(replacement, at: 2))
        _ = try scope.encode(["attempt": 2], images: retry, canDropExtendedFields: false)
        XCTAssertFalse(scope.beginImages().turn(1).allows(image, at: 2))
    }
}
