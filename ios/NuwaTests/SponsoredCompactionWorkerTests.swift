//
//  SponsoredCompactionWorkerTests.swift
//  NuwaTests
//
//  模块职责：验证平台赞助压缩执行器（`SponsoredCompactionWorker`）在请求超限（HTTP 413 / 422）时的严格父请求字节递减折半拆分、
//           前置摘要单次剥离降级、鉴权/欠费熔断（Circuit Breaker）、过载暂停队列以及在途权限撤销丢弃语义。
//  调用链与依赖：SponsoredCompactionWorkerTests -> ScriptedStream (URLProtocol) ->
//              SponsoredCompactionWorker / CompactionRequestLimit / ContextCompaction / CompactionRetryState / AIClient。
//  核心约束：
//  1. 任何拆分或剥离后的子请求在序列化后的实际 JSON 字节数（无论内存态还是 >512 KiB 文件流）必须严格小于触发超限的直接父请求（`byteCount < parentBytes`），
//     若因附件被并发改大、左半块新摘要注入或附件配额重置导致字节数未缩减，必须在进入传输层前原地拦截（0 次 POST）；
//  2. HTTP 401/402/403 无视响应体文案一律触发 `.circuitBreaker` 终止整批任务；平台压缩端点不协商 `stream_options`/`thinking`/`tools` 降级，遇到 408/429/504 或流未完整结束时暂停队列；
//  3. 执行前或等待响应期间一旦 `isAllowed` 权限被撤销，必须阻止提交或丢弃已收回响应并返回 `.cancelled`。
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Nuwa

/// 赞助上下文压缩工作器严格字节缩减守卫、多级折半拆分、鉴权熔断与权限撤销测试套件。
final class SponsoredCompactionWorkerTests: XCTestCase {
    private typealias Worker = SponsoredCompactionWorker
    private typealias Item = Worker.Item
    private typealias Round = (question: ChatMessage, reply: ChatMessage)

    /// 封装单次 Worker 执行返回结果与传输层实测序列化请求字节数。
    private struct Attempt {
        let result: Worker.Result
        let byteCount: Int?
    }

    /// 构造包含中文、双引号、反斜杠与换行转义字符的指定轮数测试对话。
    private func rounds(_ count: Int) -> [Round] {
        let escaped = String(repeating: "中文 \"quoted\" \\ \n", count: 40)
        return (0..<count).map { i in
            (ChatMessage(role: .user, content: "\(i) \(escaped)"),
             ChatMessage(role: .assistant, content: String(repeating: "progress ", count: 40)))
        }
    }

    /// 将原始问答切片与前置摘要封装为待执行的 `SponsoredCompactionWorker.Item`。
    private func item(_ rows: [Round], offset: Int = 0, previous: [CompactionSpan] = []) -> Item {
        Item(ContextCompaction.buildTarget(
            rawSlice: rows, startOffset: offset, previousSummaries: previous, maxRounds: rows.count, maxTokens: Int.max
        ))
    }

    /// 在宿主附件目录下创建指定文本内容的临时 TXT 附件并注册自动清理。
    private func document(_ text: String) throws -> FileAttachment {
        let name = UUID().uuidString + ".txt"
        let url = AttachmentStore.filesDirectory.appendingPathComponent(name)
        let data = Data(text.utf8)
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return FileAttachment(name: name, size: data.count, isImage: false, mimeType: "text/plain", localFileName: name)
    }

