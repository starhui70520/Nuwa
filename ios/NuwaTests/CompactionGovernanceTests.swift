import Foundation
import XCTest
@testable import Nuwa

final class CompactionGovernanceTests: XCTestCase {
    private func history(count: Int = 6) -> [ChatMessage] {
        (0..<count).flatMap { index -> [ChatMessage] in
            let q = ChatMessage(role: .user, content: "\(index) " + String(repeating: "上次的线索。", count: 80))
            return [q, ChatMessage(role: .assistant, content: String(repeating: "对话进度与当前状态。", count: 60))]
        }
    }

    private func target(_ history: [ChatMessage], _ range: ClosedRange<Int>) -> CompactionTarget {
        let rounds = AIClient.contextRounds(history)
        return ContextCompaction.buildTarget(rawSlice: Array(rounds[range]), startOffset: range.lowerBound, previousSummaries: [])
    }

    private func validated(_ target: CompactionTarget, _ text: String = "已找到线索，下一步去集市。") throws -> CompactionSpan {
        try ContextCompaction.validateSummary(text, target: target, source: .manual, model: "fixture")
    }

    func testSameSizeEditBetweenSampledOffsetsRefreshesTokenEstimate() {
        let before = String(repeating: "xxxxxxxxxxxx", count: 16)
        let after = String(repeating: "x汉汉汉xx", count: 16)
        XCTAssertEqual(before.utf8.count, after.utf8.count)
        var question = ChatMessage(role: .user, content: before)
        let reply = ChatMessage(role: .assistant, content: "ok")
        let old = ContextCompaction.estimateRoundTokens((question, reply))
        question.content = after
        let recent = ContextCompaction.estimateRoundTokens((question, reply))
        XCTAssertNotEqual(recent, old)
        XCTAssertEqual(recent, ContextCompaction.estimateTextTokens(after) + 17)
        ContextCompaction.purgeTokenCache()
        XCTAssertEqual(ContextCompaction.estimateRoundTokens((question, reply)), recent)
    }

    func testSummaryMustHaveNormalEndReadableTextAndSavingsIncludingItsWrapper() throws {
        for reason in [nil, "", "length", "max_tokens", "refusal", "content_filter", "tool_calls"] {
            XCTAssertThrowsError(try CompactionRejection.requireNormalFinish(reason))
        }
        for reason in ["stop", "end_turn", "STOP"] {
            XCTAssertNoThrow(try CompactionRejection.requireNormalFinish(reason))
        }
        let block = target(history(), 0...1)
        for text in ["", " \n  ", "<!-- KEYWORDS: 线索,地点 -->", "正文\n<!-- KEYWORDS: 未结束", "正文<!--KEYWORDS: 错误",
                     "<think>reasoning only</think>", "<thinking>incomplete", "null", "...", "<p></p>"] {
            XCTAssertThrowsError(try validated(block, text)) {
                XCTAssertEqual($0 as? CompactionRejection, .invalid)
            }
        }
        let tiny = target([ChatMessage(role: .user, content: "q"), ChatMessage(role: .assistant, content: "a")], 0...0)
        XCTAssertLessThan(ContextCompaction.estimateTextTokens("a"), tiny.originalTokensEstimate)
        XCTAssertThrowsError(try validated(tiny, "a")) { XCTAssertEqual($0 as? CompactionRejection, .noSavings) }
        let accepted = try validated(block, "<think>internal</think>找到线索。\n<!-- KEYWORDS: 线索,地点,线索 -->")
        XCTAssertEqual(accepted.summary, "找到线索。")
        XCTAssertEqual(accepted.keywords, ["线索", "地点"])
        XCTAssertEqual(accepted.summaryTokensEstimate, ContextCompaction.estimateTextTokens(accepted.summary))
        XCTAssertEqual(accepted.originalTokensEstimate, block.originalTokensEstimate)
    }

    func testProjectionRecountsOldSummaryAndUsesIndependentLatestMeasuredInput() throws {
        var messages = history()
        let block = target(messages, 1...2)
        var span = try validated(block)
        span.summaryTokensEstimate = 1_000_000
        messages[7].usage = MessageTokenUsage(inputTokens: 82_000)
        let stats = ContextCompaction.inspectContextStats(visibleMessages: messages, compactions: [span],
                                                         compactionsUpdatedAt: Date().addingTimeInterval(100))
        XCTAssertEqual(stats.latestMeasuredInput, 82_000)
        XCTAssertEqual(stats.estimatedProjectedTokens, stats.uncompactedTokens + ContextCompaction.estimateTextTokens(span.summary))
        XCTAssertEqual(stats.effectiveTokens, stats.estimatedProjectedTokens)
        XCTAssertEqual(stats.uncompactedCount, 4)
        XCTAssertEqual(stats.recentUncompactedCount, 3)
        XCTAssertEqual(stats.compactedRounds, 2)
        let current = ContextCompaction.projectionVersion([span])
        messages[11].usage = MessageTokenUsage(inputTokens: 22_000, lastRequestInputTokens: 22_000, compactionVersion: current)
        let after = ContextCompaction.inspectContextStats(visibleMessages: messages, compactions: [span],
                                                         compactionsUpdatedAt: Date().addingTimeInterval(100))
        XCTAssertEqual(after.latestMeasuredInput, 22_000)
        XCTAssertEqual(after.effectiveTokens, 22_000)
        XCTAssertEqual(after.estimatedProjectedTokens, stats.estimatedProjectedTokens)
        XCTAssertEqual(after.pressure, stats.pressure)
        span.summary += " 新增线索。"
        let changed = ContextCompaction.inspectContextStats(visibleMessages: messages, compactions: [span])
        XCTAssertEqual(changed.latestMeasuredInput, 22_000)
        XCTAssertEqual(changed.effectiveTokens, changed.estimatedProjectedTokens)
    }

