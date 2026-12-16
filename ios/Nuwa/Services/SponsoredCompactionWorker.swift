import Foundation

/// One budget per model POST. Only the final JSON byte count is retained.
/// An automatic replacement must be strictly smaller than its immediate parent.
final class CompactionRequestLimit: Sendable {
    let parentBytes: Int?
    private let measured = LockedState { Optional<Int>.none }

    init(parentBytes: Int? = nil) { self.parentBytes = parentBytes }
    var requestBytes: Int? { measured.withLock { $0 } }

    func admit(_ bytes: Int) throws {
        try measured.withLock { previous in
            guard bytes > 0, previous == nil, parentBytes.map({ bytes < $0 }) ?? true else {
                throw CompactionRejection.requestNotSmaller
            }
            previous = bytes
        }
    }
}

/// One invocation handles one segment. The store owns scheduling, branch
/// revisions and persistence. Its retry records contain just the range anchors.
struct SponsoredCompactionWorker: Sendable {
    struct Item: Sendable {
        var target: CompactionTarget
        let parentBytes: Int?

        init(_ target: CompactionTarget, parentBytes: Int? = nil) {
            self.target = target
            self.parentBytes = parentBytes
        }

        /// A preceding segment may have finished while this item was queued.
        /// Measure only after incorporating its summary and reading attachments.
        func resolvingPrevious(in visible: [ChatMessage], spans: [CompactionSpan]?) -> Self {
            guard !target.strippedPreviousSummaries else { return self }
            var resolved = self
            resolved.target.previousSummaries = ContextCompaction.recentPreviousSummariesForMessages(
                visibleMessages: visible, compactions: spans, beforeRoundIndex: target.startRoundNumber - 1
            )
            return resolved
        }

        func replacements(afterRejectionOf bytes: Int) -> [Self] {
            guard bytes > 0 else { return [] }
            if let (left, right) = ContextCompaction.splitCompactionTarget(target) {
                return [Self(left, parentBytes: bytes), Self(right, parentBytes: bytes)]
            }
            guard !target.strippedPreviousSummaries, !target.previousSummaries.isEmpty else { return [] }
            var stripped = target
            stripped.previousSummaries = []
            stripped.strippedPreviousSummaries = true
            return [Self(stripped, parentBytes: bytes)]
        }
    }

    enum Result: Sendable {
        case success(CompactionSpan)
        case split([Item])
        case circuitBreaker(status: Int, message: String, detail: String)
        case failed(status: Int?, message: String, detail: String, pause: Bool)
        case cancelled
    }

    let source: CompactionSource
    let locale: AppLocale
    let includeImageText: Bool
    let isAllowed: @Sendable () async -> Bool
    let makeRequest: @Sendable (String, String, CompactionRequestLimit) -> AIClient.StreamParams

    func run(_ item: Item) async -> Result {
        guard !Task.isCancelled, await isAllowed() else { return .cancelled }
        let target = item.target
        let prompt = ContextCompaction.formatTranscriptForCompaction(
            target, includeImageText: includeImageText
        ) { file in
            if file.isImage {
                return CompactionRules.imageText(file, approved: self.includeImageText)
            }
            return AttachmentStore.readTextForCompaction(
                for: file, maxChars: ContextCompaction.maxCompactionAttachmentCharsPerFile
            )
        }
        guard !Task.isCancelled, await isAllowed() else { return .cancelled }
        let limit = CompactionRequestLimit(parentBytes: item.parentBytes)
        let request = makeRequest(prompt, ContextCompaction.systemPrompt(for: target.scene), limit)
        do {
            try Task.checkCancellation()
            guard request.compactionLimit === limit, request.requiresSummaryFinish,
                  request.apiProtocol == .openai, !request.useAccount else {
                throw AIClientError.missingConfiguration
            }
            let raw = try await AIClient.collectSummary(AIClient.streamChat(request))
            guard !Task.isCancelled, await isAllowed() else { return .cancelled }
            return .success(try ContextCompaction.validateSummary(
                raw, target: target, source: source, model: request.model
            ))
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), await isAllowed() else { return .cancelled }
            return failure(error, item: item, requestBytes: limit.requestBytes)
        }
    }

    private func failure(_ error: Error, item: Item, requestBytes: Int?) -> Result {
        let action = CompactionRecovery.action(for: error)
        if action == .resize, let requestBytes {
            let parts = item.replacements(afterRejectionOf: requestBytes)
            if !parts.isEmpty { return .split(parts) }
        }
        let info = Self.describeCompactionError(error, locale: locale)
        let detail = (error as? CompactionRejection)?.rawValue ?? ClientDiagnostics.failure(error)
        if action == .stopBatch, let code = info.status {
            return .circuitBreaker(status: code, message: info.message, detail: detail)
        }
        return .failed(status: info.status, message: info.message, detail: detail, pause: action == .pauseQueue)
    }

    private static func describeCompactionError(
        _ error: Error,
        locale: AppLocale
    ) -> (status: Int?, message: String) {
        if let reason = error as? CompactionRejection {
            return (nil, reason.message(english: locale == .enUS))
        }
        if let apiError = error as? AIClientError {
            switch apiError {
            case .httpError(let code, _):
                if code == 401 || code == 402 {
                    return (
                        code,
                        L10n.t("compactErrorQuota", locale: locale)
                            .replacingOccurrences(of: "{status}", with: String(code))
                    )
                }
                if code == 403 {
                    return (403, locale == .enUS ? "Compaction service denied access (HTTP 403)." : "整理服务拒绝访问（HTTP 403）")
                }
                if code == 429 {
                    return (429, L10n.t("compactErrorRateLimit", locale: locale))
                }
                if CompactionRecovery.action(for: error) == .resize {
                    return (
                        code,
                        L10n.t("compactErrorTooLarge", locale: locale)
                            .replacingOccurrences(of: "{status}", with: String(code))
                    )
                }
                if code >= 500 {
                    return (
                        code,
                        L10n.t("compactErrorServerBusy", locale: locale)
                            .replacingOccurrences(of: "{status}", with: String(code))
                    )
                }
                return (code, L10n.t("compactMemoryFailed", locale: locale))
            case .interruptedStream:
                return (nil, L10n.t("compactErrorInterrupted", locale: locale))
            default:
                return (nil, apiError.localizedDescription)
            }
        }
        if error is URLError {
            return (nil, L10n.t("compactErrorNetwork", locale: locale))
        }
        let desc = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return (nil, desc.isEmpty ? L10n.t("compactMemoryFailed", locale: locale) : desc)
    }
}
