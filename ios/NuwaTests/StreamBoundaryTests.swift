import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Nuwa

/// One isolated route per case. Every URL is intercepted, including unexpected
/// additional attempts. No request header, query string or body is recorded.
private final class ScriptedStream: URLProtocol {
    struct Reply: Sendable {
        let status: Int
        let body: String
        var calls = 0
    }
    static let replies = LockedState { [String: Reply]() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, host.hasSuffix(".test.invalid"),
              request.httpMethod == "POST",
              let result = Self.replies.withLock({ (entries: inout [String: Reply]) -> Reply? in
                  entries[host]?.calls += 1
                  return entries[host]
              }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard result.status != 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let mime = result.status == 200 ? "text/event-stream" : "application/json"
        guard let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": mime]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class StreamBoundaryTests: XCTestCase {
    private enum Mode { case chat, summary, studio, director }
    private let protocols: [ApiProtocol] = [.openai, .anthropic, .gemini]

    private func request(_ api: ApiProtocol, host: String) -> AIClient.StreamParams {
        AIClient.StreamParams(
            history: [], compactions: nil, question: ChatMessage(role: .user, content: "question"),
            prefixReply: nil, useAccount: false, apiProtocol: api, baseUrl: "https://" + host,
            secret: UUID().uuidString, model: "demo", customSystemPrompt: "", thinkingEnabled: true,
            searchEnabled: true, wantsTitle: false, latestReminder: nil, omitExtendedFor1M: false,
            rejectedFileIds: [], imageCap: 5, openAISearchMode: .deepseekTools, openAIIncludeThinking: true
        )
    }

    private func stream(
        _ api: ApiProtocol, _ body: String, status: Int = 200, mode: Mode = .chat,
        receive: (AIStreamEvent) -> Void = { _ in }
    ) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedStream.self]
        let session = URLSession(configuration: config)
        let host = UUID().uuidString.lowercased() + ".test.invalid"
        ScriptedStream.replies.withLock { $0[host] = .init(status: status, body: body) }
        defer {
            session.invalidateAndCancel()
            let calls = ScriptedStream.replies.withLock { $0.removeValue(forKey: host)?.calls }
            XCTAssertEqual(calls, 1, "Unexpected retry for \(api)")
        }
        var params = request(api, host: host)
        params.requiresSummaryFinish = mode == .summary
        try await AIClient.$streamSession.withValue(session) {
            switch mode {
            case .summary:
                _ = try await AIClient.collectSummary(AIClient.streamChat(params))
            case .studio:
                _ = try await CharacterCreationService.collectSingleShotText(params)
            case .director:
                _ = try await CharacterCreationService.receiveDirectorResponse(params) { receive($0) }
            case .chat:
                for try await event in AIClient.streamChat(params) { receive(event) }
            }
        }
    }

