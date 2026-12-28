//
//  StreamBoundaryTests.swift
//  NuwaTests
//
//  模块职责：验证 OpenAI / Anthropic / Gemini 三大协议 SSE 流边界容错与失败关闭（Fail-Closed）不变量：良性尾部心跳兼容、
//           限流/网关超时防误降级、流尾显式错误或畸形帧作废已收文本、异常终止原因拦截、断连零自动重发、
//           32K 输入超限压缩判定以及 `StreamRecovery` 输出锁与当前附件强制保留策略。
//  调用链与依赖：StreamBoundaryTests -> ScriptedStream (URLProtocol) -> AIClient / CharacterCreationService /
//              StreamFrameReader / DirectorAttempt / CompactionRecovery / ChatHistoryPersistence / StreamRecovery。
//  核心约束：
//  1. 即使已收到正常结束标记，只要后续紧跟 SSE `event: error`、错误 JSON 或截断畸形帧，Chat / Summary / Studio / Director 均须判定本轮失败；
//     持久化落盘的半截失败消息状态为 `.error`、清空 `stopReason` 且不进入后续 `AIClient.contextRounds` 上下文；
//  2. HTTP 429 / 504 或流内错误文本中即使包含“32768 tokens”或“Too many images”字样，也严禁触发参数降级、模型重提或压缩分块缩放；
//  3. `StreamRecovery` 仅在已发出真实请求、尚未收到任何服务端输出事件且重试预算充足时允许重试；当前轮附件遭拒或超限时直接失败并向用户指出具体文件名。
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Nuwa

/// 多协议 SSE 流边界帧解析、流尾迟到错误作废、限流防重提与流恢复前置条件测试套件。
final class StreamBoundaryTests: XCTestCase {
    /// 被测流消费模式：常规对话、压缩摘要、角色工坊单轮生成与群像导演流。
    private enum Mode { case chat, summary, studio, director }
    private let protocols: [ApiProtocol] = [.openai, .anthropic, .gemini]

    /// 通过一次性虚拟主机发送单轮流请求，并在退出时强制断言底层恰好只发生过 1 次 HTTP POST（无意外自动重试）。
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
        var params = ScriptedStream.request(api, host: host)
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

    func testQuotaOnlyAdvancesOnRejectionBeforeAnAcceptedStream() async {
        for api in protocols {
            let errorFrame = "data: {\"error\":{\"message\":\"insufficient_quota\"}}\n\n"
            let cases = [(402, "{\"error\":{\"message\":\"insufficient_quota\"}}", true),
                         (200, errorFrame, false), (200, ScriptedStream.complete(api) + errorFrame, false)]
            for (status, body, eligible) in cases {
                var attempt = ChatQuotaAttempt()
                do {
                    try await stream(api, body, status: status) { attempt.observe($0) }
                    XCTFail("Expected a rejected or failed stream")
                } catch {
                    XCTAssertEqual(attempt.canAdvance(error, hasNext: true), eligible, "\(api) \(status)")
                }
            }
        }
    }

    /// 验证三大协议正常结束帧之后附带 `: ping` 注释行与 `{"error":null}` 空错误字段时保持兼容且正文完整。
    func testValidTerminalsAndBenignTrailingFramesRemainCompatible() async throws {
        for api in protocols {
            var text = ""
            try await stream(api, ScriptedStream.complete(api) + ": ping\n\ndata: {\"error\":null}\n\n") { event in
                if case .textDelta(_, let part) = event { text += part }
            }
            XCTAssertEqual(text, "partial")
        }
    }

