//
//  CompactionGovernanceTests.swift
//  NuwaTests
//
//  模块职责：验证上下文压缩（Context Compaction）治理规则：等字节编辑下的 Token 缓存刷新、摘要正常结束与有效节省校验、
//           投影 Token 重算与实测输入采用条件、多调用计费与单次请求实测输入分离、并发乐观锁提交守卫、部分失败分块持久化重试及停用跨度替换规则。
//  调用链与依赖：CompactionGovernanceTests -> AIClient.contextRounds -> ContextCompaction / CompactionRejection /
//              MessageTokenUsage / CompactionRetryState / ChatSession。
//  核心约束：
//  1. 摘要必须由正常停止原因（`stop` / `end_turn` / `STOP`）产出，剥离 `<think>` 与 `<!-- KEYWORDS: -->` 后须有可读正文且含包装开销仍比原文节省 Token；
//  2. `effectiveTokens` 仅在最新消息携带匹配当前 `compactionVersion` 的单请求 `measuredInput` 时采信实测值，跨度变更或仅含多调用汇总值时回退至投影重算值；
//  3. 压缩结果提交前必须校验会话修订号、现有压缩列表及覆盖轮次消息未被并发修改或删除；部分重试状态须跨 JSON 编解码保留未覆盖锚点；
//  4. 新压缩跨度仅允许自动清理被其完全覆盖且未经用户手动编辑（`editedByUser != true`）的已停用旧跨度。
//

import Foundation
import XCTest
@testable import Nuwa

/// 上下文压缩摘要准入校验、Token 统计投影、并发提交保护与分块重试持久化测试套件。
final class CompactionGovernanceTests: XCTestCase {
    /// 生成指定轮数的合成多轮长对话消息序列。
    private func history(count: Int = 6) -> [ChatMessage] {
        (0..<count).flatMap { index -> [ChatMessage] in
            let q = ChatMessage(role: .user, content: "\(index) " + String(repeating: "上次的线索。", count: 80))
            return [q, ChatMessage(role: .assistant, content: String(repeating: "对话进度与当前状态。", count: 60))]
        }
    }

    /// 从消息历史中截取指定闭区间轮次构造 `CompactionTarget`。
    private func target(_ history: [ChatMessage], _ range: ClosedRange<Int>) -> CompactionTarget {
        let rounds = AIClient.contextRounds(history)
        return ContextCompaction.buildTarget(rawSlice: Array(rounds[range]), startOffset: range.lowerBound, previousSummaries: [])
    }

    /// 使用 `ContextCompaction.validateSummary` 对目标区间与候选摘要文本执行准入校验并返回生成的 `CompactionSpan`。
    private func validated(_ target: CompactionTarget, _ text: String = "已找到线索，下一步去集市。") throws -> CompactionSpan {
        try ContextCompaction.validateSummary(text, target: target, source: .manual, model: "fixture")
    }

    /// 验证即使编辑前后 UTF-8 字节总长度完全相等（ASCII 替换为中文字符），轮次 Token 估算缓存仍能感知内容变化并刷新。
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

    /// 验证压缩摘要必须具备合法结束原因、非空可读正文（剥离思考标签并解析去重关键词注释）且连同提示包装仍产生正向 Token 节省。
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

    /// 验证上下文统计忽略跨度内过期的缓存估算值而实时重算摘要 Token，且仅在 `compactionVersion` 匹配当前投影版本时采用实测输入 Token。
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

    /// 验证多阶段调用合并计费累加总输入/输出/缓存命中 Token，但上下文窗口压力所用的 `measuredInput` 仅取最后一次实际请求的输入值。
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

    /// 验证异步压缩完成提交前，若会话修订号变化、已有新压缩写入、原消息被编辑或分支被删除，`canCommit` 均拒绝落盘以防覆盖并发变更。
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

    /// 验证分块降级部分成功后的重试状态可跨会话 JSON 持久化恢复，且仅针对当前仍未覆盖且锚点尚存的区间生成重试目标。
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