    private func complete(_ api: ApiProtocol) -> String {
        func line(_ value: String) -> String { "data: " + value + "\n\n" }
        switch api {
        case .openai:
            return line(#"{"choices":[{"delta":{"content":"partial"},"finish_reason":"stop"}]}"#)
                + line(#"{"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":23}}"#) + line("[DONE]")
        case .anthropic:
            return line(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"partial"}}"#)
                + line(#"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#)
                + line(#"{"type":"message_stop"}"#)
        case .gemini:
            return line(#"{"candidates":[{"content":{"parts":[{"text":"partial"}]},"finishReason":"STOP"}]}"#)
        }
    }

    func testValidTerminalsAndBenignTrailingFramesRemainCompatible() async throws {
        for api in protocols {
            var text = ""
            try await stream(api, complete(api) + ": ping\n\ndata: {\"error\":null}\n\n") { event in
                if case .textDelta(_, let part) = event { text += part }
            }
            XCTAssertEqual(text, "partial")
        }
    }

    func testOverloadAndGatewayFailureCannotDowngradeOrResubmitAModelRequest() async throws {
        let detail = "RESOURCE_EXHAUSTED. Too many images: max 1 images. user input too long, exceeds max 32768 tokens"
        for api in protocols {
            for code in [429, 504] {
                do {
                    try await stream(api, detail, status: code)
                    XCTFail("Unexpected success")
                } catch let error as AIClientError {
                    guard case .httpError(let actual, _) = error else { return XCTFail("Lost HTTP status") }
                    XCTAssertEqual(actual, code)
                    XCTAssertFalse(error.is32kInputLimit)
                    var turn = DirectorAttempt(request(api, host: "director.test.invalid"))
                    XCTAssertEqual(turn.recover(error), .stop)
                    XCTAssertEqual(CompactionRecovery.action(for: error), .pauseQueue)
                }
            }
        }
    }

    func testExplicitSSEErrorsAndMalformedTailInvalidateOrdinaryReplies() async throws {
        for api in protocols {
            for tail in [
                "event:error\ndata: {\"code\":\"late\"}\n\n", "event: error\n",
                "data: {\"type\":\"error\"}\n\n", "data: {\"error\":\"late\"}\n\n",
                "data: {\"error\":{\"message\":\"late\"}}\n\n", "data: incomplete {\n\n"
            ] {
                var text = ""
                do {
                    try await stream(api, complete(api) + tail) { event in
                        if case .textDelta(_, let part) = event { text += part }
                    }
                    XCTFail("A trailing error must invalidate a completed-looking turn")
                } catch AIClientError.streamError {
                    XCTAssertEqual(text, "partial")
                }
            }
        }
    }

    func testFailureFinishReasonAndNestedErrorCannotLookSuccessful() throws {
        let params = request(.openai, host: "frames.test.invalid")
        for line in [
            #"data: {"choices":[{"finish_reason":"error"}]}"#,
            #"data: {"message":{"stop_reason":"failed"}}"#,
            #"data: {"candidates":[{"finishReason":"MALFORMED_FUNCTION_CALL"}]}"#,
            #"data: {"choices":[{"delta":{"error":{"code":"other"}}}]}"#,
            #"data: {"status":504,"message":"timeout"}"#,
            #"data: {"type":"response.failed"}"#
        ] {
            var reader = StreamFrameReader()
            XCTAssertThrowsError(try reader.read(line, for: params))
        }
    }

    func testLateErrorsBlockSummaryAndStudioCompletionEvenAfterEndMarkers() async throws {
        for api in protocols {
            for mode in [Mode.summary, .studio, .director] {
                do {
                    try await stream(api, complete(api) + "event: error\ndata: [DONE]\n\n", mode: mode)
                    XCTFail("A failed response was accepted")
                } catch CompactionRejection.incomplete {
                    XCTAssertTrue(mode == .summary)
                } catch StudioResponseError.incomplete {
                    XCTAssertTrue(mode == .studio || mode == .director)
                }
            }
        }
    }

    func testConnectionLossBeforeHeadersDoesNotRepeatAPost() async throws {
        do {
            try await stream(.openai, "", status: 0)
            XCTFail("A failed post was accepted")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
    }

    func testOnlyConfirmedInputLimitsPermitCompactionResizing() {
        let size = "User input too long, exceeds max 32768 tokens"
        let denied = AIClientError.httpError(400, size)
        XCTAssertTrue(denied.is32kInputLimit)
        XCTAssertEqual(CompactionRecovery.action(for: denied), .resize)
        XCTAssertEqual(CompactionRecovery.action(for: AIClientError.httpError(413, "")), .resize)
        XCTAssertEqual(CompactionRecovery.action(for: AIClientError.httpError(400, "invalid model")), .fail)
        XCTAssertFalse(AIClientError.streamError(size).is32kInputLimit)
        let errors: [Error] = [AIClientError.streamError(size), AIClientError.interruptedStream,
                               URLError(.timedOut), CompactionRejection.incomplete]
        for error in errors {
            XCTAssertEqual(CompactionRecovery.action(for: error), .pauseQueue)
        }
    }

    func testLateErrorPersistsPartialReplyAsAnErrorAcrossReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        let user = ChatMessage(role: .user, content: "question")
        var reply = ChatMessage(parentId: user.id, role: .assistant, content: "", status: .streaming)
        do {
            try await stream(.anthropic, complete(.anthropic) + "data: {\"error\":\"late\"}\n\n") { event in
                switch event {
                case .textDelta(_, let part): reply.content += part
                case .messageDelta(let reason, _): reply.stopReason = reason
                default: break
                }
            }
            return XCTFail("Unexpected successful turn")
        } catch let error as AIClientError {
            XCTAssertEqual(reply.stopReason, "end_turn")
            reply.markStreamFailed(error.localizedDescription)
        }
        var session = ChatSession(title: "offline", rootMessageId: user.id, messages: [user, reply])
        session.ensureTreeNormalized()
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: url)
        try writer.save([session], revisions: [session.id: 1], forcedDirtyIDs: [session.id], legacyURL: url)
        let restored = try ChatHistoryPersistence().loadSession(session.id, revision: 1, legacyURL: url)
        let saved = try XCTUnwrap(restored.messages.last)
        XCTAssertEqual(saved.content, "partial")
        XCTAssertEqual(saved.status, .error)
        XCTAssertNil(saved.stopReason)
        XCTAssertFalse(saved.errorMessage?.isEmpty ?? true)
        XCTAssertTrue(AIClient.contextRounds(restored.messages).isEmpty)
    }

    func testRetryRequiresAnActualRequestNoProviderOutputAndAvailableBudget() throws {
        let sent = request(.openai, host: "options.test.invalid")
        let error = AIClientError.openAIThinkingParamRejected(message: "fixture")
        var recovery = StreamRecovery(maxRetries: 1)
        XCTAssertEqual(recovery.recover(error, sent: nil), .stop)
        recovery.observe(.historyAttachmentsOmitted(1))
        XCTAssertEqual(recovery.recover(error, sent: sent), .retry)
        let next = try XCTUnwrap(recovery.pending)
        XCTAssertFalse(next.openAIIncludeThinking)
        XCTAssertEqual(recovery.recover(AIClientError.openAISearchParamRejected(message: ""), sent: next), .stop)
        XCTAssertTrue(recovery.pending == nil)

        let events: [AIStreamEvent] = [
            .textDelta(index: 0, text: "start"), .usage(inputTokens: 10, outputTokens: nil, cachedInputTokens: nil),
            .messageDelta(stopReason: "end_turn", title: nil), .disablePrefix
        ]
        for event in events {
            var received = StreamRecovery(maxRetries: 10)
            received.observe(event)
            XCTAssertEqual(received.recover(error, sent: sent), .stop)
            XCTAssertTrue(received.pending == nil)
        }
    }

    func testCurrentAttachmentsRemainMandatoryAndLateFailuresNeverRestoreOrRefresh() throws {
        var sent = request(.openai, host: "documents.test.invalid")
        sent.openAIFileBlockStyle = .openaiNested
        sent.question.files = [FileAttachment(serverId: "document", name: "sample.pdf", size: 32, isImage: false)]
        let denied = AIClientError.openAIFileBlockRejected(message: "")
        let stale = AIClientError.invalidatedFiles(["document"], message: "")
        var recovery = StreamRecovery(maxRetries: 4)
        XCTAssertEqual(recovery.recover(denied, sent: sent), .stop)
        let detail = try XCTUnwrap(recovery.attachmentFailure(denied, current: sent.question.files, baseURL: sent.baseUrl))
        XCTAssertTrue(detail.contains("sample.pdf"))
        XCTAssertEqual(recovery.recover(stale, sent: sent), .refresh(["document"]))
        XCTAssertEqual(recovery.recover(stale, sent: sent), .stop)
        var late = StreamRecovery(maxRetries: 4)
        late.observe(.textDelta(index: 0, text: "partial"))
        XCTAssertEqual(late.recover(stale, sent: sent), .stop)
        XCTAssertNil(late.attachmentFailure(stale, current: sent.question.files, baseURL: sent.baseUrl))
        sent.question.files = ["a.png", "b.png"].map { FileAttachment(name: $0, size: 1, isImage: true) }
        let limit = AIClientError.tooManyImages(maxImages: 1, message: "")
        var images = StreamRecovery(maxRetries: 3)
        XCTAssertEqual(images.recover(limit, sent: sent), .stop)
        XCTAssertTrue(images.attachmentFailure(limit, current: sent.question.files, baseURL: sent.baseUrl)?.contains("b.png") == true)
    }
}
