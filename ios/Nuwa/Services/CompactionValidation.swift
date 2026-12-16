import Foundation

enum CompactionRejection: String, LocalizedError, Sendable {
    case incomplete, truncated, invalid, noSavings, requestNotSmaller, changed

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
            model: model, createdAt: now, updatedAt: now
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