    /// 验证新接受的压缩跨度仅移除被其完整覆盖且未经用户手工编辑的已停用跨度，保留用户手改过或仅部分重叠的停用跨度。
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

    /// 验证旧规则在不同消息 ID 下存在重复别名副本时，新规则替换在预算截取前即一并消除全部旧别名；
    /// 且尾部重发 `.docx` 切到仅内联 Messages 代理导致尾部无法投递时，`buildAnchoredRuleSpan` 自动将其恢复到顶部锚定。
    func testRuleReplaceEliminatesAliasesBeforeCarriedBudgetAndRestoresUndeliveredDocxTail() {
        let oldCopy1 = FileAttachment(id: "old-1", name: "rules-v1.docx", size: 400, isImage: false, mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", localFileName: "old_same.docx")
        let oldCopy2 = FileAttachment(id: "old-2", name: "rules-v1.docx", size: 400, isImage: false, mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", localFileName: "old_same.docx")
        let newDocx = FileAttachment(id: "new-1", name: "rules-v2.docx", size: 450, isImage: false, mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", localFileName: "new_v2.docx")
        let tailDocx = FileAttachment(id: "new-tail", name: "rules-v2.docx", size: 450, isImage: false, mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", localFileName: "new_v2.docx")
        let u1 = ChatMessage(role: .user, content: "发初版规则", files: [oldCopy1])
        let a1 = ChatMessage(parentId: u1.id, role: .assistant, content: "已收到初版")
        let u2 = ChatMessage(parentId: a1.id, role: .user, content: "重复发初版副本", files: [oldCopy2])
        let a2 = ChatMessage(parentId: u2.id, role: .assistant, content: "已收到副本")
        let u3 = ChatMessage(parentId: a2.id, role: .user, content: "新版覆盖初版", files: [newDocx])
        let a3 = ChatMessage(parentId: u3.id, role: .assistant, content: "已切换新版")
        let u4 = ChatMessage(parentId: a3.id, role: .user, content: "尾部重申新版", files: [tailDocx])
        let a4 = ChatMessage(parentId: u4.id, role: .assistant, content: "继续遵循")
        let history = [u1, a1, u2, a2, u3, a3, u4, a4]
        let now = Date()
        let span = CompactionSpan(
            id: UUID(),
            startMessageId: u1.id, endMessageId: a3.id,
            title: "前三轮记忆", summary: "摘要内容",
            source: .manual, coveredRounds: 3,
            originalTokensEstimate: 900, summaryTokensEstimate: 60,
            model: "fixture", createdAt: now, updatedAt: now,
            docTypes: ["old-1": "rule_or_persona", "old-2": "rule_or_persona", "new-1": "rule_replace:old-1"]
        )
        let readRule: (FileAttachment) -> String? = { file in
            file.id.hasPrefix("old")
                ? String(repeating: "旧版规则正文内容。", count: 12)
                : String(repeating: "新版核心规则原文。", count: 12)
        }

        // 1. 常规投影下：old-1 与异 ID 别名 old-2 均不得出现在 carriedFiles 或顶部锚定中。
        let projected = ContextCompaction.projectContextItems(history: history, compactions: [span], readRuleText: readRule)
        for item in projected {
            if case .compaction(let sp, let files) = item {
                XCTAssertFalse(sp.summary.contains("旧版规则"))
                XCTAssertFalse(files.contains(where: { $0.id == "old-1" || $0.id == "old-2" }))
            }
        }

        // 2. 切到仅内联 Messages 代理后尾部 `.docx` 无法随消息发出 -> buildAnchoredRuleSpan 必须恢复新版规则原文且绝不复活旧版。
        let fallback = ContextCompaction.buildAnchoredRuleSpan(
            history: history, compactions: [span], readRuleText: readRule, isTailFileDelivered: { _ in false }
        )
        XCTAssertNotNil(fallback)
        XCTAssertTrue(fallback?.summary.contains("新版核心规则原文") == true)
        XCTAssertFalse(fallback?.summary.contains("旧版规则") == true)
    }
}