    func testBillingMayCombineTwoCallsButMeasuredInputIsOneRequest() throws {
        let first = MessageTokenUsage(inputTokens: 50, outputTokens: 10, cachedInputTokens: 9)
        let second = MessageTokenUsage(inputTokens: 100, outputTokens: 20, cachedInputTokens: 12)
        let combined = MessageTokenUsage.combined(first: first, last: second)
        XCTAssertEqual(combined.inputTokens, 150)
        XCTAssertEqual(combined.outputTokens, 30)
        XCTAssertEqual(combined.cachedInputTokens, 21)
        XCTAssertEqual(combined.measuredInput, 100)
        XCTAssertNil(MessageTokenUsage(inputTokens: 150, containsMultipleCalls: true).measuredInput)
        let legacy = try JSONDecoder().decode(MessageTokenUsage.self, from: Data(#"{"inputTokens":38}"#.utf8))
        XCTAssertEqual(legacy.measuredInput, 38)
    }

    func testResultsCannotOverwriteConcurrentEditsDeletedBranchesOrChangedRevisions() throws {
        let messages = history()
        let block = target(messages, 0...1)
        var current = ChatSession(messages: messages)
        func valid(_ revision: UInt64?) -> Bool {
            ContextCompaction.canCommit(block, currentRevision: revision, expectedRevision: 42,
                                        current: current, expectedSpans: nil)
        }
        XCTAssertTrue(valid(42))
        XCTAssertFalse(valid(43))
        XCTAssertFalse(valid(nil))
        current.compactions = [try validated(block)]
        XCTAssertFalse(valid(42))
        current.compactions = nil
        current.messages[0].content = "changed"
        XCTAssertFalse(valid(42))
        current.messages.removeFirst(2)
        XCTAssertFalse(valid(42))
    }

    func testPartialRetrySurvivesRestartAndIncludesOnlyStillUncoveredAnchors() throws {
        let messages = history()
        let first = target(messages, 0...1)
        let second = target(messages, 2...5)
        let a = target(messages, 2...3)
        let b = target(messages, 4...5)
        var retry = CompactionRetryState([first, second])
        retry.split(second, into: [a, b])
        retry.accept(first)
        retry.accept(b)
        retry.rejection = CompactionRejection.truncated.rawValue
        var session = ChatSession(messages: messages)
        session.compactions = [try validated(first), try validated(b)]
        session.compactionRetry = retry
        let encoded = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(ChatSession.self, from: encoded)
        let restored = try XCTUnwrap(decoded.compactionRetry)
        XCTAssertEqual(restored.succeeded, 2)
        XCTAssertEqual(restored.total, 3)
        XCTAssertEqual(restored.rejection, CompactionRejection.truncated.rawValue)
        let targets = restored.targets(visible: messages, compactions: decoded.compactions)
        XCTAssertEqual(targets.map(\.startMessageId), [a.startMessageId])
        XCTAssertEqual(targets.map(\.endMessageId), [a.endMessageId])
        let stats = ContextCompaction.inspectContextStats(visibleMessages: messages, compactions: decoded.compactions,
                                                         retryState: restored)
        XCTAssertEqual(stats.retryableBlockCount, 1)
        XCTAssertEqual(stats.uncompactedCount, 2)
        XCTAssertEqual(stats.recentUncompactedCount, 0)
        XCTAssertTrue(restored.targets(visible: messages, compactions: [try validated(a)]).isEmpty)
        var removed = messages
        removed.removeSubrange(4...5)
        XCTAssertTrue(restored.targets(visible: removed, compactions: decoded.compactions).isEmpty)
    }

    func testOnlyFullyReplacedUntouchedDisabledSpansCanBeRemoved() throws {
        let messages = history()
        let block = target(messages, 0...1)
        let fresh = try validated(block)
        var old = try validated(block)
        var manual = try validated(block)
        var overlap = try validated(target(messages, 1...3))
        old.disabled = true
        manual.disabled = true
        manual.editedByUser = true
        overlap.disabled = true
        let original = [old, manual, overlap]
        let all = ContextCompaction.upsertSpan(fresh, into: original)
        XCTAssertEqual(all.count, 4)
        let updated = ContextCompaction.replacingFullyCoveredDisabled(
            in: all, original: original, visible: messages, acceptedIDs: [fresh.id]
        )
        XCTAssertEqual(Set(updated.map(\.id)), [manual.id, overlap.id, fresh.id])
    }
}
