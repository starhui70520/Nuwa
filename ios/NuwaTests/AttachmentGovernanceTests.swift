//
//  AttachmentGovernanceTests.swift
//  NuwaTests
//
//  模块职责：验证 OpenAI / Anthropic / Gemini 三大协议下附件序列化治理、作用域隔离、字节与视觉配额上限、
//           过期 `file_id` 精确识别与恢复候选过滤，以及 Chat / Summary / Studio / Director 四类流式收集器的终止校验。
//  调用链与依赖：AttachmentGovernanceTests -> FixtureSSE (URLProtocol) -> AIClient / CharacterCreationService /
//              AttachmentPolicy / AttachmentRecovery / AttachmentUploadKey / ContextCompaction / TurnContext。
//  核心约束：
//  1. 任何当前轮次附件一旦不可读、跨作用域（`serverIdScope` 不匹配）、超图片配额或处于纯内联降级但为文档，必须失败关闭（Fail-Closed），绝不静默丢弃；
//  2. 历史轮次不可达附件单独通过 `.historyAttachmentsOmitted` 计数上报，不得阻断当前提问送达，且未带作用域的旧 `serverId` 永不跨账号泄露；
//  3. Summary 与 Studio 收集器必须拒绝截断（`length`/`max_tokens`）、内容过滤、拒答、模板占位块及流尾错误，而普通对话保留截断续写能力。
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Nuwa