    /// 通过绑定 `ScriptedStream` 的隔离 `URLSession` 运行单个压缩任务项，并校验实际发出的 POST 次数与观测记录数。
    private func execute(
        _ item: Item, status: Int = 200, response: String? = nil, expectedPosts: Int = 1,
        allowed: @escaping @Sendable () async -> Bool = { true }
    ) async throws -> Attempt {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedStream.self]
        let session = URLSession(configuration: config)
        let host = "capture." + UUID().uuidString.lowercased() + ".test.invalid"
        let body = response ?? (status == 200 ? ScriptedStream.complete(.openai) : "fixture")
        ScriptedStream.replies.withLock { $0[host] = .init(status: status, body: body) }
        defer {
            session.invalidateAndCancel()
            ScriptedStream.replies.withLock { $0[host] = nil }
        }
        let worker = Worker(
            source: .manual, locale: .enUS, includeImageText: false, isAllowed: allowed,
            makeRequest: { prompt, system, limit in
                AIClient.StreamParams(
                    history: [], compactions: nil, question: ChatMessage(role: .user, content: prompt),
                    prefixReply: nil, useAccount: false, apiProtocol: .openai, baseUrl: "https://" + host,
                    secret: UUID().uuidString, model: "fixture", customSystemPrompt: system,
                    thinkingEnabled: false, searchEnabled: false, wantsTitle: false, latestReminder: nil,
                    omitExtendedFor1M: true, rejectedFileIds: [], imageCap: 0, openAIIncludeThinking: true,
                    requiresSummaryFinish: true, compactionLimit: limit
                )
            }
        )
        let result = await AIClient.$streamSession.withValue(session) { await worker.run(item) }
        let recorded = try XCTUnwrap(ScriptedStream.replies.withLock { $0[host] })
        XCTAssertEqual(recorded.calls, expectedPosts)
        XCTAssertEqual(recorded.observations.count, expectedPosts)
        return Attempt(result: result, byteCount: recorded.observations.first?.byteCount)
    }

    /// 解包 `.split` 拆分结果并断言所有子项均记录了父请求实测字节上限。
    private func split(_ attempt: Attempt, count: Int) throws -> [Item] {
        guard case .split(let parts) = attempt.result, parts.count == count else {
            throw FixtureError.unexpectedResult
        }
        let measured = try XCTUnwrap(attempt.byteCount)
        for part in parts { XCTAssertEqual(part.parentBytes, measured) }
        return parts
    }

    private enum FixtureError: Error { case unexpectedResult }

    /// 断言未缩减体积的替代请求在发往网络前即被 `requestNotSmaller` 拦截且不暂停后续队列。
    private func assertBlocked(_ attempt: Attempt) {
        guard case .failed(nil, _, let detail, let pause) = attempt.result else {
            return XCTFail("Expected an unsent replacement")
        }
        XCTAssertEqual(detail, CompactionRejection.requestNotSmaller.rawValue)
        XCTAssertFalse(pause)
        XCTAssertNil(attempt.byteCount)
    }

    /// 验证 HTTP 413 触发对半拆分后，左右两半均携带真实父请求 JSON 字节上限且因体积更小而双双成功生成对应区间摘要。
    func testBothHalvesUseActualParentJSONAndSmallerRequestsSucceed() async throws {
        let original = item(rounds(4))
        let rejected = try await execute(original, status: 413)
        let parts = try split(rejected, count: 2)
        let parentBytes = try XCTUnwrap(rejected.byteCount)
        XCTAssertEqual(parts.map { $0.target.rounds.count }, [2, 2])
        for part in parts {
            let accepted = try await execute(part)
            guard case .success(let span) = accepted.result else { return XCTFail("Smaller half failed") }
            XCTAssertLessThan(try XCTUnwrap(accepted.byteCount), parentBytes)
            XCTAssertEqual(span.startMessageId, part.target.startMessageId)
            XCTAssertEqual(span.endMessageId, part.target.endMessageId)
        }
    }

    /// 验证包含大量 JSON 转义字符的请求在大于或等于 `parentBytes` 时在本地即被阻断（0 次网络请求），仅至少小 1 字节时才放行。
    func testEscapedJSONAtOrAboveParentSizeDoesNotReachTransport() async throws {
        let original = item(rounds(4))
        let baseline = try await execute(original, status: 413)
        let bytes = try XCTUnwrap(baseline.byteCount)
        for limit in [bytes, bytes - 1] {
            let rejected = try await execute(Item(original.target, parentBytes: limit), expectedPosts: 0)
            assertBlocked(rejected)
        }
        let accepted = try await execute(Item(original.target, parentBytes: bytes + 1))
        XCTAssertEqual(accepted.byteCount, bytes)
        guard case .success = accepted.result else { return XCTFail("One byte smaller must be allowed") }
    }

    /// 验证父请求拆分后若磁盘附件内容被并发改大导致子请求体积超过父上限，两个子块均在发送前被阻断。
    func testBothChildrenRejectGrowthAfterAttachmentContentsChange() async throws {
        let file = try document("short")
        var rows = rounds(4)
        rows[0].question.files = [file]
        rows[2].question.files = [file]
        let parent = try await execute(item(rows), status: 413)
        let parts = try split(parent, count: 2)
        let url = try XCTUnwrap(AttachmentStore.localURL(for: file))
        try Data(String(repeating: "字", count: 5_000).utf8).write(to: url, options: .atomic)
        for part in parts {
            let blocked = try await execute(part, expectedPosts: 0)
            assertBlocked(blocked)
        }
    }

    /// 验证超过 512 KiB 走临时文件流（`httpBodyStream`）的大体积请求遵循完全一致的严格字节上限检查。
    func testFileBackedRequestUsesTheSameStrictByteBoundary() async throws {
        var rows = rounds(4)
        rows[0].question.content = String(repeating: "字", count: 176_000)
        let original = item(rows)
        let parent = try await execute(original, status: 413)
        let bytes = try XCTUnwrap(parent.byteCount)
        XCTAssertGreaterThan(bytes, 512 * 1024)
        _ = try split(parent, count: 2)
        let blocked = try await execute(Item(original.target, parentBytes: bytes), expectedPosts: 0)
        assertBlocked(blocked)
    }

    /// 验证多级递归拆分（8 轮 -> 4 轮 -> 2 轮）中孙节点与直接父节点比较字节上限，且单个 `CompactionRequestLimit` 严禁二次重放提交。
    func testGrandchildrenCompareWithTheImmediateParentAndOnlySubmitOnce() async throws {
        let first = try await execute(item(rounds(8)), status: 413)
        let child = try split(first, count: 2)[0]
        let second = try await execute(child, status: 422, response: "context_length_exceeded")
        let parts = try split(second, count: 2)
        XCTAssertLessThan(try XCTUnwrap(second.byteCount), try XCTUnwrap(first.byteCount))
        XCTAssertEqual(parts.map { $0.target.rounds.count }, [2, 2])
        let onePost = CompactionRequestLimit(parentBytes: 100)
        try onePost.admit(99)
        XCTAssertThrowsError(try onePost.admit(50))
        XCTAssertEqual(onePost.requestBytes, 99)
    }

    /// 验证左半块压缩成功后若生成了超大摘要并注入右半块的 `previousSummaries`，导致右半块超过父字节上限时会被拦截，且部分成功进度可序列化保留。
    func testNewlyAvailablePreviousSummaryCannotEnlargeQueuedRightHalf() async throws {
        let rows = rounds(4)
        let visible = rows.flatMap { [$0.question, $0.reply] }
        let root = item(rows)
        let rejected = try await execute(root, status: 413)
        let parts = try split(rejected, count: 2)
        let left = try await execute(parts[0])
        guard case .success(var span) = left.result else { return XCTFail("Left half failed") }
        span.summary = String(repeating: "新", count: try XCTUnwrap(rejected.byteCount))
        let right = parts[1].resolvingPrevious(in: visible, spans: [span])
        XCTAssertEqual(right.target.previousSummaries.first?.id, span.id)
        let result = try await execute(right, expectedPosts: 0)
        assertBlocked(result)
        var retry = CompactionRetryState([root.target])
        retry.split(root.target, into: parts.map(\.target))
        retry.accept(parts[0].target)
        let reopened = try JSONDecoder().decode(CompactionRetryState.self, from: JSONEncoder().encode(retry))
        let pending = reopened.targets(visible: visible, compactions: [span])
        XCTAssertEqual(pending.map(\.startMessageId), [parts[1].target.startMessageId])
        XCTAssertEqual(reopened.succeeded, 1)
    }

    /// 验证当拆分重置单目标附件提取配额导致含多字节中文附件的右半块反超父请求字节数时，子任务安全阻断而独立无父上限任务仍可正常发送。
    func testResetAttachmentAllowanceCanMakeTheRightHalfLargerThanTheParent() async throws {
        var rows = rounds(4)
        let ascii = try document(String(repeating: "a", count: 6_000))
        let multibyte = try document(String(repeating: "字", count: 6_000))
        rows[0].question.files = Array(repeating: ascii, count: 3)
        rows[2].question.files = Array(repeating: multibyte, count: 3)
        let parent = try await execute(item(rows), status: 413)
        let parts = try split(parent, count: 2)
        let right = try await execute(parts[1], expectedPosts: 0)
        assertBlocked(right)
        let independent = try await execute(Item(parts[1].target))
        XCTAssertGreaterThan(try XCTUnwrap(independent.byteCount), try XCTUnwrap(parent.byteCount))
    }

    /// 验证不可再拆分的窄区间遇 413 时可执行一次剥离前置摘要（`strippedPreviousSummaries`）的缩体降级，且后续 `resolvingPrevious` 不会恢复已剥离摘要，再次 413 则直接失败不再二次剥离。
    func testRemovingPreviousSummariesIsOneSmallerReplacementAndDoesNotRestoreThem() async throws {
        let rows = rounds(4)
        let visible = rows.flatMap { [$0.question, $0.reply] }
        let earlier = try await execute(item(Array(rows.prefix(2))))
        guard case .success(let span) = earlier.result else { return XCTFail("Initial span expected") }
        let tail = item(Array(rows.suffix(2)), offset: 2, previous: [span])
        let parent = try await execute(tail, status: 413)
        let stripped = try split(parent, count: 1)[0].resolvingPrevious(in: visible, spans: [span])
        XCTAssertTrue(stripped.target.previousSummaries.isEmpty)
        XCTAssertTrue(stripped.target.strippedPreviousSummaries)
        let final = try await execute(stripped, status: 413)
        XCTAssertLessThan(try XCTUnwrap(final.byteCount), try XCTUnwrap(parent.byteCount))
        guard case .failed(413, _, _, false) = final.result else { return XCTFail("Must not strip twice") }
    }

    /// 验证剥离前置摘要后的替代请求若因本地附件变长导致总字节未小于原父请求，同样在传输前被拦截。
    func testStrippedReplacementMustStillShrinkAfterAttachmentChanges() async throws {
        let earlier = try await execute(item(rounds(2)))
        guard case .success(let span) = earlier.result else { return XCTFail("Initial span expected") }
        let file = try document("short")
        var rows = rounds(2)
        rows[0].question.files = [file]
        let parent = try await execute(item(rows, offset: 2, previous: [span]), status: 413)
        let stripped = try split(parent, count: 1)[0]
        let url = try XCTUnwrap(AttachmentStore.localURL(for: file))
        try Data(String(repeating: "长", count: 5_000).utf8).write(to: url, options: .atomic)
        let blocked = try await execute(stripped, expectedPosts: 0)
        assertBlocked(blocked)
    }

    /// 验证 HTTP 401 / 402 / 403 鉴权或额度错误即使响应体伪装成“请求过大”，也立即触发 `.circuitBreaker` 熔断停止整批压缩。
    func testAuthenticationOrFundingFailuresStopTheBatchRegardlessOfErrorText() async throws {
        for code in [401, 402, 403] {
            let attempt = try await execute(item(rounds(4)), status: code, response: "request too large")
            guard case .circuitBreaker(let status, _, _) = attempt.result else {
                return XCTFail("Authorization failure did not stop this batch")
            }
            XCTAssertEqual(status, code)
        }
    }

    /// 验证平台压缩请求对参数不支持的 400 直接失败而不做协议协商重试，对 408 / 429 / 504 网关与限流错误则标记暂停队列而非拆分请求。
    func testPlatformCompactionDoesNotNegotiateUsageOrThinkingOrReplayOverload() async throws {
        for error in ["unsupported stream_options", "unsupported parameter thinking", "unknown field tools"] {
            let attempt = try await execute(item(rounds(4)), status: 400, response: error)
            guard case .failed(400, _, _, false) = attempt.result else { return XCTFail("Unexpected fallback") }
        }
        for status in [408, 429, 504] {
            let attempt = try await execute(item(rounds(4)), status: status, response: "context_length_exceeded")
            guard case .failed(let code, _, _, true) = attempt.result else { return XCTFail("Queue did not pause") }
            XCTAssertEqual(code, status)
        }
    }

    /// 验证缺失停止原因的残缺流（记为 `.incomplete` 并暂停队列）与显式 `length` 输出截断（记为 `.truncated` 不暂停队列）严格区分，且两者均不触发输入拆分。
    func testMissingEndAndExplicitOutputTruncationAreDistinctAndNeverSplit() async throws {
        let missing = "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n"
        for body in [missing, missing + "data: [DONE]\n\n"] {
            let attempt = try await execute(item(rounds(4)), response: body)
            guard case .failed(nil, _, let code, true) = attempt.result else { return XCTFail("Missing end accepted") }
            XCTAssertEqual(code, CompactionRejection.incomplete.rawValue)
        }
        let length = ScriptedStream.complete(.openai).replacingOccurrences(of: "\"stop\"", with: "\"length\"")
        let attempt = try await execute(item(rounds(4)), response: length)
        guard case .failed(nil, _, let code, false) = attempt.result else { return XCTFail("Truncation accepted") }
        XCTAssertEqual(code, CompactionRejection.truncated.rawValue)
    }

    /// 验证用户授权在构建前、发送前或流返回后任一检查点被撤销时，工作器均阻断网络请求或丢弃响应并返回 `.cancelled`。
    func testRevokedPermissionBlocksSubmissionOrDiscardsTheResponse() async throws {
        for cutoff in [1, 2, 3] {
            let checks = LockedState { 0 }
            let result = try await execute(item(rounds(2)), expectedPosts: cutoff == 3 ? 1 : 0) {
                checks.withLock {
                    $0 += 1
                    return $0 < cutoff
                }
            }
            guard case .cancelled = result.result else { return XCTFail("Revoked run was accepted") }
        }
    }
}
