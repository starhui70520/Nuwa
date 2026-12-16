import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Nuwa

final class SponsoredCompactionWorkerTests: XCTestCase {
    private typealias Worker = SponsoredCompactionWorker
    private typealias Item = Worker.Item
    private typealias Round = (question: ChatMessage, reply: ChatMessage)

    private struct Attempt {
        let result: Worker.Result
        let byteCount: Int?
    }

    private func rounds(_ count: Int) -> [Round] {
        let escaped = String(repeating: "中文 \"quoted\" \\ \n", count: 40)
        return (0..<count).map { i in
            (ChatMessage(role: .user, content: "\(i) \(escaped)"),
             ChatMessage(role: .assistant, content: String(repeating: "progress ", count: 40)))
        }
    }

    private func item(_ rows: [Round], offset: Int = 0, previous: [CompactionSpan] = []) -> Item {
        Item(ContextCompaction.buildTarget(
            rawSlice: rows, startOffset: offset, previousSummaries: previous, maxRounds: rows.count, maxTokens: Int.max
        ))
    }

    private func document(_ text: String) throws -> FileAttachment {
        let name = UUID().uuidString + ".txt"
        let url = AttachmentStore.filesDirectory.appendingPathComponent(name)
        let data = Data(text.utf8)
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return FileAttachment(name: name, size: data.count, isImage: false, mimeType: "text/plain", localFileName: name)
    }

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

    private func split(_ attempt: Attempt, count: Int) throws -> [Item] {
        guard case .split(let parts) = attempt.result, parts.count == count else {
            throw FixtureError.unexpectedResult
        }
        let measured = try XCTUnwrap(attempt.byteCount)
        for part in parts { XCTAssertEqual(part.parentBytes, measured) }
        return parts
    }

    private enum FixtureError: Error { case unexpectedResult }

    private func assertBlocked(_ attempt: Attempt) {
        guard case .failed(nil, _, let detail, let pause) = attempt.result else {
            return XCTFail("Expected an unsent replacement")
        }
        XCTAssertEqual(detail, CompactionRejection.requestNotSmaller.rawValue)
        XCTAssertFalse(pause)
        XCTAssertNil(attempt.byteCount)
    }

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

    func testAuthenticationOrFundingFailuresStopTheBatchRegardlessOfErrorText() async throws {
        for code in [401, 402, 403] {
            let attempt = try await execute(item(rounds(4)), status: code, response: "request too large")
            guard case .circuitBreaker(let status, _, _) = attempt.result else {
                return XCTFail("Authorization failure did not stop this batch")
            }
            XCTAssertEqual(status, code)
        }
    }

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
