import Foundation

/// 模块职责：执行单段平台代付上下文记忆压缩（`SponsoredCompactionWorker`），实施请求字节体积严格递减准入控制（`CompactionRequestLimit`）及超限自动二分拆段/错误分级熔断。
/// 调用链与依赖：上游由 `ChatStore` 上下文压缩队列按段调度；下游依赖 `ContextCompaction`、`CompactionRecovery`、`CompactionRules`、`AttachmentStore`、`AIClient`、`ClientDiagnostics` 与 `L10n`。
/// 核心约束：
/// 1. 严格体积收敛不变量：当单段请求因体积超限被拒并拆分为子段或剥离前序摘要重试时，`CompactionRequestLimit.admit` 强制要求子请求的最终序列化 JSON 字节数严格小于其直接父请求（`bytes < parentBytes`），杜绝死循环重试。
/// 2. 授权实时复核：在读取附件前、发起网络流前、流读取完毕后及错误分类前均异步调用 `isAllowed()`，一旦用户切走凭据或撤销隐私授权立即中止并返回 `.cancelled`。
/// 3. 代付路由安全守卫：在发起 `AIClient.streamChat` 前强制断言 `requiresSummaryFinish`、`.openai` 协议且 `!useAccount`，防止误耗用户自有 DeepSeek 账号凭据。

/// 单次压缩模型 POST 请求的字节预算准入器：记录最终 JSON 字节数并强制替代子请求严格小于父请求。
final class CompactionRequestLimit: Sendable {
    let parentBytes: Int?
    private let measured = LockedState { Optional<Int>.none }

    init(parentBytes: Int? = nil) { self.parentBytes = parentBytes }
    /// 已通过准入校验的本次请求最终 JSON 字节数。
    var requestBytes: Int? { measured.withLock { $0 } }

    /// 校验并登记单次压缩请求字节数；若非正数、重复提交或未严格小于父请求字节数则抛出 `.requestNotSmaller`。
    func admit(_ bytes: Int) throws {
        try measured.withLock { previous in
            guard bytes > 0, previous == nil, parentBytes.map({ bytes < $0 }) ?? true else {
                throw CompactionRejection.requestNotSmaller
            }
            previous = bytes
        }
    }
}

/// 负责单段历史对话摘要压缩、附件文本摘录组装、流式收集校验及超限拆段恢复的无状态工作器。
struct SponsoredCompactionWorker: Sendable {
    /// 待压缩队列项：封装目标轮次区间及可选的父请求拒绝字节上限。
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

        /// 在当前分段因体积过大被拒后生成替代工作项：优先二分拆分对话轮次，无法继续拆分时尝试剥离携带的前序摘要。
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

    /// 单段压缩执行结果：成功产出 `CompactionSpan`、拆分为更小子项、触发批次熔断、单段失败（含是否暂停队列）或已取消。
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

    /// 执行单个分段的转写组装、代付流式请求、摘要结构校验与失败恢复策略分类。
    func run(_ item: Item, visible: [ChatMessage] = [], compactions: [CompactionSpan]? = nil) async -> Result {
        guard !Task.isCancelled, await isAllowed() else { return .cancelled }
        let target = item.target
        let repeated = ContextCompaction.repeatedRuleOriginals(for: target, visible: visible, compactions: compactions)
        guard !Task.isCancelled else { return .cancelled }
        let prompt = ContextCompaction.formatTranscriptForCompaction(
            target, includeImageText: includeImageText, repeatedRules: repeated
        ) { file in
            if file.isImage {
                return CompactionRules.imageText(file, approved: self.includeImageText)
            }
            guard let extracted = AttachmentStore.readRuleOriginal(for: file) else { return nil }
            if extracted.complete { return extracted.text }
            if extracted.text.contains("…[中间已省略]…")
                || extracted.text.contains("...[中间内容已省略")
                || extracted.text.contains("...[已截断") {
                return extracted.text
            }
            return "\(extracted.text)\n...[已截断，原文超出上限]..."
        }
        guard !Task.isCancelled, await isAllowed() else { return .cancelled }
        let limit = CompactionRequestLimit(parentBytes: item.parentBytes)
        let system = ContextCompaction.systemPrompt(for: target.scene, hasRepeatedRules: !repeated.isEmpty)
        let request = makeRequest(prompt, system, limit)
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