    /// 验证 HTTP 429 与 504 即使响应体包含图片超限或 32K Token 超长文案，也不会被误判为输入超限，不触发导演降级重发且令压缩队列暂停。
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
                    var turn = DirectorAttempt(ScriptedStream.request(api, host: "director.test.invalid"))
                    XCTAssertEqual(turn.recover(error), .stop)
                    XCTAssertEqual(CompactionRecovery.action(for: error), .pauseQueue)
                }
            }
        }
    }

    /// 验证正常完成报文尾部追加显式 `event: error`、错误对象或未闭合畸形 JSON 时，普通聊天流必定抛出 `streamError` 使该轮作废。
    func testExplicitSSEErrorsAndMalformedTailInvalidateOrdinaryReplies() async throws {
        for api in protocols {
            for tail in [
                "event:error\ndata: {\"code\":\"late\"}\n\n", "event: error\n",
                "data: {\"type\":\"error\"}\n\n", "data: {\"error\":\"late\"}\n\n",
                "data: {\"error\":{\"message\":\"late\"}}\n\n", "data: incomplete {\n\n"
            ] {
                var text = ""
                do {
                    try await stream(api, ScriptedStream.complete(api) + tail) { event in
                        if case .textDelta(_, let part) = event { text += part }
                    }
                    XCTFail("A trailing error must invalidate a completed-looking turn")
                } catch AIClientError.streamError {
                    XCTAssertEqual(text, "partial")
                }
            }
        }
    }

    /// 验证 `StreamFrameReader` 对失败类 `finish_reason` / `stop_reason`、畸形函数调用、嵌套 `delta.error`、内嵌 504 状态及 `response.failed` 帧一律抛错拒绝。
    func testFailureFinishReasonAndNestedErrorCannotLookSuccessful() throws {
        let params = ScriptedStream.request(.openai, host: "frames.test.invalid")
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

    /// 验证在协议结束帧之后才到达的 `event: error` 同样会阻断 Summary、Studio 与 Director 三种高完整性模式成功完成。
    func testLateErrorsBlockSummaryAndStudioCompletionEvenAfterEndMarkers() async throws {
        for api in protocols {
            for mode in [Mode.summary, .studio, .director] {
                do {
                    try await stream(api, ScriptedStream.complete(api) + "event: error\ndata: [DONE]\n\n", mode: mode)
                    XCTFail("A failed response was accepted")
                } catch CompactionRejection.incomplete {
                    XCTAssertTrue(mode == .summary)
                } catch StudioResponseError.incomplete {
                    XCTAssertTrue(mode == .studio || mode == .director)
                }
            }
        }
    }

    /// 验证响应头到达前发生底层网络连接断开（`networkConnectionLost`）时直接向上抛错，绝不静默重发第二次 POST。
    func testConnectionLossBeforeHeadersDoesNotRepeatAPost() async throws {
        do {
            try await stream(.openai, "", status: 0)
            XCTFail("A failed post was accepted")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
    }

    /// 验证仅明确的 HTTP 400 32K 输入超限与 HTTP 413 允许触发压缩目标拆小（`.resize`），其他 400 失败而流中断/超时则暂停队列。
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

    /// 验证流尾错误在保留已收半截文本的同时将消息持久化为 `.error` 状态、抹除 `stopReason`，重开数据库后不会被当作有效历史上下文发给后续对话。
    func testLateErrorPersistsPartialReplyAsAnErrorAcrossReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        let user = ChatMessage(role: .user, content: "question")
        var reply = ChatMessage(parentId: user.id, role: .assistant, content: "", status: .streaming)
        do {
            try await stream(.anthropic, ScriptedStream.complete(.anthropic) + "data: {\"error\":\"late\"}\n\n") { event in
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

    /// 验证 `StreamRecovery` 仅在请求已发出、仅含本地历史附件省略提示且预算未耗尽时允许降级重试；一旦收到任何文本、用量、结束增量或前缀禁用事件即刻锁死重试。
    func testRetryRequiresAnActualRequestNoProviderOutputAndAvailableBudget() throws {
        let sent = ScriptedStream.request(.openai, host: "options.test.invalid")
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

    /// 验证当前轮文档或超额图片不可静默剥离并能生成定位到具体文件名的错误提示，过期附件最多刷新一次，且流开始输出后发生的迟到失效不再刷新或报附件错误。
    func testCurrentAttachmentsRemainMandatoryAndLateFailuresNeverRestoreOrRefresh() throws {
        var sent = ScriptedStream.request(.openai, host: "documents.test.invalid")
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
