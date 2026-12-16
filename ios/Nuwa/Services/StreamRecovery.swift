import Foundation

/// Owned by one normal chat send or one director call. Only an explicit input
/// rejection, before provider output, may change the next attempt.
struct StreamRecovery {
    enum Decision: Equatable { case retry, refresh(Set<String>), stop }

    let scope = StreamRequestScope()
    private let maxRetries: Int
    private let rememberCapabilities: Bool
    private var received = false
    private var refreshed = false
    private var tried = Set<OpenAISearchMode>()
    private var retries = 0
    private(set) var pending: AIClient.StreamParams?

    init(maxRetries: Int, rememberCapabilities: Bool = false) {
        self.maxRetries = maxRetries
        self.rememberCapabilities = rememberCapabilities
    }

    mutating func observe(_ event: AIStreamEvent) {
        if case .historyAttachmentsOmitted = event { return }
        received = true
    }

    mutating func recover(_ failure: Error, sent: AIClient.StreamParams?) -> Decision {
        pending = nil
        guard !received, retries < maxRetries, let error = failure as? AIClientError,
              var request = sent else { return .stop }
        retries += 1
        let openAI = !request.useAccount && request.apiProtocol == .openai
        switch error {
        case .openAISearchParamRejected where openAI && request.openAISearchMode != .none:
            tried.insert(request.openAISearchMode)
            let next = AIClient.nextOpenAISearchFallback(
                current: request.openAISearchMode, tried: tried, baseUrl: request.baseUrl
            )
            guard !tried.contains(next) else { return .stop }
            request.openAISearchMode = next
            if next == .none {
                request.searchEnabled = false
                if rememberCapabilities { AIClient.setOpenAISearchMode(.none, for: request.baseUrl, model: request.model) }
            }
        case .openAIThinkingParamRejected where openAI && request.openAIIncludeThinking:
            request.openAIIncludeThinking = false
            if rememberCapabilities { AIClient.markOpenAIThinkingUnsupported(for: request.baseUrl, model: request.model) }
        case .openAIFileBlockRejected where openAI && !request.openAIForceInlineFallback:
            if request.openAIFileBlockStyle == .deepseekFlat && !AIClient.isDeepSeekHost(request.baseUrl) {
                request.openAIFileBlockStyle = .openaiNested
            } else {
                if rememberCapabilities { AIClient.setOpenAIFileCapability(.unsupported, for: request.baseUrl) }
                guard request.question.files.allSatisfy({
                    $0.isImage || AIClient.canInlineTextFile(name: $0.name, size: $0.size)
                }) else { return .stop }
                request.openAIForceInlineFallback = true
            }
        case .tooManyImages(let cap, _) where cap > 0 && cap < request.imageCap:
            let current = request.question.files.filter(\.isImage).count
            guard current <= cap, let previous = request.requestScope?.historyImageCount,
                  current + previous > cap else { return .stop }
            request.imageCap = cap
        case .unsupportedImage(let ids, _):
            guard request.rejectedFileIds.count < 60,
                  let id = HistoryImageRejection.eligible(
                    ids, in: request.history, current: request.question.files, excluded: request.rejectedFileIds
                  ) else { return .stop }
            request.rejectedFileIds.insert(id)
        case .invalidatedFiles(let ids, _) where !refreshed && !ids.isEmpty:
            refreshed = true
            pending = request
            return .refresh(ids)
        default:
            guard !request.omitExtendedFor1M, error.is32kInputLimit,
                  request.requestScope?.canDropExtendedFields == true else { return .stop }
            request.omitExtendedFor1M = true
            request.searchEnabled = false
            request.openAISearchMode = .none
        }
        pending = request
        return .retry
    }

    /// Restore drafts for explicit attachment failures only. A timeout, rate
    /// limit or late error cannot establish whether a model accepted the turn.
    func attachmentFailure(_ error: Error, current: [FileAttachment], baseURL: String) -> String? {
        guard !received else { return nil }
        if case AIClientError.openAIFileBlockRejected(let message) = error {
            if let file = current.first(where: { !$0.isImage && !AIClient.canInlineTextFile(name: $0.name, size: $0.size) }) {
                return AttachmentDeliveryError(fileName: file.name, reason: "当前模型不接受该文件，请切换渠道或移除附件").localizedDescription
            }
            let reason: AIClientError = AIClient.isDeepSeekHost(baseURL)
                ? .openAIModelFileUnsupported(message) : .openAIFilesUnsupported
            return reason.localizedDescription
        }
        if let detail = AttachmentDeliveryError.rejection(error, current: current) { return detail.localizedDescription }
        if let client = error as? AIClientError {
            switch client {
            case .invalidatedFiles, .tooManyImages: return client.localizedDescription
            default: break
            }
        }
        return nil
    }
}
