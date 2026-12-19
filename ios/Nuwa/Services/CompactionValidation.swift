/// 模块职责：定义上下文压缩（Context Compaction）生成摘要的完整性与净节省率验收门禁（`CompactionRejection` / `validateSummary`）、断点续压锚点持久化状态（`CompactionRetryState`）、分支乐观并发提交校验（`canCommit`）及错误自愈分流策略（`CompactionRecovery`）。
/// 调用链与依赖：由 `ChatStore` 的自动/手动压缩调度循环调用，扩展并依赖 `ContextCompaction`、`AIClient.contextRounds` 与 `SearchTokenizer.stableHash64`。
/// 核心约束与不变量：摘要流必须以正常结束原因（`stop` / `end_turn`）收尾，且包装成合成问答对（含随跨度携带的附件）后的估算 Token 必须严格小于原轮次（`wrapped < original`），否则抛出 `.noSavings` 拒收；`CompactionRetryState` 仅允许持久化消息 `UUID` 锚点与计数，严禁落盘待压缩对话原文或服务端报错详情；仅明确的请求体积/上下文超限（HTTP 413 或 400/422 长度报错）才允许 `.resize` 折半拆分重发，超时与流中断只能 `.pauseQueue` 以免重复计费。

import Foundation

/// 上下文压缩摘要被拒收或中止的具体原因枚举。
enum CompactionRejection: String, LocalizedError, Sendable {
    case incomplete, truncated, invalid, noSavings, requestNotSmaller, changed

    /// 校验上游模型返回的停止原因是否为正常自然结束（`stop` / `end_turn`），将长度截断或空原因映射为对应拒收错误。
    static func requireNormalFinish(_ reason: String?) throws {
        switch reason?.lowercased() {
        case "stop", "end_turn": return
        case "length", "max_tokens", "max_output_tokens": throw Self.truncated
        case nil, "": throw Self.incomplete
        default: throw Self.invalid
        }
    }

    var errorDescription: String? { message(english: false) }

    func message(english: Bool) -> String {
        switch self {
        case .incomplete: return english ? "Summary did not finish" : "摘要未正常结束"
        case .truncated: return english ? "Summary was truncated" : "摘要被截断"
        case .invalid: return english ? "Summary has no usable text" : "未获得有效摘要正文"
        case .noSavings: return english ? "Summary would not reduce input" : "摘要加上消息包装后未减少输入"
        case .requestNotSmaller:
            return english ? "The replacement request was not smaller. This segment was not sent."
                : "拆分后的请求没有变小，已停止发送这一段"
        case .changed: return english ? "This branch or its memory changed" : "对话分支或记忆已改变"
        }
    }
}

/// Persist anchors only. Never store the submitted transcript, raw response or server error.
struct CompactionRetryState: Codable, Equatable, Sendable {
    struct Block: Codable, Equatable, Sendable {
        let start: UUID
        let end: UUID
        let count: Int

        init(_ target: CompactionTarget) {
            start = target.startMessageId
            end = target.endMessageId
            count = target.rounds.count
        }
    }

    var unfinished: [Block]
    var succeeded: Int
    var total: Int
    var rejection: String?
    var statusCode: Int?

    init(_ targets: [CompactionTarget]) {
        unfinished = targets.map(Block.init)
        succeeded = 0
        total = targets.count
    }

    mutating func accept(_ target: CompactionTarget) {
        guard let i = unfinished.firstIndex(of: Block(target)) else { return }
        unfinished.remove(at: i)
        succeeded += 1
    }

    mutating func split(_ target: CompactionTarget, into parts: [CompactionTarget]) {
        guard let i = unfinished.firstIndex(of: Block(target)) else { return }
        unfinished.replaceSubrange(i...i, with: parts.map(Block.init))
        total += parts.count - 1
    }

