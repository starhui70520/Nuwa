//
//  StreamRetryTests.swift
//  NuwaTests
//
//  模块职责：验证流式请求多步自适应降级重试（`CharacterCreationService.receiveDirectorResponse` 与 `StreamRequestScope`）的严格单调收敛性：
//           历史图片逐张收缩不补位、当前轮附件不可剥离、已禁用特性零空转重发、嵌套兼容性选项累积保留、请求体规范化去重防震荡及图片槽位身份锁定。
//  调用链与依赖：StreamRetryTests -> ScriptedStream (URLProtocol) -> CharacterCreationService.receiveDirectorResponse /
//              AIClient / AttachmentRecovery / StreamRequestScope。
//  核心约束：
//  1. 连续图片拒收或服务端通告更小 `maxImages` 时，只能从历史轮按序剔除旧图，严禁将更早被排除在配额外的历史旧图重新递补入队，也严禁丢弃当前提问轮图片；
//  2. 当思考、搜索或扩展字段本就处于关闭状态时，收到对应报错或超长错误不得重复发送等价请求；多步兼容降级必须累积继承前一步已剥离的选项；
//  3. 同一发送作用域（`StreamRequestScope`）内规范化后等价的 JSON 请求体严禁在经历其他变体后回绕重发，且图片即使刷新了 `serverId` 也严禁跨轮次或跨下标漂移位置。
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Nuwa

/// 流式请求渐进降级单调性、历史图片不回填、规范化请求体防回绕与图片坐标身份锁定测试套件。
final class StreamRetryTests: XCTestCase {
    private let lengthError = "user input too long, exceeds max 32768 tokens"
    private let rejection = "messages.0.content.0: unsupported image"

    func testExternalEvidenceReachesAllModelProtocolsWithoutNativeTools() async throws {
        let item = WebSearchResultItem(url: "https://fixture-external.test.invalid/article", title: "Result", snippet: "Excerpt",
                                       siteName: nil, siteIcon: nil, pageAge: nil, searchProvider: .tavily)
        for api in [ApiProtocol.openai, .anthropic, .gemini] {
            let observed = try await send(api, failures: []) { request in
                // Even an old capability snapshot cannot re-enable native tools.
                request.searchEnabled = true
                request.openAISearchMode = .deepseekTools
                request.searchReference = SearchReference(provider: .tavily, query: "question", items: [item])
            }
            XCTAssertEqual(observed.map(\.hasSearch), [false])
            XCTAssertEqual(observed.map(\.hasExternalFixture), [true])
        }
    }

    /// 构造绑定指定请求 Provider 作用域的合成图片或文档 `FileAttachment`。
    private func file(_ id: String, in params: AIClient.StreamParams, image: Bool = true) -> FileAttachment {
        var file = FileAttachment(serverId: "file-fixture-" + id, name: id + (image ? ".png" : ".pdf"), size: 8, isImage: image)
        file.serverIdScope = AIClient.providerScope(
            apiProtocol: params.apiProtocol, useAccount: false, baseUrl: params.baseUrl, secret: params.secret
        )
        return file
    }

    /// 驱动预置了连续 HTTP 400 错误序列且末端垫底成功响应的测试路由：不可恢复场景必须在消费成功响应前提前终止。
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

    /// 为请求参数挂载 3 张历史轮图片（`old` / `middle` / `latest`）与 2 张当前提问轮图片（`current1` / `current2`）。
    private func attach(_ params: inout AIClient.StreamParams) {
        let earlier = ["old", "middle", "latest"].map { file($0, in: params) }
        params.history = [
            ChatMessage(role: .user, content: "history", files: earlier),
            ChatMessage(role: .assistant, content: "reply")
        ]
        let current = ["current1", "current2"].map { file($0, in: params) }
        params.question.files = current
    }

    /// 验证连续两次首图拒收仅依次剔除已发送的历史图片（`middle` -> `latest`），全程完整保留当前轮全部图片。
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

    /// 验证先因数量超限收紧图片窗口（缩至 `latest` + 当前 2 图）、随后 `latest` 又遭拒收时，空出的名额绝不会把更早的 `old` 或 `middle` 旧图重新填回。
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

    /// 验证 OpenAI 从 `file_id` 降级为纯内联 Base64 模式时，不会趁无本地原件的近期图退出而把最初因 `imageCap` 未入选的更早本地历史图重新带回请求。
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

    /// 验证当无历史图片可删（或服务端报错上限并未减少实际已发图片）时，绝不删减当前轮图片而是立即终止重试。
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

    /// 验证当搜索与思考开关本已关闭时，遇到 32K 长度超限或工具/思考参数不支持报错不会重发一模一样的请求。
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

    /// 验证三大协议在开启搜索工具时遇到 32K 输入超限错误，能通过实际移除搜索工具定义发起一次瘦身重试并成功。
    func testLongContextCanRetryWhenItActuallyRemovesTools() async throws {
        for api: ApiProtocol in [.anthropic, .openai, .gemini] {
            let result = try await send(api, failures: [lengthError]) { _ in }
            XCTAssertEqual(result.map(\.hasSearch), [true, false])
        }
    }

    /// 验证多步链式兼容性重试始终在最近一次序列化选项基础上继续累加裁剪（如先去思考再去搜索、先去 `stream_options` 再去思考），若已无可裁项则停止。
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

    /// 验证失效 `file_id` 刷新回调若返回未改变的旧 ID 或空白 ID，`AttachmentRecovery` 判定引用未实质更新并阻止再次发出 POST。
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

    /// 验证同一 `StreamRequestScope` 对键序不同但语义等价的规范化 JSON 请求体保持历史记忆，即使中间穿插过其他变体也严禁回绕重发，而新一次用户发送作用域不受限。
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

    /// 验证图片槽位锁允许原附件在刷新 `serverId` 后留在原轮次原位置重试，但拒绝跨轮次、跨下标移动、伪造新附件实例或在前一次重试未包含该图后死灰复燃。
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