/// 任务级内存态 SSE 协议拦截器：通过虚拟子域名（`<mode>.<api>.test.invalid`）驱动三种协议下的正常回显、
/// 截断、安全拦截、流中断、迟到错误、过期 `file_id`（HTTP 410）及 `stream_options` 兼容性错误（HTTP 400），无需真实网络与凭据。
private final class FixtureSSE: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            guard let url = request.url, let host = url.host, host.hasSuffix(".test.invalid"),
                  request.httpMethod == "POST" else { throw URLError(.badURL) }
            let object: Any
            if let data = request.httpBody {
                object = try JSONSerialization.jsonObject(with: data)
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                object = try JSONSerialization.jsonObject(with: stream)
            } else {
                throw URLError(.zeroByteResource)
            }
            guard let body = object as? [String: Any], let turns = (body["contents"] ?? body["messages"]) as? [[String: Any]],
                  let user = turns.last(where: { ($0["role"] as? String) == "user" }) else {
                throw URLError(.cannotParseResponse)
            }
            let echoRequest = host.hasPrefix("request.") || host.hasPrefix("legacyusage.")
            let echo = String(decoding: try JSONSerialization.data(withJSONObject: echoRequest ? body : user), as: UTF8.self)
            func frame(_ json: [String: Any]) throws -> String {
                let payload = try JSONSerialization.data(withJSONObject: json)
                return "data: \(String(decoding: payload, as: UTF8.self))\n\n"
            }
            let interrupted = host.hasPrefix("interrupted.")
            var stream: String
            if host.contains(".gemini.") {
                var candidate: [String: Any] = ["content": ["parts": [["text": echo]]]]
                if !interrupted { candidate["finishReason"] = host.hasPrefix("truncated.") ? "MAX_TOKENS" : "STOP" }
                stream = try frame(["candidates": [candidate]])
                if host.hasPrefix("blocked.") { stream += try frame(["promptFeedback": ["blockReason": "SAFETY"]]) }
                if host.hasPrefix("late.") { stream += "event: error\n" + (try frame(["code": "late"])) }
            } else if host.contains(".anthropic.") {
                stream = try frame(["type": "content_block_delta", "index": 0,
                                    "delta": ["type": "text_delta", "text": echo]])
                if !interrupted {
                    if host.hasPrefix("template.") {
                        stream += try frame(["type": "content_block_start", "index": 1,
                                             "content_block": ["type": "text", "text": "placeholder", "is_template": true]])
                    }
                    if !host.hasPrefix("missing.") {
                        let reason = host.hasPrefix("filtered.") ? "refusal" : host.hasPrefix("truncated.") ? "max_tokens" : "end_turn"
                        stream += try frame(["type": "message_delta", "delta": ["stop_reason": reason]])
                    }
                    stream += try frame(["type": "message_stop"])
                }
            } else {
                stream = try frame(["choices": [["index": 0, "delta": ["content": echo]]]])
                if !interrupted {
                    if host.hasPrefix("directorerror.") {
                        let call = "<call_character name=\"A\"><prompt>Say hello</prompt></call_character> This must not trigger an early exit."
                        stream = try frame(["choices": [["index": 0, "delta": ["content": call]]]])
                        stream += try frame(["error": ["message": "late error"]])
                    }
                    if host.hasPrefix("blank.") {
                        stream = try frame(["choices": [["index": 0, "delta": ["content": echo], "finish_reason": ""]]])
                    }
                    if host.hasPrefix("empty.") { stream = "" }
                    if host.hasPrefix("late.") { stream += "event: error\n" + (try frame(["code": "late"])) }
                    if host.hasPrefix("refusal.") {
                        stream += try frame(["choices": [["index": 0, "delta": ["refusal": "declined"]]]])
                    }
                    if host.hasPrefix("malformed.") { stream += "data: incomplete {\n\n" }
                    if !host.hasPrefix("missing.") {
                        let reason = host.hasPrefix("truncated.") ? "length"
                            : host.hasPrefix("filtered.") ? "content_filter" : host.hasPrefix("tool.") ? "tool_calls" : "stop"
                        stream += try frame(["choices": [["index": 0, "delta": [:], "finish_reason": reason]]])
                    }
                    if host.hasPrefix("blank.") {
                        stream += try frame(["choices": [["index": 0, "delta": [:], "finish_reason": "   "]]])
                    }
                    if host.hasPrefix("usage."), let options = body["stream_options"] as? [String: Bool],
                       options["include_usage"] == true {
                        stream += try frame(["choices": [], "usage": ["prompt_tokens": 12, "completion_tokens": 23]])
                    }
                    stream += "data: [DONE]\n\n"
                }
            }
            let expired = host.hasPrefix("expired.")
            if expired {
                stream = "{\"padding\":\"" + String(repeating: "前", count: 1200)
                    + "\",\n\"error\":{\"message\":\"file_id file-second expired\"}}"
            }
            let unsupported = host.hasPrefix("legacyusage.") && body["stream_options"] != nil
            if unsupported { stream = #"{"error":{"message":"unknown parameter stream_options"}}"# }
            guard let response = HTTPURLResponse(url: url, statusCode: expired ? 410 : (unsupported ? 400 : 200), httpVersion: nil,
                                                 headerFields: ["Content-Type": "text/event-stream"]) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(stream.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

/// 多协议附件投递治理、配额边界、失效恢复与 SSE 流式终止完整性测试套件。
final class AttachmentGovernanceTests: XCTestCase {
    /// 被测流式响应消费端类型：上下文压缩摘要、导演编排流、角色工坊单次生成与常规聊天流。
    private enum Collector { case summary, director, studio, chat }

    /// 使用挂载了 `FixtureSSE` 的临时 `URLSession` 发起单轮请求，并按选定收集器解析回显 JSON 或流事件摘要。
    private func send(
        _ api: ApiProtocol, files: [FileAttachment] = [], text: String = "question",
        mode: String = "complete", style: OpenAIFileBlockStyle = .deepseekFlat,
        inlineOnly: Bool = false, imageCap: Int = 2, history: [ChatMessage] = [], expectedOmissions: Int = 0,
        collector: Collector = .summary, reminder: String? = nil, prefix: ChatMessage? = nil
    ) async throws -> [String: Any] {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureSSE.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let base = "https://\(mode).\(api.rawValue).test.invalid"
        let nonce = UUID().uuidString
        let scope = AIClient.providerScope(apiProtocol: api, useAccount: false, baseUrl: base, secret: nonce)
        let prepared = files.map { source in
            var file = source
            if file.serverId != nil && file.serverIdScope == nil { file.serverIdScope = scope }
            return file
        }
        let params = AIClient.StreamParams(
            history: history, compactions: nil, question: ChatMessage(role: .user, content: text, files: prepared),
            prefixReply: prefix, useAccount: false, apiProtocol: api, baseUrl: base, secret: nonce,
            model: "fixture", customSystemPrompt: "", thinkingEnabled: false, searchEnabled: false,
            wantsTitle: false, latestReminder: reminder, omitExtendedFor1M: true, rejectedFileIds: [], imageCap: imageCap,
            openAIFileBlockStyle: style, openAIForceInlineFallback: inlineOnly, requiresSummaryFinish: collector == .summary
        )
        let echo = try await AIClient.$streamSession.withValue(session) {
            if collector == .studio { return try await CharacterCreationService.collectSingleShotText(params) }
            if collector == .director {
                try await CharacterCreationService.receiveDirectorResponse(params) { _ in }
                return "{}"
            }
            let events = AIClient.streamChat(params)
            if collector == .chat {
                var result = [String: Any]()
                for try await event in events {
                    if case .messageDelta(let stop, _) = event, let stop { result["reason"] = stop }
                    if case .usage(let input, let output, _) = event {
                        result["input"] = input
                        result["output"] = output
                    }
                }
                return String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
            }
            if expectedOmissions == 0 { return try await AIClient.collectSummary(events) }
            var result: [AIStreamEvent] = []
            var omitted = 0
            for try await event in events {
                if case .historyAttachmentsOmitted(let count) = event { omitted += count }
                result.append(event)
            }
            XCTAssertEqual(omitted, expectedOmissions)
            let captured = result
            return try await AIClient.collectSummary(AsyncThrowingStream { sink in
                for event in captured { sink.yield(event) }
                sink.finish()
            })
        }
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(echo.utf8)) as? [String: Any])
    }

    /// 在 `AttachmentStore.filesDirectory` 下写入临时 PDF 测试文件并注册 teardown 清理，返回对应 `FileAttachment`。
    private func localPDF(_ data: Data) throws -> FileAttachment {
        let name = "delivery-\(UUID().uuidString).pdf"
        let url = AttachmentStore.filesDirectory.appendingPathComponent(name)
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return FileAttachment(name: name, size: data.count, isImage: false, mimeType: "application/pdf", localFileName: name)
    }

    /// 验证 OpenAI（扁平 DeepSeek 风格与嵌套 OpenAI 风格）及 Anthropic 序列化请求体完整包含当前轮所有文档与图片 `file_id`。
    func testSerializedOpenAIAndAnthropicRequestsContainEveryCurrentFile() async throws {
        let pdf = FileAttachment(serverId: "file-pdf", name: "notes.pdf", size: 3, isImage: false)
        let image = FileAttachment(serverId: "file-img", name: "image.png", size: 4, isImage: true)
        for style in [OpenAIFileBlockStyle.deepseekFlat, .openaiNested] {
            let user = try await send(.openai, files: [pdf, image], text: "", style: style)
            let content = try XCTUnwrap(user["content"] as? [[String: Any]])
            let ids = content.compactMap {
                style == .deepseekFlat ? $0["file_id"] as? String : ($0["file"] as? [String: Any])?["file_id"] as? String
            }
            XCTAssertEqual(ids, ["file-pdf", "file-img"])
        }
        let user = try await send(.anthropic, files: [pdf, image])
        let blocks = try XCTUnwrap(user["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.compactMap { ($0["source"] as? [String: Any])?["file_id"] as? String }, ["file-pdf", "file-img"])
        XCTAssertEqual(blocks.last?["text"] as? String, "question")
    }

    /// 验证 Gemini 协议将本地文件编码为 Base64 `inlineData`，且当同轮第二个附件本地缺失时整轮请求失败关闭。
    func testGeminiUsesActualBytesAndRejectsAnUnreadableSecondFile() async throws {
        let data = Data("synthetic pdf".utf8)
        let good = try localPDF(data)
        let user = try await send(.gemini, files: [good], text: "")
        let parts = try XCTUnwrap(user["parts"] as? [[String: Any]])
        XCTAssertEqual((parts.first?["inlineData"] as? [String: Any])?["data"] as? String, data.base64EncodedString())
        let missing = FileAttachment(name: "missing.pdf", size: 12, isImage: false, mimeType: "application/pdf")
        do {
            _ = try await send(.gemini, files: [good, missing])
            XCTFail("A partially delivered turn must fail")
        } catch let error as AttachmentDeliveryError {
            XCTAssertEqual(error.fileName, missing.name)
        }
    }

    /// 验证跨作用域 `serverId`、超出 `imageCap` 或内联回退模式下的文档附件均触发 `AttachmentDeliveryError`，绝不静默漏发。
    func testNoFallbackSilentlyOmitsAnAttachment() async throws {
        let good = FileAttachment(serverId: "file-good", name: "read.pdf", size: 12, isImage: false)
        let wrong = FileAttachment(serverId: "file-foreign", serverIdScope: "foreign", name: "other.pdf", size: 12, isImage: false)
        let image = FileAttachment(serverId: "file-image", name: "image.png", size: 12, isImage: true)
        for api in [ApiProtocol.anthropic, .openai] {
            for files in [[good, wrong], [image]] {
                do {
                    _ = try await send(api, files: files, imageCap: 0)
                    XCTFail("Scope and image limits must be enforced")
                } catch let error as AttachmentDeliveryError {
                    XCTAssertEqual(error.fileName, files.last?.name)
                }
            }
        }
        do {
            _ = try await send(.openai, files: [good], inlineOnly: true)
            XCTFail("An inline-only retry cannot send a document placeholder")
        } catch let error as AttachmentDeliveryError {
            XCTAssertEqual(error.fileName, good.name)
        }
    }

    /// 验证 OpenAI 兼容后端发送空字符串或纯空白 `finish_reason` 时不会提前中断或抹除已完成的四类流响应。
    func testBlankFinishDoesNotStopOrEraseCompletedStreams() async throws {
        for collector in [Collector.summary, .studio, .director, .chat] {
            let answer = try await send(.openai, mode: "blank", collector: collector)
            if collector == .chat { XCTAssertEqual(answer["reason"] as? String, "end_turn") }
        }
    }

    /// 验证即使 HTTP 410 多行错误响应前部填充超过 1200 个多字节字符，解析器仍能精确定位唯一过期的 `file_id`。
    func testMultilineErrorFindsExactlyTheExpiredFileBeyondInitialPadding() async throws {
        let files = ["file-first", "file-second"].map {
            FileAttachment(serverId: $0, name: "example.pdf", size: 12, isImage: false)
        }
        for api in [ApiProtocol.openai, .anthropic] {
            do {
                _ = try await send(api, files: files, mode: "expired")
                XCTFail("Expired file was accepted")
            } catch AIClientError.invalidatedFiles(let ids, let reason) {
                XCTAssertEqual(ids, ["file-second"])
                XCTAssertEqual(reason, "file_id file-second expired")
            } catch {
                XCTFail("Expected an isolated file error")
            }
        }
    }

    /// 验证三类协议 SSE 解析器统一拒绝未正常结束的截断流，且摘要收集器将缺失终止符、长度截断、过滤与畸形帧映射为对应 `CompactionRejection`。
    func testAllSSEParsersRejectUnfinishedStreamsAndInvalidSummaryFinishes() async throws {
        for api in [ApiProtocol.openai, .anthropic, .gemini] {
            do {
                _ = try await send(api, mode: "interrupted")
                XCTFail("An interrupted \(api) completion must fail")
            } catch AIClientError.interruptedStream {}
        }
        for (mode, expected) in [("missing", CompactionRejection.incomplete), ("truncated", .truncated),
                                 ("filtered", .invalid), ("malformed", .incomplete)] {
            do {
                _ = try await send(.openai, mode: mode)
                XCTFail("Invalid termination \(mode) must fail")
            } catch let failure as CompactionRejection {
                XCTAssertEqual(failure, expected)
            }
        }
    }

    /// 验证 Studio 生成器严格要求自然结束（拒绝截断、拒答、模板块与尾部错误），常规聊天截断可续写，且 Director 完整调用标签不能掩盖后续流错误。
    func testStudioWaitsForNaturalFinishRejectingRefusalTemplatesAndLateErrors() async throws {
        for api in [ApiProtocol.openai, .anthropic, .gemini] {
            let echo = try await send(api, collector: .studio)
            XCTAssertEqual(echo["role"] as? String, "user")
            let chat = try await send(api, mode: "truncated", collector: .chat)
            let reply = ChatMessage(role: .assistant, content: "unfinished", stopReason: chat["reason"] as? String)
            XCTAssertTrue(reply.canContinueReply, "Normal chat with \(api) must remain continuable")
        }
        let invalid: [(ApiProtocol, [String])] = [
            (.openai, ["truncated", "missing", "malformed", "filtered", "tool", "refusal", "empty", "late"]),
            (.anthropic, ["truncated", "missing", "template", "filtered"]),
            (.gemini, ["truncated", "blocked", "late"])
        ]
        for (api, modes) in invalid {
            for mode in modes {
                do {
                    _ = try await send(api, mode: mode, collector: .studio)
                    XCTFail("Accepted invalid \(api) studio response: \(mode)")
                } catch is StudioResponseError {}
            }
        }
        do {
            _ = try await send(.openai, mode: "directorerror", collector: .director)
            XCTFail("A complete call tag cannot override a subsequent error")
        } catch AIClientError.streamError(let message) {
            XCTAssertEqual(message, "late error")
        }
    }

    /// 验证 RankAI 50 MiB 文档放宽配额严格绑定 HTTPS 官方精确源（防伪造域名/非标端口/账号模式越权），且文件读取实施有界字节上限检查。
    func testRankAILimitIsOriginAndFileSpecificWithABoundedRead() throws {
        let mib = AttachmentPolicy.mib
        let origin = "https://api.rankai.rankchord.com/v1"
        let rank = AttachmentPolicy(baseURL: origin, useAccount: false)
        for name in ["text.txt", "layout.pdf"] {
            XCTAssertNoThrow(try rank.validate(name: name, isImage: false, bytes: 50 * mib))
            XCTAssertThrowsError(try rank.validate(name: name, isImage: false, bytes: 50 * mib + 1))
        }
        for base in ["http://api.rankai.rankchord.com", "https://api.rankai.rankchord.com.attacker.invalid",
                     "https://api.rankai.rankchord.com:8443", "https://example.invalid/#api.rankai.rankchord.com"] {
            XCTAssertEqual(AttachmentPolicy(baseURL: base, useAccount: false).byteLimit(name: "a.txt", isImage: false), 32 * mib)
        }
        XCTAssertEqual(AttachmentPolicy(baseURL: origin, useAccount: true).byteLimit(name: "a.txt", isImage: false), 32 * mib)
        XCTAssertEqual(rank.byteLimit(name: "a.mp4", isImage: false), AttachmentPolicy.standard.byteLimit(name: "a.mp4", isImage: false))
        XCTAssertEqual(rank.byteLimit(name: "a.png", isImage: true), AttachmentPolicy.standard.byteLimit(name: "a.png", isImage: true))
        let file = try localPDF(Data(repeating: 0x41, count: 1024))
        let url = try XCTUnwrap(AttachmentStore.localURL(for: file))
        XCTAssertThrowsError(try rank.read(url, name: file.name, isImage: false, tighterLimit: 1023))
        XCTAssertEqual(try rank.read(url, name: file.name, isImage: false, tighterLimit: 1024).count, 1024)
    }

    /// 验证 Gemini 单轮附件合并内联预算在 18 MiB 边界精确放行，超出 1 字节即定位到触发超限的文件并失败关闭。
    func testGeminiCombinedInlineBudgetFailsClosedAtTheBoundary() throws {
        let size = 18 * AttachmentPolicy.mib
        let exact = try localPDF(Data(repeating: 0x41, count: size))
        let extra = try localPDF(Data([0x42]))
        let context = AttachmentRequestContext(apiProtocol: .gemini, useAccount: false, baseURL: "https://gemini.test.invalid",
                                               secret: UUID().uuidString, model: "fixture")
        XCTAssertNoThrow(try AIClient.validateCurrentTurn(ChatMessage(role: .user, content: "", files: [exact]), context: context))
        XCTAssertThrowsError(try AIClient.validateCurrentTurn(ChatMessage(role: .user, content: "q", files: [exact, extra]), context: context)) {
            XCTAssertEqual(($0 as? AttachmentDeliveryError)?.fileName, extra.name)
        }
    }

    /// 验证过期附件自动重传恢复仅在 HTTP 错误明确指向本轮已发 `file_id`、本地原件可读、作用域一致且无同 ID 歧义时才产出候选，同时诊断日志不泄露私有文件名。
    func testRecoveryRequiresUnambiguousSentIDsReadableLocalOriginalsAndTheSameScope() {
        let messages: [[String: Any]] = [["role": "user", "content": [
            ["type": "file", "file_id": "file-first"], ["type": "file", "file": ["file_id": "file-second"]]
        ]]]
        for error in [AIClientError.httpError(413, "invalid file_id: file-first"),
                      .httpError(401, "invalid file_id: file-first"), .httpError(404, "file not found"),
                      .httpError(404, "file_id file-different not found")] {
            XCTAssertNil(error.invalidatedFiles(in: messages))
        }
        let failure = AIClientError.httpError(410, "file_id file-first expired")
        guard case .invalidatedFiles(let ids, _) = failure.invalidatedFiles(in: messages) else {
            return XCTFail("An explicit expired reference should be recoverable")
        }
        XCTAssertEqual(ids, ["file-first"])
        let file = FileAttachment(serverId: "file-first", serverIdScope: "this",
                                  name: "sample.pdf", size: 1, isImage: false, localFileName: "original")
        var other = file
        other.localFileName = "different"
        func candidates(_ projected: [FileAttachment], scope: String = "this", readable: Bool = true) -> [FileAttachment] {
            AttachmentRecovery.candidates(targetIDs: ids, projectedFiles: projected, scope: scope, isReadable: { _ in readable })
        }
        XCTAssertEqual(candidates([file]), [file])
        XCTAssertTrue(candidates([file], scope: "another").isEmpty)
        XCTAssertTrue(candidates([file], readable: false).isEmpty)
        XCTAssertTrue(candidates([file, other]).isEmpty)
        XCTAssertEqual(ClientDiagnostics.failure(failure), "http=410")
        XCTAssertEqual(ClientDiagnostics.failure(AttachmentDeliveryError(fileName: "private.pdf", reason: "private")), "attachment_unavailable")
    }

    /// 验证导入产生的同本地 ID 碰撞文件在回填新 `serverId` 时按 `AttachmentUploadKey` 精确隔离，且在存在碰撞歧义时禁止自动恢复重传。
    func testUpdatingAFileReferenceCannotCrossAnImportedLocalIDCollision() {
        let file = FileAttachment(id: "repeated", serverId: "file-old", serverIdScope: "scope",
                                  name: "same.pdf", size: 16, isImage: false, localFileName: "first")
        var second = file
        second.localFileName = "second"
        var other = file
        other.serverIdScope = "different"
        let question = ChatMessage(role: .user, content: "", files: [file, second, other])
        let updated = AttachmentUploadKey.applying([AttachmentUploadKey(file): "file-new"], scope: "scope", to: question)
        XCTAssertEqual(updated.files.first?.serverId, "file-new")
        XCTAssertEqual(Array(updated.files.dropFirst()), [second, other])
        let candidates = AttachmentRecovery.candidates(targetIDs: ["file-old"], projectedFiles: [file, second], scope: "scope") {
            $0.localFileName == "first"
        }
        XCTAssertTrue(candidates.isEmpty)
    }

    /// 验证 RankAI 渠道允许导入最高 64 MiB 原始图片供归一化，但在实际投递校验阶段即使已有合法 `serverId` 仍严格执行 20 MiB 归一化后视觉上限。
    func testRankAIVisionLimitAppliesAfterNormalizationEvenForAValidFileReference() throws {
        let mib = AttachmentPolicy.mib
        let context = AttachmentRequestContext(apiProtocol: .openai, useAccount: false,
                                               baseURL: "https://api.rankai.rankchord.com/v1",
                                               secret: UUID().uuidString, model: "fixture")
        XCTAssertNoThrow(try context.policy.validate(name: "original.png", isImage: true, bytes: 64 * mib))
        func question(size: Int) -> ChatMessage {
            let image = FileAttachment(serverId: "file-img", serverIdScope: context.scope,
                                       name: "normalized.jpg", size: size, isImage: true)
            return ChatMessage(role: .user, content: "question", files: [image])
        }
        XCTAssertNoThrow(try AIClient.validateCurrentTurn(question(size: 20 * mib), context: context))
        XCTAssertThrowsError(try AIClient.validateCurrentTurn(question(size: 20 * mib + 1), context: context)) {
            XCTAssertEqual(($0 as? AttachmentDeliveryError)?.fileName, "normalized.jpg")
        }
        XCTAssertNoThrow(try AttachmentPolicy.standard.validateForDelivery(name: "normalized.jpg", isImage: true, bytes: 20 * mib + 1))
    }

    /// 验证缺少 `serverIdScope` 的历史遗留附件不会发往任何当前 Provider 或账号，而是安全计入历史附件省略事件。
    func testUnscopedHistoryIDsNeverReachAnotherProviderOrAccount() async throws {
        let legacy = FileAttachment(serverId: "file-legacy", name: "old.pdf", size: 12, isImage: false)
        let history = [ChatMessage(role: .user, content: "old", files: [legacy]), ChatMessage(role: .assistant, content: "reply")]
        for api in [ApiProtocol.anthropic, .openai] {
            _ = try await send(api, text: "current", history: history, expectedOmissions: 1)
            for useAccount in [true, false] {
                let scope = AIClient.providerScope(apiProtocol: api, useAccount: useAccount,
                                                  baseUrl: "https://api.deepseek.com", secret: UUID().uuidString)
                XCTAssertFalse(AIClient.isServerIdUsable(legacy.serverId, scope: nil, currentScope: scope))
                XCTAssertFalse(AIClient.isServerIdUsable(legacy.serverId, scope: "", currentScope: scope))
                XCTAssertFalse(AIClient.isServerIdUsable(legacy.serverId, scope: "other", currentScope: scope))
                XCTAssertTrue(AIClient.isServerIdUsable(legacy.serverId, scope: scope, currentScope: scope))
            }
        }
    }

    /// 验证模型明确拒绝文件时仅归因于当前轮附件并脱敏原始服务端敏感文案，且绝不将网络超时或历史附件失效误判为当前文件拒收。
    func testExplicitModelRefusalIdentifiesOnlyCurrentFilesWithoutTreatingTimeoutAsRefusal() throws {
        let file = FileAttachment(serverId: "file-doc", name: "current.pdf", size: 12, isImage: false)
        let model = AIClientError.openAIModelFileUnsupported("sensitive message")
        let refusal = try XCTUnwrap(AttachmentDeliveryError.rejection(model, current: [file]))
        XCTAssertEqual(refusal.fileName, file.name)
        XCTAssertFalse(refusal.localizedDescription.contains("sensitive"))
        XCTAssertNil(AttachmentDeliveryError.rejection(model, current: []))
        XCTAssertNil(AttachmentDeliveryError.rejection(URLError(.timedOut), current: [file]))
        XCTAssertNil(AttachmentDeliveryError.rejection(AIClientError.invalidatedFiles(["history"], message: ""), current: [file]))
        XCTAssertNotNil(AttachmentDeliveryError.rejection(AIClientError.invalidatedFiles(["file-doc"], message: ""), current: [file]))
    }

    /// 验证历史轮次本地缺失的附件在三类协议下均单独触发省略通知，且不阻碍当前轮用户问题正常编码发送。
    func testUnavailableHistoryIsReportedSeparatelyAndCurrentQuestionStillArrives() async throws {
        let old = FileAttachment(name: "old.pdf", size: 16, isImage: false, mimeType: "application/pdf")
        let history = [ChatMessage(role: .user, content: "earlier", files: [old]), ChatMessage(role: .assistant, content: "answer")]
        for api in [ApiProtocol.anthropic, .openai, .gemini] {
            let user = try await send(api, text: "current question", history: history, expectedOmissions: 1)
            let content = try JSONSerialization.data(withJSONObject: user)
            XCTAssertTrue(String(decoding: content, as: UTF8.self).contains("current question"))
        }
    }

    /// 验证角色开场白（Opening）与最新系统提醒（Reminder）在三类协议首轮与多轮对话中均恰好注入一次，不污染原始消息且被拒答的开场白不予注入。
    func testOpeningAndCurrentReminderReachAllProtocolsExactlyOnce() async throws {
        let opening = ChatMessage(role: .assistant, content: "opening-marker")
        let first = ChatMessage(parentId: opening.id, role: .user, content: "first-question")
        let answer = ChatMessage(parentId: first.id, role: .assistant, content: "first-answer")
        let history = [opening, first, answer]
        for api in [ApiProtocol.openai, .gemini, .anthropic] {
            for messages in [[opening], history] {
                let result = try await send(api, mode: "request", history: messages, reminder: "reminder-marker")
                let data = try JSONSerialization.data(withJSONObject: result)
                let text = String(decoding: data, as: UTF8.self)
                XCTAssertEqual(text.components(separatedBy: "opening-marker").count, 2)
                XCTAssertEqual(text.components(separatedBy: "reminder-marker").count, 2)
                XCTAssertTrue(text.contains("question"))
            }
        }
        let rounds = ContextCompaction.contextRounds(in: history)
        XCTAssertEqual(rounds.count, 1)
        XCTAssertEqual(rounds.first?.question.id, first.id)
        XCTAssertTrue(rounds.first?.question.content.contains("opening-marker") == true)
        XCTAssertEqual(history[1].content, "first-question")
        var refused = opening
        refused.stopReason = "refusal"
        XCTAssertNil(TurnContext.opening(in: [refused]))
    }

    /// 验证 OpenAI 请求默认附带 `stream_options.include_usage` 并解析流尾 Token 用量，遇到不支持该参数的旧后端返回 HTTP 400 时自动剥离重试。
    func testUsageTailAndExplicitLegacyRejection() async throws {
        let body = try await send(.openai, mode: "request")
        XCTAssertEqual((body["stream_options"] as? [String: Bool])?["include_usage"], true)
        let chat = try await send(.openai, mode: "usage", collector: .chat)
        XCTAssertEqual(chat["input"] as? Int, 12)
        XCTAssertEqual(chat["output"] as? Int, 23)
        let compatibility = try await send(.openai, mode: "legacyusage")
        XCTAssertNil(compatibility["stream_options"])
        XCTAssertNotNil(compatibility["messages"])
        XCTAssertFalse(TurnContext.unsupportedStreamUsage(status: 500, body: "unknown stream_options"))
        XCTAssertFalse(TurnContext.unsupportedStreamUsage(status: 400, body: "missing messages"))
    }

    /// 验证 Gemini 续写仅在助手前缀消息非拒答且启用前缀时构造 `user -> model -> user` 三段结构，拒答前缀则退化为单轮用户提问。
    func testGeminiContinuesOnlyTheEligibleModelPrefix() async throws {
        var prefix = ChatMessage(role: .assistant, content: "partial-marker", status: .stopped)
        prefix.prefixEnabled = true
        let body = try await send(.gemini, mode: "request", prefix: prefix)
        let turns = try XCTUnwrap(body["contents"] as? [[String: Any]])
        XCTAssertEqual(turns.compactMap { $0["role"] as? String }, ["user", "model", "user"])
        guard turns.count == 3 else { return }
        let middle = try XCTUnwrap(turns[1]["parts"] as? [[String: Any]])
        XCTAssertEqual(middle.first?["text"] as? String, "partial-marker")
        let instruction = try XCTUnwrap(turns[2]["parts"] as? [[String: Any]])
        XCTAssertFalse((instruction.first?["text"] as? String ?? "").contains("partial-marker"))
        prefix.stopReason = "refusal"
        let refused = try await send(.gemini, mode: "request", prefix: prefix)
        XCTAssertEqual((refused["contents"] as? [[String: Any]])?.count, 1)
    }

    /// 验证标准 Anthropic 代理对 UTF-16LE BOM 文本与含 NUL 二进制伪文本的本地内联跳过判定与实际解码严格一致，且多份 PDF 受整次请求 20 MiB 累计字节预算约束。
    func testProxyInlineTextConsistencyAndCumulativeAnthropicPDFBudget() throws {
        let proxyCtx = AttachmentRequestContext(
            apiProtocol: .anthropic, useAccount: false,
            baseURL: "https://proxy.anthropic.test.invalid", secret: "sk-test", model: "claude-sonnet-4-6"
        )
        // 1. 带 BOM 的 UTF-16LE 小文本：可内联判定为真，且实际解码成功。
        let utf16Name = "utf16-\(UUID().uuidString).txt"
        let utf16Url = AttachmentStore.filesDirectory.appendingPathComponent(utf16Name)
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(try XCTUnwrap("古风写作规则约束".data(using: .utf16LittleEndian)))
        try utf16Data.write(to: utf16Url)
        addTeardownBlock { try? FileManager.default.removeItem(at: utf16Url) }
        let utf16File = FileAttachment(name: utf16Name, size: utf16Data.count, isImage: false, mimeType: "text/plain", localFileName: utf16Name)
        XCTAssertTrue(AIClient.shouldPrepareAttachmentLocally(utf16File, in: proxyCtx))
        XCTAssertTrue(AIClient.readInlineTextFile(for: utf16File)?.contains("古风写作规则约束") == true)

        // 2. 无 BOM 且含 NUL 字节的伪 `.txt` 二进制文件：跳过上传与内联读取必须双双拒绝，绝不跳过上传后静默丢弃。
        let binName = "bin-\(UUID().uuidString).txt"
        let binUrl = AttachmentStore.filesDirectory.appendingPathComponent(binName)
        let binData = Data([0x41, 0x00, 0x42, 0x00, 0xFF])
        try binData.write(to: binUrl)
        addTeardownBlock { try? FileManager.default.removeItem(at: binUrl) }
        let binFile = FileAttachment(name: binName, size: binData.count, isImage: false, mimeType: "text/plain", localFileName: binName)
        XCTAssertFalse(AIClient.shouldPrepareAttachmentLocally(binFile, in: proxyCtx))
        XCTAssertNil(AIClient.readInlineTextFile(for: binFile))

        // 3. 多份 PDF 累计超过 20 MiB 预算时在 Base64 编码前拒绝，单份 12 MiB 通过，两份 12 MiB 拒绝在第二份上。
        let pdf1 = try localPDF(Data(repeating: 0x25, count: 12 * AttachmentPolicy.mib))
        let pdf2 = try localPDF(Data(repeating: 0x26, count: 12 * AttachmentPolicy.mib))
        XCTAssertNoThrow(try AIClient.buildCurrentAnthropicTurn(
            ChatMessage(role: .user, content: "单份", files: [pdf1]),
            currentScope: proxyCtx.scope, imageCap: 8, allowInlineFallback: true
        ))
        XCTAssertThrowsError(try AIClient.buildCurrentAnthropicTurn(
            ChatMessage(role: .user, content: "双份超预算", files: [pdf1, pdf2]),
            currentScope: proxyCtx.scope, imageCap: 8, allowInlineFallback: true
        )) { error in
            XCTAssertEqual((error as? AttachmentDeliveryError)?.fileName, pdf2.name)
        }
    }
}