    /// 计算当前分支待续压队列中仍与可见消息轮次一一对应且未被既有活跃压缩覆盖的轮次闭区间列表。
    func eligibleRanges(
        rounds: [(question: ChatMessage, reply: ChatMessage)], active: [ResolvedCompaction]
    ) -> [ClosedRange<Int>] {
        var starts: [UUID: Int] = [:]
        var ends: [UUID: Int] = [:]
        for (i, round) in rounds.enumerated() {
            starts[round.question.id] = i
            ends[round.reply.id] = i
        }
        var covered = Set<Int>()
        for span in active { covered.formUnion(span.startRoundIndex...span.endRoundIndex) }
        var result: [ClosedRange<Int>] = []
        for block in unfinished {
            guard let start = starts[block.start], let end = ends[block.end], start <= end,
                  end - start + 1 == block.count, covered.isDisjoint(with: start...end) else { continue }
            covered.formUnion(start...end)
            result.append(start...end)
        }
        return result.sorted { $0.lowerBound < $1.lowerBound }
    }

    func targets(visible: [ChatMessage], compactions: [CompactionSpan]?) -> [CompactionTarget] {
        let rounds = AIClient.contextRounds(visible)
        let active = ContextCompaction.resolveActiveCompactions(rounds: rounds, compactions: compactions)
        return eligibleRanges(rounds: rounds, active: active).map { range in
            ContextCompaction.buildTarget(
                rawSlice: Array(rounds[range]), startOffset: range.lowerBound, previousSummaries: [],
                maxRounds: range.count, maxTokens: Int.max, sessionRounds: rounds, activeCompactions: active
            )
        }
    }
}

extension ContextCompaction {
    /// 按当前估算器刷新已存储跨度的 `summaryTokensEstimate` 值。
    static func withCurrentEstimate(_ stored: CompactionSpan) -> CompactionSpan {
        var span = stored
        span.summaryTokensEstimate = estimateTextTokens(span.summary)
        return span
    }

    /// Keep routing compatible with older replies, while new requests record which
    /// summaries were present when sent, even if the placeholder predates compaction.
    static func projectionVersion(_ spans: [CompactionSpan]?) -> Int64 {
        var key = ""
        for span in spans ?? [] where span.disabled != true {
            key += "\(span.id):\(span.startMessageId):\(span.endMessageId):\(span.coveredRounds):"
            key += "\(SearchTokenizer.stableHash64(span.title)):\(SearchTokenizer.stableHash64(span.summary))|"
        }
        return SearchTokenizer.stableHash64(key)
    }

    /// 清洗并严格校验模型生成的摘要文本（剥离前置 `<think>` 块、验证非空且非 `null`/`undefined` 字面量、核算合成消息包装后确实实现 Token 净缩减），通过后构造 `CompactionSpan`。
    static func validateSummary(
        _ raw: String, target: CompactionTarget, source: CompactionSource, model: String, now: Date = Date()
    ) throws -> CompactionSpan {
        let cleaned = raw.replacingOccurrences(
            of: #"(?is)^\s*<(think|thinking)>.*?</\1>\s*"#, with: "", options: .regularExpression
        )
        let parsed = parseSummaryAndKeywords(cleaned)
        let readable = parsed.summary
            .replacingOccurrences(of: #"(?s)<!--.*?-->|<[^>]+>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.rounds.isEmpty, readable.rangeOfCharacter(from: .alphanumerics) != nil,
              !["null", "undefined"].contains(readable.lowercased()),
              parsed.summary.range(of: #"(?i)<!--\s*keywords\s*:|^\s*<(think|thinking)>"#, options: .regularExpression) == nil else {
            throw CompactionRejection.invalid
        }
        let original = target.rounds.reduce(0) { $0 + estimateRoundTokens($1) }
        let span = CompactionSpan(
            id: UUID(), startMessageId: target.startMessageId, endMessageId: target.endMessageId,
            title: target.title, summary: parsed.summary, keywords: parsed.keywords.isEmpty ? nil : parsed.keywords,
            editedByUser: nil, source: source, coveredRounds: target.rounds.count,
            originalTokensEstimate: original, summaryTokensEstimate: estimateTextTokens(parsed.summary),
            model: model, createdAt: now, updatedAt: now, docTypes: parsed.docTypes
        )
        let resolved = ResolvedCompaction(span: span, startRoundIndex: 0, endRoundIndex: target.rounds.count - 1)
        let files = selectCarriedAttachmentsBySpan(rounds: target.rounds, active: [resolved])[0] ?? []
        let pair = toCompactionMessagePair(span, carriedFiles: files)
        let wrapped = estimateRoundTokens((
            ChatMessage(role: .user, content: pair.userText), ChatMessage(role: .assistant, content: pair.assistantText)
        ))
        guard wrapped < original else { throw CompactionRejection.noSavings }
        return span
    }

    /// 提交压缩跨度前的乐观并发校验：确认目标会话仍在内存、修订号与既有跨度列表未变，且被压缩的起止消息 ID 与正文在生成期间未被编辑或切换分支。
    static func canCommit(
        _ target: CompactionTarget, currentRevision: UInt64?, expectedRevision: UInt64?,
        current: ChatSession, expectedSpans: [CompactionSpan]?
    ) -> Bool {
        guard current.hasLoadedMessages, currentRevision == expectedRevision,
              current.compactions == expectedSpans else { return false }
        let rounds = AIClient.contextRounds(current.visibleMessages())
        let start = target.startRoundNumber - 1
        let end = target.endRoundNumber - 1
        guard start >= 0, end >= start, end < rounds.count, end - start + 1 == target.rounds.count else { return false }
        return zip(rounds[start...end], target.rounds).allSatisfy { live, frozen in
            live.question.id == frozen.question.id && live.reply.id == frozen.reply.id
                && live.question.content == frozen.question.content && live.reply.fullTextContent == frozen.reply.fullTextContent
        }
    }

    /// Only remove previously disabled, untouched blocks that were completely
    /// replaced by the successful batch. Partial work keeps every older block.
    static func replacingFullyCoveredDisabled(
        in spans: [CompactionSpan], original: [CompactionSpan]?, visible: [ChatMessage], acceptedIDs: Set<UUID>
    ) -> [CompactionSpan] {
        let rounds = AIClient.contextRounds(visible)
        let disabled = resolveDisabledCompactions(rounds: rounds, compactions: original)
        let active = resolveActiveCompactions(rounds: rounds, compactions: spans)
        var covered = Set<Int>()
        for item in active where acceptedIDs.contains(item.span.id) {
            covered.formUnion(item.startRoundIndex...item.endRoundIndex)
        }
        let replaced = Set(disabled.compactMap { item -> UUID? in
            guard item.span.editedByUser != true,
                  covered.isSuperset(of: item.startRoundIndex...item.endRoundIndex) else { return nil }
            return item.span.id
        })
        return spans.filter { !replaced.contains($0.id) }
    }
}

/// A timeout or an interrupted stream may already have consumed the request.
/// Only an explicit size rejection permits resubmission with a smaller input.
enum CompactionRecovery: Equatable {
    case resize, pauseQueue, stopBatch, fail

    static func action(for error: Error) -> Self {
        if error is URLError || (error as? CompactionRejection) == .incomplete { return .pauseQueue }
        guard let failure = error as? AIClientError else { return .fail }
        switch failure {
        case .interruptedStream, .streamError: return .pauseQueue
        case .httpError(let code, let detail):
            if code == 401 || code == 402 || code == 403 { return .stopBatch }
            if code == 429 || code == 408 || (500...599).contains(code) { return .pauseQueue }
            if code == 413 { return .resize }
            guard code == 400 || code == 422 else { return .fail }
            let size = #"context_length_exceeded|context.{0,40}(?:too long|limit|exceed)|maximum context length|too many tokens|(?:input|prompt|request).{0,40}(?:too (?:large|long)|exceeds?.{0,20}token)|(?:输入|上下文).{0,20}(?:过长|超限|超过)"#
            return detail.range(of: size, options: [.regularExpression, .caseInsensitive]) == nil ? .fail : .resize
        default: return .fail
        }
    }
}
